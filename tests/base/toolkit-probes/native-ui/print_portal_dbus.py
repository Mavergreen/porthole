#!/usr/bin/env python3
# platform: host-agnostic -- runs in the Linux guest or its build
"""Exercise the real XDG frontend without opening a host printer or CUPS."""

import json
import os
import re
import secrets
import subprocess
import sys
import tempfile

import dbus
import dbus.service
from dbus.mainloop.glib import DBusGMainLoop
from gi.repository import GLib

from test_print_portal import print_portal, two_page_pdf

TRANSPORT = "dev.mavergreen.Porthole.FileDialogs"
TRANSPORT_PATH = "/dev/mavergreen/Porthole/FileDialogs"
FRONTEND = "org.freedesktop.portal.Desktop"
PATH = "/org/freedesktop/portal/desktop"
PRINT = "org.freedesktop.portal.Print"
REQUEST = "org.freedesktop.portal.Request"

DBusGMainLoop(set_as_default=True)
bus = dbus.SessionBus()
name = dbus.service.BusName(TRANSPORT, bus=bus, do_not_queue=True)


class FakeTransport(dbus.service.Object):
    def __init__(self):
        super().__init__(name, TRANSPORT_PATH)
        self.prepared = []
        self.cancelled = []
        self.printed = []
        self.held = {}
        self.ready = None

    @dbus.service.method(TRANSPORT, in_signature="s", out_signature="s", async_callbacks=("reply", "error"))
    def PreparePrint(self, raw, reply, error):
        request = json.loads(raw)
        self.prepared.append(request)
        result = {"request_id": request["request_id"], "outcome": "cancelled"}
        title = request["title"]
        if title == "Hold":
            self.held[request["request_id"]] = (reply, result)
            if self.ready:
                self.ready()
            return
        if title != "Cancel":
            second = title == "Second"
            result.update(outcome="accepted", prepare_id={"Second": "2", "Print": "4"}.get(title, "1") * 32,
                          settings={"printer": "Mac B" if second else "Mac A", "n-copies": "3",
                                    "collate": "true", "print-pages": "ranges", "page-ranges": "1"},
                          page_setup={"Name": "iso_a4" if second else "na_letter",
                                      "Width": 210.0 if second else 215.9,
                                      "Height": 297.0 if second else 279.4,
                                      "Orientation": "landscape" if second else "portrait"})
        reply(json.dumps(result))

    @dbus.service.method(TRANSPORT, in_signature="sh", out_signature="s")
    def PrintPDF(self, raw, pdf):
        request = json.loads(raw)
        assert request.keys() == {"request_id", "prepare_id"}
        fd = pdf.take()
        try:
            data = os.pread(fd, print_portal.MAX_PDF + 1, 0)
        finally:
            os.close(fd)
        self.printed.append((request["prepare_id"], data))
        return json.dumps({"request_id": request["request_id"], "outcome": "accepted"})

    @dbus.service.method(TRANSPORT, in_signature="s", out_signature="")
    def Cancel(self, token):
        self.cancelled.append(str(token))
        reply, result = self.held.pop(str(token))
        reply(json.dumps(result))


def make_call(connection, method, *args, options=None):
    tag = secrets.token_hex(8)
    unique = connection.get_unique_name()[1:].replace(".", "_")
    path = PATH + "/request/" + unique + "/" + tag
    options = dbus.Dictionary({"handle_token": tag, **(options or {})}, signature="sv")
    responses = []
    loop = GLib.MainLoop()

    def receive(code, result):
        responses.append((int(code), result))
        loop.quit()

    watcher = connection.add_signal_receiver(receive, signal_name="Response", dbus_interface=REQUEST,
                                             bus_name=FRONTEND, path=path)

    interface = dbus.Interface(connection.get_object(FRONTEND, PATH), PRINT)
    assert str(getattr(interface, method)(*args, options)) == path
    return path, responses, loop, watcher


def wait_for(loop, predicate):
    timeout = GLib.timeout_add_seconds(8, lambda: (loop.quit(), False)[1])
    if not predicate():
        loop.run()
    if GLib.MainContext.default().find_source_by_id(timeout):
        GLib.source_remove(timeout)
    assert predicate(), "XDG print request timed out"


def resolve(call):
    _, responses, loop, watcher = call
    try:
        wait_for(loop, lambda: responses)
        return responses[0]
    finally:
        watcher.remove()


def prepare(connection, title, settings=None):
    return make_call(connection, "PreparePrint", "", title,
                     dbus.Dictionary(settings or {}, signature="sv"), dbus.Dictionary({}, signature="sv"))


def submit(connection, pdf, token=None):
    options = {} if token is None else {"token": token}
    return resolve(make_call(connection, "Print", "", "PDF fixture", dbus.types.UnixFd(pdf.fileno()), options=options))


transport = FakeTransport()
other = dbus.SessionBus(private=True)
first_code, first = resolve(prepare(bus, "First", {"n-copies": "2"}))
second_code, second = resolve(prepare(other, "Second"))
assert first_code == second_code == 0, (first_code, second_code, transport.prepared)
assert transport.prepared[0]["settings"]["n-copies"] == "2"
assert first["settings"]["printer"] == "Mac A"
assert second["settings"]["printer"] == "Mac B"
assert first["settings"]["page-ranges"] == "1"
assert first["settings"]["print-pages"] == "ranges"
assert first["settings"]["n-copies"] == "1"
assert first["settings"]["collate"] == "false"
assert second["page-setup"]["Orientation"] == "landscape"
assert isinstance(first["token"], dbus.UInt32)
assert isinstance(first["page-setup"]["Width"], dbus.Double)

data = two_page_pdf()
with tempfile.TemporaryFile() as pdf:
    pdf.write(data)
    pdf.flush()
    assert submit(other, pdf, first["token"])[0] == 2
    assert submit(bus, pdf, first["token"])[0] == 0
    assert submit(bus, pdf, first["token"])[0] == 2
    assert submit(bus, pdf)[0] == 2
    with tempfile.TemporaryFile() as bad:
        bad.write(b"This is not a PDF.")
        bad.flush()
        assert submit(other, bad, second["token"])[0] == 2
    assert submit(other, pdf, second["token"])[0] == 2

assert resolve(prepare(bus, "Cancel"))[0] == 1
assert resolve(prepare(bus, "Unsupported", {"print-pages": "selection"}))[0] == 2

pending_loop = GLib.MainLoop()
transport.ready = pending_loop.quit
path, responses, _, watcher = prepare(bus, "Hold")
wait_for(pending_loop, lambda: transport.held)
bus.get_object(FRONTEND, path).Close(dbus_interface=REQUEST)
cancel_loop = GLib.MainLoop()

def cancelled():
    if not transport.cancelled:
        return True
    cancel_loop.quit()
    return False

GLib.timeout_add(10, cancelled)
wait_for(cancel_loop, lambda: transport.cancelled)
watcher.remove()
assert not responses
assert [item["title"] for item in transport.prepared] == ["First", "Second", "Cancel", "Hold"]
assert transport.printed == [("1" * 32, data)]
assert len(transport.cancelled) == 1
print("PASS public XDG PreparePrint/Print and Close with exact two-page PDF, range, ownership and one dispatch")

if os.environ.get("PORTHOLE_TEST_GTK_PRINT") == "1":
    loop = GLib.MainLoop()
    renderer = os.path.join(os.path.dirname(__file__), "print_portal_gtk.py")
    process = subprocess.Popen([sys.executable, "-B", renderer],
                               env={**os.environ, "GTK_USE_PORTAL": "1", "GTK_PRINT_BACKENDS": "file"})
    try:
        def check_renderer():
            if process.poll() is None:
                return True
            loop.quit()
            return False

        GLib.timeout_add(25, check_renderer)
        wait_for(loop, lambda: process.poll() is not None)
        assert process.returncode == 0, process.returncode
        assert len(transport.printed) == 2
        identifier, rendered = transport.printed[-1]
        assert identifier == "4" * 32
        assert rendered.startswith(b"%PDF-")
        metadata = subprocess.run(["pdfinfo", "-"], input=rendered, capture_output=True,
                                  check=True, env={**os.environ, "LC_ALL": "C"}).stdout
        assert re.search(rb"^Pages:\s+1$", metadata, re.M), metadata
        print("PASS GTK rendered only logical page 2 once and submitted one one-page PDF")
    finally:
        if process.poll() is None:
            process.terminate()
            process.wait(timeout=2)
