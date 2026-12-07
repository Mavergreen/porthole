#!/usr/bin/env python3
# platform: host-agnostic
"""Porthole container-side AT-SPI menu daemon.

Walks a GTK/Qt app's AT-SPI menu tree and streams a normalized menu model +
live state deltas over /run/user/1000/porthole-menu.sock to the Mac viewer (the spine's
PortholeRemoteMenuProducer). Split into a PURE CORE (no platform imports, unit-tested)
and a pyatspi+GLib ADAPTER (added in Task 3, imported lazily in main()).
"""
import json
import re

# ---- pure core --------------------------------------------------------------

_MODS = {"<Primary>": "cmd", "<Control>": "ctrl", "<Ctrl>": "ctrl",
         "<Shift>": "shift", "<Alt>": "alt", "<Super>": "cmd", "<Meta>": "cmd"}


def parse_keybinding(kb):
    """AT-SPI getKeyBinding string -> {key, mods} or None.

    The string is ';'-separated (mnemonic;<Alt>path;<accel>); the ACCELERATOR is
    always the LAST field (an empty last field = mnemonic only = no accelerator).
    Modifier tokens are <...>; the remainder is the key.
    """
    if not kb:
        return None
    parts = kb.split(";")
    # The accelerator is always the last ';'-separated field.
    # If there are no semicolons the whole string is treated as the accelerator.
    field = parts[-1].strip()
    if not field:
        return None
    mods = []
    for tok in re.findall(r"<[^>]+>", field):
        m = _MODS.get(tok)
        if m and m not in mods:
            mods.append(m)
    key = re.sub(r"<[^>]+>", "", field).strip().lower()
    if not key:
        return None
    return {"key": key, "mods": mods}


class IdGen:
    """Stable integer ids keyed by a view's `.key`, reversible for invoke."""
    def __init__(self):
        self._by_key = {}      # view.key -> id
        self._view_by_id = {}  # id -> view
        self._n = 0

    def id_for(self, view):
        k = view.key
        if k not in self._by_key:
            self._n += 1
            self._by_key[k] = self._n
        nid = self._by_key[k]
        self._view_by_id[nid] = view
        return nid

    def view_for_id(self, nid):
        return self._view_by_id.get(nid)

    def snapshot(self, top_views):
        # Refresh the live views and drop absent IDs. Keep IDs for objects that
        # are still present so actions in flight can reach those same objects.
        self._view_by_id.clear()
        root = [build_node(view, self) for view in top_views]
        self._by_key = {view.key: nid for nid, view in self._view_by_id.items()}
        return root


def _is_separator(role):
    return role == "separator"


def build_node(view, idg):
    """One duck-typed view -> a spine node dict (recursive)."""
    role = view.role
    nid = idg.id_for(view)
    if _is_separator(role):
        return {"id": nid, "role": "separator"}
    node = {"id": nid, "label": (view.name or "").rstrip(),
            "enabled": bool(view.sensitive), "visible": True}
    if role == "check menu item":
        node["role"] = "checkbox"
        node["checked"] = bool(view.checked)
    elif role == "radio menu item":
        node["role"] = "radio"
        node["checked"] = bool(view.checked)
    elif role == "menu":
        # A "menu" is a submenu. If the app already materialized its items, emit
        # them inline; if not (Gecko/GTK build them lazily on open), emit a lazy
        # submenu whose children arrive via t:open -> subtree.
        kids = [build_node(c, idg) for c in view.children]
        node["role"] = "submenu"
        if kids:
            node["children"] = kids
        else:
            node["lazy"] = True
    else:
        kids = [build_node(c, idg) for c in view.children]
        if kids:
            node["role"] = "submenu"
            node["children"] = kids
        else:
            node["role"] = "item"
    accel = parse_keybinding(view.keybinding)
    if accel:
        node["accel"] = accel
    return node


def delta_for(nid, enabled=None, checked=None, label=None):
    """Build one delta change dict; only include keys that were passed."""
    d = {"id": nid}
    if enabled is not None:
        d["enabled"] = bool(enabled)
    if checked is not None:
        d["checked"] = bool(checked)
    if label is not None:
        d["label"] = label
    return d


def use_mac_edit_shortcuts(children):
    for child in children:
        accel = child.get("accel")
        if not accel or accel["key"] not in ("a", "c", "v", "x", "z"):
            continue
        mods = accel["mods"]
        if "ctrl" in mods and set(mods) <= {"ctrl", "shift"}:
            accel["mods"] = ["cmd" if mod == "ctrl" else mod for mod in mods]


def _uses_cmd(nodes):
    return any("cmd" in (n.get("accel") or {}).get("mods", ()) or _uses_cmd(n.get("children", ()))
               for n in nodes)


def encode_line(obj):
    """JSON object -> newline-terminated UTF-8 bytes (the wire frame)."""
    return (json.dumps(obj) + "\n").encode("utf-8")


# ---- pyatspi adapter + GLib server (runs only in-container; see main()) ------

_ATSPI_MENU_ROLES = ("menu", "menu item", "check menu item",
                     "radio menu item", "separator")


class AtspiView:
    """Adapts a pyatspi Accessible to the duck-typed view the pure core wants."""
    def __init__(self, acc, pyatspi):
        self._acc = acc
        self._p = pyatspi
        # The bus and object path identify the accessible even when its
        # position changes as a sibling is inserted or a menu populates.
        self.key = (acc.app.bus_name, acc.path) if acc.app and acc.path else acc

    @property
    def role(self):
        try:
            return self._acc.getRoleName()
        except Exception:
            return "unknown"

    @property
    def name(self):
        try:
            return self._acc.name or ""
        except Exception:
            return ""

    @property
    def dom_id(self):
        try:
            return next((entry[3:] for entry in self._acc.getAttributes()
                         if entry.startswith("id:")), None)
        except Exception:
            return None

    @property
    def sensitive(self):
        try:
            return self._acc.getState().contains(self._p.STATE_SENSITIVE)
        except Exception:
            return False

    def can_invoke(self):
        try:
            self._acc.clear_cache_single()
        except Exception:
            return False
        return self.sensitive

    @property
    def checked(self):
        try:
            self._acc.clear_cache_single()
            return self._acc.getState().contains(self._p.STATE_CHECKED)
        except Exception:
            return False

    @property
    def expanded(self):
        try:
            self._acc.clear_cache_single()
            return self._acc.getState().contains(self._p.STATE_EXPANDED)
        except Exception:
            return False

    @property
    def keybinding(self):
        try:
            act = self._acc.queryAction()
            for i in range(act.nActions):
                kb = act.getKeyBinding(i)
                if kb:
                    return kb
        except Exception:
            pass
        return None

    @property
    def children(self):
        out = []
        try:
            for i in range(self._acc.childCount):
                c = self._acc.getChildAtIndex(i)
                if c is not None and c.getRoleName() in _ATSPI_MENU_ROLES:
                    out.append(AtspiView(c, self._p))
        except Exception:
            pass
        return out

    def do_click(self):
        try:
            act = self._acc.queryAction()
            for i in range(act.nActions):
                if (act.getName(i) or "").lower() in ("click", "press", ""):
                    return bool(act.doAction(i))
            if act.nActions:
                return bool(act.doAction(0))
        except Exception:
            pass
        return False


def find_menu_bar(pyatspi, allow_inactive=True):
    """Return the chosen menu bar and whether AT-SPI reported an active window."""
    desk = pyatspi.Registry.getDesktop(0)
    def find(root):
        level = [root]
        for _ in range(13):
            children = []
            for acc in level:
                try:
                    if acc.getRoleName() == "menu bar":
                        return acc
                    children.extend(acc.getChildAtIndex(i) for i in range(acc.childCount))
                except Exception:
                    continue
            level = children
            if not level:
                break
        return None
    applications = [desk.getChildAtIndex(i) for i in range(desk.childCount)]
    for app in applications:
        if app is None:
            continue
        try:
            app.clear_cache_single()
            count = app.childCount
        except Exception:
            continue
        for i in range(count):
            try:
                window = app.getChildAtIndex(i)
                if window is None:
                    continue
                # Gecko can send activation before AT-SPI updates its cached states.
                window.clear_cache_single()
                if window.getState().contains(pyatspi.STATE_ACTIVE):
                    return find(window), True
            except Exception:
                continue
    if allow_inactive:
        for app in applications:
            bar = find(app) if app is not None else None
            if bar is not None:
                return bar, False
    return None, False


class MenuServer:
    """Single-GLib-loop AF_UNIX server speaking the menu wire."""
    def __init__(self, sock_path, pyatspi, GLib):
        self._path = sock_path
        self._p = pyatspi
        self._glib = GLib
        self._client = None
        self._idg = None
        self._bar_key = None
        self._native_edit_id = None
        self._supports_backing_popups = False
        self._supports_guest_keymap = False
        self._reported_mac_keymap = None
        self._backing_popup_roots = set()
        self._backing_popup_root = None
        self._backing_popup_timer = None
        self._saw_active_window = False
        self._srv = None
        self._buf = b""

    def start(self):
        import socket
        import os
        try:
            os.unlink(self._path)
        except FileNotFoundError:
            pass
        self._srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self._srv.bind(self._path)
        self._srv.listen(1)
        self._srv.setblocking(False)
        self._glib.io_add_watch(self._srv.fileno(), self._glib.IO_IN, self._on_accept)
        self._p.Registry.registerEventListener(self._on_state, "object:state-changed:sensitive")
        self._p.Registry.registerEventListener(self._on_state, "object:state-changed:checked")
        self._p.Registry.registerEventListener(self._on_children, "object:children-changed")
        self._p.Registry.registerEventListener(self._on_window, "window:activate",
                                               "window:deactivate", "window:destroy")

    def _on_accept(self, *_):
        conn, _addr = self._srv.accept()
        conn.setblocking(True)
        if self._client:
            self._drop_client()
        self._supports_backing_popups = False
        self._client = conn
        self._buf = b""
        self._glib.io_add_watch(conn.fileno(), self._glib.IO_IN | self._glib.IO_HUP,
                                self._on_client)
        return True

    def _send(self, obj):
        if not self._client:
            return
        try:
            self._client.sendall(encode_line(obj))
        except Exception:
            self._drop_client()

    def _drop_client(self):
        try:
            self._client.close()
        except Exception:
            pass
        self._client = None
        self._close_backing_popup()

    def _push_menu(self, bar):
        if self._idg is None:
            self._idg = IdGen()
        view = AtspiView(bar, self._p) if bar is not None else None
        self._bar_key = view.key if view is not None else None
        tops = view.children if view is not None else ()
        root = self._idg.snapshot(tops)
        self._backing_popup_roots.clear()
        self._native_edit_id = None
        thunderbird = view is not None and view.dom_id == "mail-menubar"
        # Gecko with ui.key.accelKey=Meta (the Thunderbird preset) takes Command, sent as Super,
        # for its shortcuts. Gecko never says <Primary>, so a cmd accelerator here is Meta.
        mac_keymap = thunderbird and _uses_cmd(root)
        if thunderbird:
            # Thunderbird uses the same XUL menu IDs in main and compose windows.
            for top, node in zip(tops, root):
                if top.role != "menu":
                    continue
                if self._supports_backing_popups:
                    node["backingPopup"] = True
                    self._backing_popup_roots.add(node["id"])
                if top.dom_id == "menu_File":
                    node["slot"] = "file"
                elif top.dom_id == "menu_Edit":
                    node["slot"] = "replace-edit"
                    self._native_edit_id = node["id"]
                    use_mac_edit_shortcuts(node.get("children", ()))
        self._send({"t": "menu", "root": root})
        if self._supports_guest_keymap and thunderbird and mac_keymap != self._reported_mac_keymap:
            # It edits text the Linux way, so the viewer still translates Command-Left and kin.
            self._send({"t": "keyboard", "macKeymap": mac_keymap, "macTextEditing": False})
            self._reported_mac_keymap = mac_keymap

    def _find_bar(self):
        bar, active = find_menu_bar(self._p, allow_inactive=not self._saw_active_window)
        self._saw_active_window = self._saw_active_window or active
        return bar

    def _snapshot(self, attempt=0):
        # Initial snapshot on hello. The app may still be starting, so POLL for the
        # menu bar (up to ~30s) rather than giving up: only bye if it never appears.
        if self._client is None:
            return False
        bar = self._find_bar()
        if bar is not None:
            self._push_menu(bar)
            return False
        if attempt < 30:
            self._glib.timeout_add(1000, lambda: self._snapshot(attempt + 1))
            return False
        self._send({"t": "bye"})
        return False

    def _on_window(self, _event):
        if self._client is not None:
            self._glib.idle_add(self._refresh_window)

    def _refresh_window(self):
        if self._client is not None:
            bar = self._find_bar()
            key = AtspiView(bar, self._p).key if bar is not None else None
            if key != self._bar_key:
                self._close_backing_popup()
                self._push_menu(bar)
        return False

    def _refresh(self):
        # Menu structure changed (dynamic items). Re-send IF we can find the bar;
        # if it's transiently gone (app churn), KEEP the current menu -- never bye
        # on a refresh, or the menu would flicker away during startup storms.
        self._pending_refresh = False
        if (self._client is None or self._backing_popup_root is not None
                or self._backing_popup_timer is not None):
            return False
        bar = self._find_bar()
        if bar is not None:
            self._push_menu(bar)
        return False

    def _on_client(self, fd, cond):
        if self._client is None or fd != self._client.fileno():
            return False
        if cond & self._glib.IO_HUP:
            self._drop_client()
            return False
        try:
            data = self._client.recv(4096)
        except Exception:
            self._drop_client()
            return False
        if not data:
            self._drop_client()
            return False
        self._buf += data
        while b"\n" in self._buf:
            line, self._buf = self._buf.split(b"\n", 1)
            self._handle(line)
        return True

    def _handle(self, line):
        try:
            msg = json.loads(line.decode("utf-8"))
        except Exception:
            return
        t = msg.get("t")
        if t == "hello":
            self._supports_backing_popups = msg.get("backingPopups") is True
            self._supports_guest_keymap = msg.get("guestMacKeymap") is True
            self._reported_mac_keymap = None
            self._snapshot()
        elif t == "close-popup":
            self._close_backing_popup()
        elif t in ("open", "invoke") and self._idg is not None:
            self._refresh_window()
            nid = msg.get("id")
            v = self._idg.view_for_id(nid)
            if v is not None and v.can_invoke():
                if t == "open":
                    self._open(nid, msg.get("popupRoot"))
                    return
                self._invoke(nid, v)

    def _invoke(self, nid, view):
        if view.do_click() and view.role in ("check menu item", "radio menu item"):
            # Gecko can change a menu item after closing its popup without a checked event.
            self._glib.timeout_add(250, lambda: self._read_checked(nid))

    def _read_checked(self, nid):
        self._refresh_window()
        view = self._idg.view_for_id(nid)
        if view is not None:
            self._send({"t": "delta", "changes": [delta_for(nid, checked=view.checked)]})
        return False

    def _cancel_backing_popup_timer(self):
        if self._backing_popup_timer is not None:
            self._glib.source_remove(self._backing_popup_timer)
            self._backing_popup_timer = None

    def _close_backing_popup(self):
        self._cancel_backing_popup_timer()
        root, self._backing_popup_root = self._backing_popup_root, None
        if root is not None and root.expanded and root.can_invoke():
            # Gecko's top menu toggles the entire popup stack, including submenus.
            root.do_click()

    def _activate_backing_popup(self, nid, root_id):
        self._backing_popup_timer = None
        v = self._idg.view_for_id(nid)
        root = self._idg.view_for_id(root_id)
        if v is None or root is None:
            return False
        if self._backing_popup_root is not None and self._backing_popup_root.key != root.key:
            self._close_backing_popup()
        # Adopt a root only when this client opens it. A menu opened with
        # the Linux keyboard is owned by that path.
        if not root.expanded and root.do_click():
            self._backing_popup_root = root
        if nid != root_id and not v.expanded:
            v.do_click()

        def populate():
            self._backing_popup_timer = None
            self._populate(nid, v)
            return False

        self._backing_popup_timer = self._glib.timeout_add(350, populate)
        return False

    def _open(self, nid, root_id=None):
        import time
        v = self._idg.view_for_id(nid)
        if v is None:
            return
        if type(root_id) is int and root_id in self._backing_popup_roots:
            # A fast sweep across the native menu bar can enqueue many opens.
            # Coalesce them and keep servicing close while Gecko builds the popup.
            self._cancel_backing_popup_timer()
            self._backing_popup_timer = self._glib.timeout_add(
                50, lambda: self._activate_backing_popup(nid, root_id))
            return
        v.do_click()
        time.sleep(0.35)
        self._populate(nid, v)

    def _populate(self, nid, v):
        import os
        kids = list(v.children)
        if os.environ.get("PORTHOLE_MENU_DEBUG"):
            import sys
            for c in kids:
                sys.stderr.write("OPEN child role=%r name=%r kids=%d\n"
                                 % (c.role, c.name, len(c.children)))
            sys.stderr.flush()
        children = [build_node(c, self._idg) for c in kids]
        if nid == self._native_edit_id:
            use_mac_edit_shortcuts(children)
        self._send({"t": "subtree", "id": nid, "children": children})

    def _id_of_source(self, source):
        if self._idg is None:
            return None
        key = AtspiView(source, self._p).key
        for nid, view in list(self._idg._view_by_id.items()):
            if view.key == key:
                return nid
        return None

    def _on_state(self, event):
        try:
            nid = self._id_of_source(event.source)
            if nid is None:
                return
            name = event.type.name if hasattr(event.type, "name") else str(event.type)
            if "checked" in name:
                self._send({"t": "delta", "changes": [delta_for(nid, checked=bool(event.detail1))]})
            else:
                self._send({"t": "delta", "changes": [delta_for(nid, enabled=bool(event.detail1))]})
        except Exception:
            pass

    def _on_children(self, event):
        # Dynamic items changed. DEBOUNCE: the app fires storms of these at startup;
        # coalesce them into a single refresh after a quiet moment, and never bye
        # (see _refresh) so a transient no-menu-bar state doesn't drop the menu.
        if self._client is None:
            return
        if not getattr(self, "_pending_refresh", False):
            self._pending_refresh = True
            self._glib.timeout_add(700, self._refresh)


def main():
    import sys
    import pyatspi
    from gi.repository import GLib
    sock = sys.argv[1] if len(sys.argv) > 1 else "/run/user/1000/porthole-menu.sock"
    server = MenuServer(sock, pyatspi, GLib)
    server.start()
    pyatspi.Registry.start()  # runs the GLib loop + AT-SPI event pump


if __name__ == "__main__":
    main()
