#!/usr/bin/env python3
# platform: host-agnostic -- runs in the Linux guest or its build
"""Opt-in XDG Print backend for prepared PDF documents."""

import json
import math
import os
import re
import secrets
import stat
import time

BUS_NAME = "org.freedesktop.impl.portal.desktop.porthole_print"
PATH = "/org/freedesktop/portal/desktop"
INTERFACE = "org.freedesktop.impl.portal.Print"
FRONTEND = "org.freedesktop.portal.Desktop"
REQUEST_INTERFACE = "org.freedesktop.impl.portal.Request"
TRANSPORT = "dev.mavergreen.Porthole.FileDialogs"
TRANSPORT_PATH = "/dev/mavergreen/Porthole/FileDialogs"
MAX_PDF = 8 * 1024 * 1024
TOKEN_LIFETIME = 300
MAX_REQUESTS = 32
REQUEST_TIMEOUT = 2147483

REQUEST_ID = re.compile(r"[0-9a-f]{32}")
X11_OWNER = re.compile(r"x11:[0-9a-fA-F]{1,8}")
REQUEST_PATH = re.compile(r"/org/freedesktop/portal/desktop/request/([0-9]+(?:_[0-9]+)+)/[a-zA-Z0-9_]+")
PAGE_RANGES = re.compile(r"[0-9]{1,6}(?:-[0-9]{1,6})?(?:,[0-9]{1,6}(?:-[0-9]{1,6})?){0,31}")

SETTINGS_ENUMS = {
    "orientation": {"portrait", "landscape", "reverse_portrait", "reverse_landscape"},
    "print-pages": {"all", "ranges"},
    "use-color": {"true", "false"},
    "duplex": {"simplex", "horizontal", "vertical"},
    "collate": {"true", "false"},
    "reverse": {"false"},
    "scale": {"100"},
    "page-set": {"all"},
    "number-up": {"1"},
    "output-file-format": {"pdf"},
}
PAGE_NUMBERS = {"Width", "Height", "MarginTop", "MarginBottom", "MarginLeft", "MarginRight"}
PAGE_NAMES = {"Name", "PPDName", "DisplayName", "Orientation"}


def text(value, limit=256):
    if not isinstance(value, str) or "\0" in value or len(value.encode("utf-8")) > limit:
        raise ValueError("invalid text")
    return str(value)


def request_id(value):
    return isinstance(value, str) and REQUEST_ID.fullmatch(value) is not None


def print_settings(values):
    if not isinstance(values, dict) or len(values) > 32:
        raise ValueError("invalid print settings")
    result = {}
    for key, raw in values.items():
        value = text(raw)
        if key in SETTINGS_ENUMS:
            if value not in SETTINGS_ENUMS[key]:
                raise ValueError("unsupported print setting")
        elif key in {"printer", "paper-format"}:
            pass
        elif key in {"paper-width", "paper-height"}:
            if not re.fullmatch(r"[0-9]{1,4}(?:\.[0-9]{1,6})?", value) or not 0 < float(value) <= 2500:
                raise ValueError("unsupported paper dimensions")
        elif key == "n-copies":
            if not re.fullmatch(r"[1-9][0-9]?", value):
                raise ValueError("unsupported copy count")
        elif key == "page-ranges":
            if not PAGE_RANGES.fullmatch(value):
                raise ValueError("invalid page ranges")
            for interval in value.split(","):
                endpoints = [int(page) for page in interval.split("-")]
                if endpoints[0] > endpoints[-1]:
                    raise ValueError("reversed page range")
        else:
            raise ValueError("unsupported print setting")
        result[str(key)] = value
    if (result.get("print-pages") == "ranges") != ("page-ranges" in result):
        raise ValueError("inconsistent page ranges")
    return result


def page_setup(values):
    if not isinstance(values, dict) or not values.keys() <= PAGE_NAMES | PAGE_NUMBERS:
        raise ValueError("unsupported page setup")
    result = {}
    for key, value in values.items():
        if key in PAGE_NUMBERS:
            if not isinstance(value, (int, float)) or isinstance(value, bool):
                raise ValueError("invalid page measurement")
            value = float(value)
            if not math.isfinite(value) or not 0 <= value <= 2500 or (key in {"Width", "Height"} and value == 0):
                raise ValueError("invalid page measurement")
        else:
            value = text(value)
            if key == "Orientation" and value not in {"portrait", "landscape", "reverse-portrait", "reverse-landscape"}:
                raise ValueError("unsupported orientation")
        result[str(key)] = value
    return result


def check_options(options, allowed):
    if not isinstance(options, dict) or not options.keys() <= allowed:
        raise ValueError("unsupported print options")
    if "modal" in options and not bool(options["modal"]):
        raise ValueError("modeless printing unsupported")
    formats = options.get("supported_output_file_formats")
    if formats is not None and (not isinstance(formats, (tuple, list)) or "pdf" not in formats):
        raise ValueError("PDF rendering unsupported")


def prepare_request(token, parent, title, settings, setup, options):
    check_options(options, {"modal", "accept_label", "supported_output_file_formats",
                            "has_current_page", "has_selected_pages"})
    if options.get("accept_label") or options.get("has_current_page") or options.get("has_selected_pages"):
        raise ValueError("unsupported print dialog options")
    if parent and (not X11_OWNER.fullmatch(parent) or int(parent[4:], 16) == 0):
        raise ValueError("unsupported print owner")
    settings, setup = print_settings(settings), page_setup(setup)
    if settings.keys() & {"printer", "paper-format", "use-color", "duplex"}:
        raise ValueError("unsupported initial printer setting")
    if "," in settings.get("page-ranges", ""):
        raise ValueError("noncontiguous page ranges are unsupported")
    if settings.get("orientation", "portrait") not in {"portrait", "landscape"} or setup.get(
            "Orientation", "portrait") not in {"portrait", "landscape"}:
        raise ValueError("unsupported orientation")
    orientation = settings.pop("orientation", None)
    if orientation:
        if setup.setdefault("Orientation", orientation) != orientation:
            raise ValueError("conflicting orientations")
    for setting, measurement in (("paper-width", "Width"), ("paper-height", "Height")):
        if setting in settings:
            number = float(settings.pop(setting))
            if setup.setdefault(measurement, number) != number:
                raise ValueError("conflicting paper dimensions")
    if any(not 10 <= setup[key] <= 1500 for key in ("Width", "Height") if key in setup):
        raise ValueError("unsupported paper dimensions")
    if ("Width" in setup) != ("Height" in setup):
        raise ValueError("incomplete dimensions")
    result = {"request_id": token, "scope": "window" if parent else "application",
              "title": text(title, 4096) or "Print", "settings": settings, "page_setup": setup}
    if parent:
        result["owner"] = parent
    return result


def is_pdf(fd):
    try:
        info = os.fstat(fd)
        return (stat.S_ISREG(info.st_mode) and 5 < info.st_size <= MAX_PDF
                and os.pread(fd, 5, 0) == b"%PDF-")
    except OSError:
        return False


class PrintTokens:
    def __init__(self, clock=time.monotonic):
        self.clock = clock
        self.entries = {}

    def prune(self):
        now = self.clock()
        self.entries = {token: entry for token, entry in self.entries.items() if entry[2] > now}

    def accept(self, owner, requester_token, result):
        if (not isinstance(result, dict) or result.get("outcome") != "accepted"
                or result.get("request_id") != requester_token or not request_id(result.get("prepare_id"))):
            return None
        settings = print_settings(result["settings"])
        setup = page_setup(result["page_setup"])
        # GTK's file renderer handles ranges and layout itself. Keep copy and
        # collation decisions exclusively on the Mac's print operation.
        settings.update({"n-copies": "1", "collate": "false", "output-file-format": "pdf"})
        self.prune()
        if len(self.entries) >= MAX_REQUESTS:
            return None
        token = secrets.randbelow(2**32 - 1) + 1
        while token in self.entries:
            token = secrets.randbelow(2**32 - 1) + 1
        self.entries[token] = (owner, result["prepare_id"], self.clock() + TOKEN_LIFETIME)
        return {"token": token, "settings": settings, "page-setup": setup}

    def consume(self, owner, token):
        self.prune()
        entry = self.entries.get(token)
        if not entry or entry[0] != owner:
            return None
        del self.entries[token]
        return entry[1]

    def owner_lost(self, unique_name):
        self.entries = {token: entry for token, entry in self.entries.items() if unique_name not in entry[0][:2]}


def create_backend(bus):
    import dbus
    import dbus.service

    name = dbus.service.BusName(BUS_NAME, bus=bus, do_not_queue=True)
    transport = dbus.Interface(bus.get_object(TRANSPORT, TRANSPORT_PATH, introspect=False), TRANSPORT)

    def respond(reply, status, results=None):
        reply(dbus.UInt32(status), dbus.Dictionary(results or {}, signature="sv"))

    class PortalRequest(dbus.service.Object):
        def __init__(self, backend, handle, owner, token, reply):
            super().__init__(bus, handle)
            self.backend, self.handle, self.owner, self.token, self.reply = backend, handle, owner, token, reply
            self.submitting = False

        @dbus.service.method(REQUEST_INTERFACE, sender_keyword="sender")
        def Close(self, sender=None):
            if str(sender) == self.owner[0]:
                self.backend.cancel(self)

    class Backend(dbus.service.Object):
        def __init__(self):
            super().__init__(name, PATH)
            self.pending = {}
            self.tokens = PrintTokens()
            self.watch = bus.add_signal_receiver(self.owner_changed, signal_name="NameOwnerChanged",
                                                 dbus_interface="org.freedesktop.DBus")

        def identity(self, handle, app_id, sender):
            match = REQUEST_PATH.fullmatch(str(handle))
            if not match or str(sender) != str(bus.get_name_owner(FRONTEND)):
                raise ValueError("invalid print frontend")
            caller = ":" + match[1].replace("_", ".")
            if not bus.name_has_owner(caller):
                raise ValueError("print caller disappeared")
            return (str(sender), caller, text(app_id))

        def begin(self, handle, owner, token, reply):
            if handle in self.pending or len(self.pending) >= MAX_REQUESTS:
                raise ValueError("too many print requests")
            record = PortalRequest(self, handle, owner, token, reply)
            self.pending[handle] = record
            return record

        def finish(self, record, status, results=None):
            if self.pending.get(record.handle) is not record:
                return
            self.pending.pop(record.handle)
            record.remove_from_connection()
            respond(record.reply, status, results)

        def cancel(self, record):
            self.finish(record, 2 if record.submitting else 1)
            try:
                transport.Cancel(record.token, reply_handler=lambda: None, error_handler=lambda error: None)
            except dbus.DBusException:
                pass

        def owner_changed(self, unique_name, old, new):
            if unique_name != old or not old or new:
                return
            unique_name = str(unique_name)
            self.tokens.owner_lost(unique_name)
            for record in tuple(self.pending.values()):
                if unique_name in record.owner[:2]:
                    self.cancel(record)

        def received(self, record, raw, prepared):
            if self.pending.get(record.handle) is not record:
                return
            outcome = 2
            results = None
            try:
                result = json.loads(str(raw))
                if result.get("request_id") == record.token:
                    if result.get("outcome") == "cancelled":
                        outcome = 1
                    elif result.get("outcome") == "accepted":
                        if prepared:
                            selected = self.tokens.accept(record.owner, record.token, result)
                            if selected:
                                results = {
                                    "token": dbus.UInt32(selected["token"]),
                                    "settings": dbus.Dictionary(selected["settings"], signature="sv"),
                                    "page-setup": dbus.Dictionary(selected["page-setup"], signature="sv"),
                                }
                                outcome = 0
                        else:
                            outcome = 0
            except (TypeError, ValueError, KeyError, AttributeError, OverflowError):
                pass
            self.finish(record, outcome, results)

        def dispatch(self, record, method, request, *args, prepared=False):
            try:
                method(json.dumps(request, ensure_ascii=False), *args, timeout=REQUEST_TIMEOUT,
                       reply_handler=lambda raw: self.received(record, raw, prepared),
                       error_handler=lambda error: self.finish(record, 2))
            except dbus.DBusException:
                self.finish(record, 2)

        @dbus.service.method(INTERFACE, in_signature="osssa{sv}a{sv}a{sv}", out_signature="ua{sv}",
                             sender_keyword="sender", async_callbacks=("reply", "error"))
        def PreparePrint(self, handle, app_id, parent, title, settings, setup, options, sender, reply, error):
            try:
                owner = self.identity(handle, app_id, sender)
                token = secrets.token_hex(16)
                request = prepare_request(token, str(parent), str(title), settings, setup, options)
                record = self.begin(handle, owner, token, reply)
            except (ValueError, dbus.DBusException):
                respond(reply, 2)
                return
            self.dispatch(record, transport.PreparePrint, request, prepared=True)

        @dbus.service.method(INTERFACE, in_signature="osssha{sv}", out_signature="ua{sv}",
                             sender_keyword="sender", async_callbacks=("reply", "error"))
        def Print(self, handle, app_id, parent, title, pdf, options, sender, reply, error):
            fd = pdf.take()
            try:
                owner = self.identity(handle, app_id, sender)
                check_options(options, {"modal", "token", "supported_output_file_formats"})
                portal_token = options.get("token")
                prepared = self.tokens.consume(owner, int(portal_token)) if isinstance(portal_token, dbus.UInt32) else None
                if not prepared or not is_pdf(fd):
                    raise ValueError("unprepared or unsupported PDF")
                token = secrets.token_hex(16)
                record = self.begin(handle, owner, token, reply)
                record.submitting = True
                self.dispatch(record, transport.PrintPDF, {"request_id": token, "prepare_id": prepared},
                              dbus.types.UnixFd(fd))
            except (ValueError, OSError, dbus.DBusException):
                respond(reply, 2)
            finally:
                os.close(fd)

    return Backend()


def main():
    import dbus
    from dbus.mainloop.glib import DBusGMainLoop
    from gi.repository import GLib

    DBusGMainLoop(set_as_default=True)
    bus = dbus.SessionBus()
    bus.get_name_owner(TRANSPORT)
    backend = create_backend(bus)
    GLib.MainLoop().run()
    return backend


if __name__ == "__main__":
    main()
