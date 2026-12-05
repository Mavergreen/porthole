# platform: host-agnostic
"""Run inside the disposable Linux container. Emit only scoped probe evidence."""

import ctypes as C
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import time


class ProbeFailure(Exception):
    pass


class WindowAttributes(C.Structure):
    # XWindowAttributes from Xlib.h. XIDs and Colormap are unsigned long.
    _fields_ = [
        (name, C.c_int) for name in ("x", "y", "width", "height", "border_width", "depth")
    ] + [
        ("visual", C.c_void_p), ("root", C.c_ulong), ("window_class", C.c_int),
        ("bit_gravity", C.c_int), ("win_gravity", C.c_int), ("backing_store", C.c_int),
        ("backing_planes", C.c_ulong), ("backing_pixel", C.c_ulong),
        ("save_under", C.c_int), ("colormap", C.c_ulong), ("map_installed", C.c_int),
        ("map_state", C.c_int), ("all_event_masks", C.c_long), ("your_event_mask", C.c_long),
        ("do_not_propagate_mask", C.c_long), ("override_redirect", C.c_int),
        ("screen", C.c_void_p),
    ]


class Display:
    def __init__(self, name, server, deadline):
        self.x11 = C.CDLL("libX11.so.6")
        window = C.c_ulong
        display = C.c_void_p
        error_handler = C.CFUNCTYPE(C.c_int, display, C.c_void_p)
        self.ignore_x_errors = error_handler(lambda *_: 0)
        self.x11.XSetErrorHandler.argtypes = [error_handler]
        self.x11.XSetErrorHandler.restype = C.c_void_p
        self.x11.XSetErrorHandler(self.ignore_x_errors)
        self.x11.XOpenDisplay.argtypes = [C.c_char_p]
        self.x11.XOpenDisplay.restype = display
        self.x11.XDefaultRootWindow.argtypes = [display]
        self.x11.XDefaultRootWindow.restype = window
        self.x11.XQueryTree.argtypes = [
            display, window, C.POINTER(window), C.POINTER(window),
            C.POINTER(C.POINTER(window)), C.POINTER(C.c_uint),
        ]
        self.x11.XGetWindowAttributes.argtypes = [display, window, C.POINTER(WindowAttributes)]
        self.x11.XInternAtom.argtypes = [display, C.c_char_p, C.c_int]
        self.x11.XInternAtom.restype = C.c_ulong
        self.x11.XGetWindowProperty.argtypes = [
            display, window, C.c_ulong, C.c_long, C.c_long, C.c_int, C.c_ulong,
            C.POINTER(C.c_ulong), C.POINTER(C.c_int), C.POINTER(C.c_ulong),
            C.POINTER(C.c_ulong), C.POINTER(C.c_void_p),
        ]
        self.x11.XFree.argtypes = [C.c_void_p]
        self.x11.XCloseDisplay.argtypes = [display]
        while time.monotonic() < deadline:
            if server.poll() is not None:
                raise ProbeFailure("Xvfb exited during startup")
            self.handle = self.x11.XOpenDisplay(name.encode("ascii"))
            if self.handle:
                self.pid_property = self.x11.XInternAtom(self.handle, b"_NET_WM_PID", 0)
                return
            time.sleep(0.05)
        raise ProbeFailure("Xvfb did not accept a connection")

    def window_pid(self, window):
        # Xlib returns format-32 property values in native unsigned longs.
        actual_type, actual_format = C.c_ulong(), C.c_int()
        count, remaining, data = C.c_ulong(), C.c_ulong(), C.c_void_p()
        result = self.x11.XGetWindowProperty(
            self.handle, window, self.pid_property, 0, 1, 0, 6,
            C.byref(actual_type), C.byref(actual_format), C.byref(count),
            C.byref(remaining), C.byref(data),
        )
        try:
            if result == 0 and actual_format.value == 32 and count.value == 1 and data:
                return C.cast(data, C.POINTER(C.c_ulong)).contents.value
            return None
        finally:
            if data:
                self.x11.XFree(data)

    def mapped_windows(self, app_pid):
        root, parent, count = C.c_ulong(), C.c_ulong(), C.c_uint()
        children = C.POINTER(C.c_ulong)()
        if not self.x11.XQueryTree(self.handle, self.x11.XDefaultRootWindow(self.handle),
                                   C.byref(root), C.byref(parent), C.byref(children), C.byref(count)):
            return 0
        try:
            attrs = WindowAttributes()
            mapped = 0
            for index in range(count.value):
                if (self.x11.XGetWindowAttributes(self.handle, children[index], C.byref(attrs))
                        and attrs.map_state == 2 and attrs.window_class == 1
                        and not attrs.override_redirect
                        and belongs_to_app(self.window_pid(children[index]), app_pid)):
                    mapped += 1
            return mapped
        finally:
            if children:
                self.x11.XFree(children)

    def close(self):
        self.x11.XCloseDisplay(self.handle)


def start(command, **kwargs):
    return subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                            stderr=subprocess.DEVNULL, **kwargs)


def belongs_to_app(pid, app_pid):
    seen = set()
    while pid and pid not in seen:
        if pid == app_pid:
            return True
        seen.add(pid)
        try:
            with open(f"/proc/{pid}/status", encoding="utf-8") as status:
                parent = next(line.split()[1] for line in status if line.startswith("PPid:"))
        except (OSError, StopIteration):
            return False
        pid = int(parent)
    return False


def window_probe(display, app, deadline):
    while time.monotonic() < deadline:
        if app.poll() is not None:
            raise ProbeFailure(f"application exited during startup ({app.returncode})")
        windows = display.mapped_windows(app.pid)
        if windows:
            return {"mapped_windows": windows}
        time.sleep(0.2)
    raise ProbeFailure("no mapped top-level X11 window belonged to the launched process")


def frames(connection, stream, deadline):
    while time.monotonic() < deadline:
        connection.settimeout(max(0.01, deadline - time.monotonic()))
        try:
            line = stream.readline(262145)
        except TimeoutError:
            raise ProbeFailure("AT-SPI menu producer response timed out") from None
        if not line or not line.endswith(b"\n"):
            raise ProbeFailure("menu producer disconnected or sent an oversized frame")
        yield json.loads(line)


def menu_probe(path, producer, deadline, label):
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
        while time.monotonic() < deadline:
            if producer.poll() is not None:
                raise ProbeFailure("AT-SPI menu producer exited")
            try:
                connection.connect(str(path))
            except (FileNotFoundError, ConnectionRefusedError):
                time.sleep(0.05)
            else:
                break
        else:
            raise ProbeFailure("AT-SPI menu producer socket did not appear")

        with connection.makefile("rb") as stream:
            connection.sendall(b'{"t":"hello","backingPopups":true}\n')
            messages = frames(connection, stream, deadline)
            roots = []
            identifier = None
            for frame in messages:
                if frame.get("t") == "bye":
                    raise ProbeFailure("AT-SPI menu producer found no menu bar")
                if frame.get("t") == "menu":
                    roots = frame["root"]
                    menu = next((item for item in roots if item.get("enabled", True)
                                 and item.get("role") == "submenu" and type(item.get("id")) is int
                                 and (label is None or item.get("label") == label)), None)
                    if menu is not None and menu["id"] != identifier:
                        identifier = menu["id"]
                        label = menu["label"]
                        request = {"t": "open", "id": identifier, "popupRoot": identifier}
                        connection.sendall(json.dumps(request).encode("utf-8") + b"\n")
                    if menu is None:
                        identifier = None
                elif identifier is not None and frame.get("t") == "subtree" and frame.get("id") == identifier:
                    children = [child for child in frame["children"] if child.get("role") != "separator"]
                    if not children:
                        raise ProbeFailure("menu producer returned an empty submenu")
                    disabled = sum(child.get("enabled") is False for child in children)
                    return {"selected_menu": label, "top_level_items": len(roots), "submenu_items": len(children),
                            "disabled_submenu_items": disabled}
            raise ProbeFailure("AT-SPI menu producer did not return a submenu")


def main(config):
    processes = []
    display = None
    evidence = {}
    try:
        if config["package"]:
            name, expected = config["package"]
            query = subprocess.run(["dpkg-query", "-W", "-f=${db:Status-Status}\t${Version}", "--", name],
                                   capture_output=True, text=True, timeout=5)
            status, _, version = query.stdout.partition("\t")
            if query.returncode or status != "installed" or version != expected:
                return {"outcome": "identity-mismatch",
                        "evidence": {"expected_package_version": expected,
                                     "installed_package_version": version if status == "installed" else None}}
            evidence["installed_package_version"] = version
        home = Path("/tmp/porthole-probe-home")
        runtime = home / "runtime"
        runtime.mkdir(mode=0o700, parents=True)
        # D-Bus already started outside this script. Give the guest application
        # and helpers the same fresh profile and display.
        env = {**os.environ, "HOME": str(home), "DISPLAY": ":199",
               "XDG_CONFIG_HOME": str(home / "config"), "XDG_DATA_HOME": str(home / "data"),
               "XDG_CACHE_HOME": str(home / "cache"), "XDG_STATE_HOME": str(home / "state"),
               "XDG_RUNTIME_DIR": str(runtime)}
        if config["scenario"] == "menus":
            env.pop("NO_AT_BRIDGE", None)
            env.update(GTK_MODULES="atk-bridge", MOZ_ACCESSIBILITY_ATSPI_FORCE_ENABLED="1")
        deadline = time.monotonic() + config["timeout"]
        server = start(["Xvfb", ":199", "-screen", "0", "1280x800x24", "-nolisten", "tcp"], env=env)
        processes.append(server)
        display = Display(":199", server, deadline)
        if config["scenario"] == "menus":
            # The production launcher enables accessibility before the app
            # registers. Some toolkits read this only during initialization.
            subprocess.run([
                "dbus-send", "--session", "--print-reply", "--reply-timeout=4000",
                "--dest=org.a11y.Bus", "/org/a11y/bus", "org.freedesktop.DBus.Properties.Set",
                "string:org.a11y.Status", "string:IsEnabled", "variant:boolean:true",
            ], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                timeout=min(config["timeout"], 5), check=True)
            path = home / "menu.sock"
            producer = start(["/usr/bin/python3", "/usr/local/bin/porthole-menu-daemon.py", str(path)],
                             cwd=home, env=env)
            processes.append(producer)
        app = start(config["command"], cwd=home, env=env)
        processes.append(app)
        evidence.update(window_probe(display, app, deadline))
        if config["scenario"] == "menus":
            evidence.update(menu_probe(path, producer, deadline, config["menu_label"]))
        return {"outcome": "observed", "evidence": evidence}
    except (OSError, ValueError, ProbeFailure, subprocess.SubprocessError) as error:
        return {"outcome": "unreproduced", "evidence": {**evidence, "reason": str(error)}}
    finally:
        if display:
            display.close()
        for process in reversed(processes):
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=1)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()


if __name__ == "__main__":
    print("PORTHOLE_PROBE_RESULT " + json.dumps(main(json.loads(sys.argv[1])), sort_keys=True))
