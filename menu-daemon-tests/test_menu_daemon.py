# platform: host-agnostic
import importlib.util
import os
from types import SimpleNamespace
from unittest.mock import Mock, patch

_path = os.path.join(os.path.dirname(__file__), "..", "menu-daemon.py")
_spec = importlib.util.spec_from_file_location("menudaemon", _path)
md = importlib.util.module_from_spec(_spec); _spec.loader.exec_module(md)


class FakeView:
    # Duck-typed node view the pure core consumes. `key` is a stable identity.
    def __init__(self, key, role, name="", sensitive=True, checked=None,
                 keybinding=None, children=None):
        self.key, self.role, self.name = key, role, name
        self.sensitive, self.checked = sensitive, checked
        self.keybinding, self.children = keybinding, list(children or [])
        self.dom_id = None

    def can_invoke(self):
        return self.sensitive


def test_parse_keybinding_primary_letter():
    assert md.parse_keybinding("mnemonic;<Alt>f;<Primary>n") == {"key": "n", "mods": ["cmd"]}

def test_parse_keybinding_primary_shift():
    assert md.parse_keybinding(";;<Primary><Shift>s") == {"key": "s", "mods": ["cmd", "shift"]}

def test_parse_keybinding_bare_function_key():
    assert md.parse_keybinding("F11") == {"key": "f11", "mods": []}

def test_parse_keybinding_blank_is_none():
    assert md.parse_keybinding("") is None
    assert md.parse_keybinding("mnemonic;;") is None

def test_build_node_item_strips_trailing_space_and_reads_enabled():
    v = FakeView("k1", "menu item", "Reload ", sensitive=False)
    idg = md.IdGen()
    n = md.build_node(v, idg)
    assert n["role"] == "item" and n["label"] == "Reload" and n["enabled"] is False

def test_build_node_submenu_and_separator_and_accel():
    save = FakeView("k2", "menu item", "Save", keybinding=";;<Primary>s")
    sep = FakeView("k3", "separator")
    filem = FakeView("k4", "menu", "File", children=[save, sep])
    idg = md.IdGen()
    n = md.build_node(filem, idg)
    assert n["role"] == "submenu" and n["label"] == "File"
    assert [c["role"] for c in n["children"]] == ["item", "separator"]
    assert n["children"][0]["accel"] == {"key": "s", "mods": ["cmd"]}

def test_build_node_checkbox_carries_checked():
    v = FakeView("k5", "check menu item", "Word Wrap", checked=True)
    n = md.build_node(v, md.IdGen())
    assert n["role"] == "checkbox" and n["checked"] is True

def test_ids_are_stable_per_view_and_reversible():
    a = FakeView("ka", "menu item", "A")
    idg = md.IdGen()
    i1 = idg.id_for(a); i2 = idg.id_for(a)
    assert i1 == i2 and idg.view_for_id(i1) is a

def test_atspi_identity_survives_a_move_and_distinguishes_applications():
    def accessible(bus_name, position):
        return SimpleNamespace(app=SimpleNamespace(bus_name=bus_name),
                               path="/accessible/1", position=position)

    first = md.AtspiView(accessible(":1.20", 2), None)
    moved = md.AtspiView(accessible(":1.20", 3), None)
    other_app = md.AtspiView(accessible(":1.21", 3), None)
    assert first.key == moved.key
    assert first.key != other_app.key


def test_menu_bar_follows_the_active_window():
    def accessible(role, children=(), active=False):
        node = SimpleNamespace(getRoleName=lambda: role, childCount=len(children),
                               getChildAtIndex=children.__getitem__, cached_active=False)
        node.clear_cache_single = lambda: setattr(node, "cached_active", active)
        node.getState = lambda: SimpleNamespace(contains=lambda _: node.cached_active)
        return node

    main_bar = accessible("menu bar")
    compose_bar = accessible("menu bar")
    main = accessible("frame", (main_bar,))
    compose = accessible("frame", (compose_bar,), active=True)
    desktop = accessible("desktop", (accessible("application", (main, compose)),))
    api = SimpleNamespace(STATE_ACTIVE=1, Registry=SimpleNamespace(getDesktop=lambda _: desktop))

    assert md.find_menu_bar(api) == (compose_bar, True)
    compose.getState = lambda: SimpleNamespace(contains=lambda _: False)
    compose.clear_cache_single = lambda: None
    assert md.find_menu_bar(api, allow_inactive=False) == (None, False)
    assert md.find_menu_bar(api) == (main_bar, False)


def test_disabled_menu_action_is_rejected_by_the_producer():
    menu = md.MenuServer(None, None, None)
    menu._idg = md.IdGen()
    view = FakeView("undo", "menu item", "Undo", sensitive=False)
    view.do_click = Mock()
    nid = menu._idg.id_for(view)

    menu._handle(md.encode_line({"t": "invoke", "id": nid}))
    view.do_click.assert_not_called()


def test_command_checks_fresh_sensitivity_and_rejects_an_unreadable_accessible():
    acc = SimpleNamespace(app=None, path=None, clear_cache_single=Mock())
    acc.getState = Mock(return_value=SimpleNamespace(contains=lambda _: False))
    view = md.AtspiView(acc, SimpleNamespace(STATE_SENSITIVE=1))
    assert not view.can_invoke()
    acc.clear_cache_single.assert_called_once()

    acc.getState.side_effect = RuntimeError
    assert not view.can_invoke()


def test_checkbox_action_reports_the_new_state_even_without_an_atspi_event():
    loop = Mock()
    menu = md.MenuServer(None, None, loop)
    menu._idg = md.IdGen()
    menu._send = Mock()
    view = FakeView("receipt", "check menu item", "Return Receipt", checked=False)
    view.do_click = Mock(side_effect=lambda: (setattr(view, "checked", True) or True))
    nid = menu._idg.id_for(view)

    menu._handle(md.encode_line({"t": "invoke", "id": nid}))
    view.do_click.assert_called_once()
    _, readback = loop.timeout_add.call_args.args
    readback()

    menu._send.assert_called_once_with({"t": "delta", "changes": [{"id": nid, "checked": True}]})


def test_action_for_old_window_is_rejected_before_focus_notification():
    menu = md.MenuServer(None, None, None)
    menu._client = object()
    menu._send = Mock()
    old = FakeView("old", "menu item", "Close")
    old.do_click = Mock()
    main = FakeView("main", "menu bar", children=[old])
    compose = FakeView("compose", "menu bar")

    with patch.object(md, "AtspiView", side_effect=lambda view, _: view):
        menu._push_menu(main)
        nid = menu._send.call_args.args[0]["root"][0]["id"]
        with patch.object(md, "find_menu_bar", return_value=(compose, True)):
            menu._handle(md.encode_line({"t": "invoke", "id": nid}))

    old.do_click.assert_not_called()
    assert menu._send.call_args.args[0]["root"] == []


def test_snapshot_and_delta_and_encode():
    a = FakeView("ka", "menu item", "A", sensitive=True)
    root = FakeView("kr", "menu bar", "", children=[FakeView("km", "menu", "M", children=[a])])
    idg = md.IdGen()
    snap = idg.snapshot(root.children)
    line = md.encode_line({"t": "menu", "root": snap})
    assert line.endswith(b"\n") and b'"t": "menu"' in line
    aid = idg.id_for(a)
    d = md.delta_for(aid, enabled=False)
    assert d == {"id": aid, "enabled": False}


def test_thunderbird_edit_replaces_native_edit_by_identity_not_translation():
    undo = FakeView("undo", "menu item", "Undo", keybinding=";;<Ctrl>z")
    edit = FakeView("edit", "menu", "Bearbeiten", children=[undo])
    edit.dom_id = "menu_Edit"
    other = FakeView("other", "menu", "Edit")
    bar = FakeView("bar", "menu bar", children=[edit, other])
    bar.dom_id = "mail-menubar"
    menu = md.MenuServer(None, None, None)
    menu._send = Mock()

    with patch.object(md, "AtspiView", side_effect=lambda view, _: view):
        menu._push_menu(bar)
        root = menu._send.call_args.args[0]["root"]
        assert root[0]["slot"] == "replace-edit"
        assert root[0]["children"][0]["accel"] == {"key": "z", "mods": ["cmd"]}
        assert "slot" not in root[1]
        bar.dom_id = "unrelated-menubar"
        menu._push_menu(bar)
        node = menu._send.call_args.args[0]["root"][0]
        assert "slot" not in node
        assert node["children"][0]["accel"] == {"key": "z", "mods": ["ctrl"]}


def test_build_node_empty_menu_is_lazy_submenu():
    # A "menu" with no materialized children -> lazy submenu (children load on open).
    v = FakeView("kz", "menu", "File", children=[])
    n = md.build_node(v, md.IdGen())
    assert n["role"] == "submenu" and n.get("lazy") is True and "children" not in n


def test_refresh_cannot_redirect_a_click_from_the_previous_snapshot():
    menu = md.MenuServer(None, None, None)
    menu._send = Mock()
    view = FakeView("view", "menu item", "View")
    view.do_click = Mock()
    removed = FakeView("removed", "menu item", "Removed")
    removed.do_click = Mock()
    open_file = FakeView("open", "menu item", "Open")
    open_file.do_click = Mock()
    file = FakeView("file", "menu", "File", children=[removed])
    bar = FakeView("bar", "menu bar", children=[file, view])

    with patch.object(md, "AtspiView", side_effect=lambda view, _: view):
        menu._push_menu(bar)
        previous = menu._send.call_args.args[0]["root"]
        previous_view_id = previous[1]["id"]
        removed_id = previous[0]["children"][0]["id"]
        another = FakeView("another", "menu item", "Another")
        file.children = [open_file, another]
        menu._push_menu(bar)
        current_open_id = menu._send.call_args.args[0]["root"][0]["children"][0]["id"]

    menu._handle(md.encode_line({"t": "invoke", "id": removed_id}))
    removed.do_click.assert_not_called()
    open_file.do_click.assert_not_called()
    menu._handle(md.encode_line({"t": "invoke", "id": previous_view_id}))
    open_file.do_click.assert_not_called()
    view.do_click.assert_called_once()
    menu._handle(md.encode_line({"t": "invoke", "id": current_open_id}))
    open_file.do_click.assert_called_once()


def test_close_backing_popup_toggles_only_still_open_root():
    menu = md.MenuServer("/unused", None, None)
    root = FakeView("view", "menu", "View")
    root.expanded = True
    root.do_click = Mock()
    menu._backing_popup_root = root
    menu._handle(md.encode_line({"t": "close-popup"}))
    root.do_click.assert_called_once_with()
    menu._handle(md.encode_line({"t": "close-popup"}))
    root.do_click.assert_called_once_with()

    root.expanded = False
    menu._backing_popup_root = root
    menu._handle(md.encode_line({"t": "close-popup"}))
    root.do_click.assert_called_once_with()


def test_thunderbird_file_slot_uses_identity_not_translation():
    file = FakeView("file", "menu", "Datei")
    file.dom_id = "menu_File"
    unrelated = FakeView("unrelated", "menu", "File")
    bar = FakeView("bar", "menu bar", children=[file, unrelated])
    bar.dom_id = "mail-menubar"
    menu = md.MenuServer(None, None, None)
    menu._send = Mock()

    with patch.object(md, "AtspiView", side_effect=lambda view, _: view):
        menu._push_menu(bar)
        root = menu._send.call_args.args[0]["root"]
        assert root[0]["slot"] == "file"
        assert "slot" not in root[1]


def test_backed_menu_hover_only_activates_latest_root_and_close_cancels_work():
    pending = {}
    glib = Mock()
    glib.timeout_add.side_effect = lambda delay, callback: pending.setdefault(callback, callback)
    glib.source_remove.side_effect = pending.pop
    menu = md.MenuServer(None, None, glib)
    menu._idg = md.IdGen()
    menu._send = Mock()
    file, edit = (FakeView(label, "menu", label) for label in ("File", "Edit"))
    file.expanded = edit.expanded = False
    file.do_click = Mock(return_value=True)
    edit.do_click = Mock(return_value=True)
    file_id, edit_id = (menu._idg.id_for(view) for view in (file, edit))
    menu._backing_popup_roots = {file_id, edit_id}

    menu._open(file_id, file_id)
    menu._open(edit_id, edit_id)
    assert len(pending) == 1
    callback, _ = pending.popitem()
    assert callback() is False
    file.do_click.assert_not_called()
    edit.do_click.assert_called_once()
    menu._send.assert_not_called()

    edit.expanded = True
    menu._handle(md.encode_line({"t": "close-popup"}))
    assert not pending
    assert edit.do_click.call_count == 2
    menu._send.assert_not_called()

    menu._open(file_id, file_id)
    menu._handle(md.encode_line({"t": "close-popup"}))
    assert not pending
    file.do_click.assert_not_called()


def test_thunderbird_reports_a_command_keymap_once_its_shortcuts_use_meta():
    # Gecko with ui.key.accelKey=Meta takes Command (sent as Super) for its shortcuts, but
    # edits text the Linux way, so the viewer keeps translating Command-Left and friends.
    find = FakeView("find", "menu item", "Find", keybinding="F;<Alt>E:F;<Meta>F")
    edit = FakeView("edit", "menu", "Edit", children=[find])
    bar = FakeView("bar", "menu bar", children=[edit])
    bar.dom_id = "mail-menubar"
    menu = md.MenuServer(None, None, None)
    menu._send = Mock()
    menu._supports_guest_keymap = True

    with patch.object(md, "AtspiView", side_effect=lambda view, _: view):
        menu._push_menu(bar)
        sent = [c.args[0] for c in menu._send.call_args_list]
        assert sent[0]["t"] == "menu"
        assert sent[1] == {"t": "keyboard", "macKeymap": True, "macTextEditing": False}
        menu._push_menu(bar)
        assert [c.args[0]["t"] for c in menu._send.call_args_list] == ["menu", "keyboard", "menu"]
        find.keybinding = "F;<Alt>E:F;<Control>F"
        menu._push_menu(bar)
        assert menu._send.call_args.args[0] == {"t": "keyboard", "macKeymap": False,
                                                "macTextEditing": False}
        # A viewer that didn't ask hears nothing about it; nor does any other app's bar.
        menu._send.reset_mock()
        menu._supports_guest_keymap = False
        find.keybinding = "F;<Alt>E:F;<Meta>F"
        menu._push_menu(bar)
        assert [c.args[0]["t"] for c in menu._send.call_args_list] == ["menu"]
        menu._supports_guest_keymap = True
        bar.dom_id = "other-menubar"
        menu._push_menu(bar)
        assert [c.args[0]["t"] for c in menu._send.call_args_list] == ["menu", "menu"]
