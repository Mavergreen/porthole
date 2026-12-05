# platform: host-agnostic -- runs in the Linux guest or its build
"""Feature-checked generic Xpra notification reply support (no app-specific send).

Append install_forwarder(globals()) to xpra.dbus.notifications and
install_server(globals()) to xpra.server.subsystem.notification. Import this file
by absolute path; installation is idempotent and leaves incompatible modules alone.
"""
import inspect
import re
import weakref
import time

CAPABILITY = 'porthole.notification-replies'
TOKEN_HINT = 'x-porthole-reply-token'
REPLY_INTERFACE = 'dev.mavergreen.Porthole.NotificationReply'
REPLY_PATH = '/dev/mavergreen/Porthole/NotificationReply'
MAX_TEXT_BYTES = 65536
CAPNAV = 'porthole.notification-navigation'
NAVIGATION_HINT = 'x-porthole-navigation-target'
NAVIGATION_INTERFACE = 'dev.mavergreen.Porthole.NotificationNavigation'
NAVIGATION_PATH = '/dev/mavergreen/Porthole/NotificationNavigation'
NAVIGATION_STATUSES = ('opened', 'not-found', 'profile-mismatch', 'unsupported', 'unavailable', 'unknown', 'canceled')


CAPACTIONS = 'porthole.notification-actions'
CAPIMAGES = 'porthole.notification-images'
IMAGE_HINT = 'x-porthole-image'


def valid_image(value):
    if not isinstance(value, (bytes, bytearray, memoryview, list, tuple)):
        return None
    size = value.nbytes if isinstance(value, memoryview) else len(value)
    if not 33 <= size <= 262144:
        return None
    if isinstance(value, (list, tuple)) and not all(isinstance(byte, int) and not isinstance(byte, bool) and 0 <= byte <= 255 for byte in value):
        return None
    try:
        data = bytes(value)
        if not 33 <= len(data) <= 262144 or data[:8] != b'\x89PNG\r\n\x1a\n' or data[8:16] != b'\0\0\0\rIHDR':
            return None
        width, height = int.from_bytes(data[16:20], 'big'), int.from_bytes(data[20:24], 'big')
        return data if 0 < width <= 256 and 0 < height <= 256 else None
    except (TypeError, ValueError, OverflowError):
        return None


def custom_actions(value):
    if not isinstance(value, (list, tuple)) or len(value) % 2 or len(value) > 28:
        return []
    seen = {'default', 'inline-reply'}
    try:
        for index in range(0, len(value), 2):
            key, label = value[index:index+2]
            if not isinstance(key, str) or not isinstance(label, str) or not key or not label or key in seen or '\0' in key or '\0' in label or len(key.encode('utf-8')) > 128 or len(label.encode('utf-8')) > 256:
                return []
            seen.add(key)
    except UnicodeError:
        return []
    return list(value)


def valid_token(token):
    return isinstance(token, str) and re.fullmatch('[0-9a-f]{32}', token) is not None


def valid_text(text):
    if not isinstance(text, str) or not text.strip() or '\0' in text:
        return False
    try:
        return len(text.encode('utf-8')) <= MAX_TEXT_BYTES
    except UnicodeError:
        return False


def valid_target(target):
    if not isinstance(target, str) or not target or '\0' in target:
        return False
    try:
        return len(target.encode('utf-8')) <= 4096
    except UnicodeError:
        return False


class NavigationRouter:
    """One bounded, latest-wins navigation operation for each connected viewer."""
    def __init__(self, call, schedule, cancel, clock=time.monotonic, wall_clock=time.time):
        self.call, self.schedule, self.cancel, self.clock = call, schedule, cancel, clock
        self.viewers = weakref.WeakKeyDictionary()
        self.wall_clock = wall_clock

    def current(self, record):
        viewer = record['viewer']()
        return viewer is not None and self.viewers.get(viewer) is record and record['available']()

    def clear_work(self, record):
        for field in ('deadline_timer', 'retry_timer'):
            timer = record.get(field)
            record[field] = None
            if timer is not None:
                self.cancel(timer)
        cancel_call = record.get('cancel_call')
        record['cancel_call'] = None
        if cancel_call:
            cancel_call()

    def abandon(self, record):
        self.clear_work(record)
        viewer = record['viewer']()
        if viewer is not None and self.viewers.get(viewer) is record:
            self.viewers.pop(viewer, None)

    def finish(self, record, status):
        if not self.current(record):
            self.abandon(record)
            return False
        if record.get('status') is not None:
            return False
        self.clear_work(record)
        record['status'] = status
        record['respond'](status)
        return False

    def navigate(self, viewer, request, target, respond, available=lambda: True):
        old = self.viewers.get(viewer)
        if old and old['request'] == request:
            if old['target'] != target:
                respond('unsupported')
            elif old.get('status') is not None:
                respond(old['status'])
            return
        if old:
            self.finish(old, 'canceled')
            self.clear_work(old)
        record = dict(viewer=weakref.ref(viewer), request=request, target=target,
                      respond=respond, available=available, status=None, deadline=self.clock() + 30,
                      deadline_ms=int(self.wall_clock() * 1000) + 30000,
                      deadline_timer=None, retry_timer=None, cancel_call=None)
        self.viewers[viewer] = record

        def expired():
            record['deadline_timer'] = None
            return self.finish(record, 'unavailable')

        record['deadline_timer'] = self.schedule(30000, expired)
        self.attempt(record)

    def attempt(self, record):
        record['retry_timer'] = None
        if not self.current(record):
            self.abandon(record)
            return False
        if record.get('status') is not None:
            return False
        if self.clock() >= record['deadline']:
            return self.finish(record, 'unavailable')

        def result(status):
            if not self.current(record):
                self.abandon(record)
                return
            if record.get('status') is not None:
                return
            record['cancel_call'] = None
            if status == 'not-ready':
                record['retry_timer'] = self.schedule(250, lambda: self.attempt(record))
            else:
                self.finish(record, status if status in NAVIGATION_STATUSES else 'unknown')

        cancel_call = self.call(record['request'], record['target'], record['deadline_ms'], result)
        if self.current(record) and record.get('status') is None and record['retry_timer'] is None:
            record['cancel_call'] = cancel_call
        elif cancel_call:
            cancel_call()
        return False

    def close(self):
        for record in tuple(self.viewers.values()):
            self.finish(record, 'canceled')
            self.clear_work(record)
        self.viewers.clear()


def reply_token(actions, hints):
    if not isinstance(actions, (list, tuple)) or len(actions) % 2 or 'inline-reply' not in actions[::2]:
        return None
    token = hints.get(TOKEN_HINT) if hasattr(hints, 'get') else None
    return str(token) if valid_token(token) else None


class ReplyRegistry:
    """Only notifications delivered to a viewer may authorize its exact token."""
    def __init__(self):
        self.active = {}
        self.used = set()

    def show(self, nid, token, owner):
        self.close(nid)
        if valid_token(token) and isinstance(owner, str) and owner.startswith(':') and token not in self.used:
            self.used.add(token)
            self.active[int(nid)] = {'token': token, 'owner': owner, 'viewers': ()}
            return True
        return False

    def bind_viewers(self, nid, viewers):
        if int(nid) in self.active:
            # A retained desktop alert must not keep a disconnected viewer alive.
            references = []
            for viewer in viewers:
                try:
                    references.append(weakref.ref(viewer))
                except TypeError:
                    # Non-weakrefable peers cannot authorize asynchronous replies.
                    continue
            self.active[int(nid)]['viewers'] = tuple(references)

    def consume(self, nid, token, viewer):
        record = self.active.get(nid)
        if not record or record['token'] != token or not any(viewer is reference() for reference in record['viewers']):
            return None
        self.active.pop(nid)
        return record['owner']

    def close(self, nid):
        self.active.pop(int(nid), None)

    def owner_lost(self, owner):
        for nid, record in tuple(self.active.items()):
            if record['owner'] == owner:
                self.close(nid)


def _namespace(module):
    return module if isinstance(module, dict) else vars(module)


def _parameters(method, expected):
    try:
        return tuple(inspect.signature(method).parameters) == tuple(expected)
    except (TypeError, ValueError):
        return False


def install_forwarder(module):
    ns = _namespace(module)
    cls = ns.get('DBUSNotificationsForwarder')
    parser = ns.get('parse_dbus_hints')
    capabilities = ns.get('get_capabilities')
    if cls is not None and getattr(cls, '_porthole_reply_installed', False):
        return True
    required = ('__init__', 'Notify', 'CloseNotification', 'notification_closed', 'ActionInvoked', 'release')
    if not cls or not all(callable(getattr(cls, name, None)) for name in required) or not callable(parser) or not callable(capabilities):
        return False
    if not _parameters(cls.Notify, ('self', 'app_name', 'replaces_nid', 'app_icon', 'summary', 'body', 'actions', 'hints', 'expire_timeout')):
        return False
    if not _parameters(cls.__init__, ('self', 'bus', 'notify_callback', 'close_callback')):
        return False
    for method, parameters in (('CloseNotification', ('self', 'nid')),
                               ('notification_closed', ('self', 'nid', 'reason')),
                               ('release', ('self',))):
        if not _parameters(getattr(cls, method), parameters):
            return False
    if getattr(cls.ActionInvoked, '_dbus_signature', None) != 'us' or getattr(cls.ActionInvoked, '_dbus_interface', None) != 'org.freedesktop.Notifications':
        return False
    try:
        import dbus
        import dbus.service
        from gi.repository import GLib
        if not issubclass(cls, dbus.service.Object) or 'actions' not in capabilities():
            return False
    except ImportError:
        return False

    class ReplyForwarder(cls):
        _porthole_reply_installed = True

        def __init__(self, bus, notify_callback=None, close_callback=None):
            self.porthole_replies = ReplyRegistry()
            self._porthole_pending = {}
            self.porthole_navigation = NavigationRouter(self.open_target,
                lambda milliseconds, callback: GLib.timeout_add(milliseconds, callback), GLib.source_remove)
            self._porthole_owner = None

            def forward(*args):
                nid, actions, hints = int(args[1]), args[7], args[8]
                token = reply_token(actions, hints)
                eligible = self.porthole_replies.show(nid, token, self._porthole_owner)
                if not eligible and TOKEN_HINT in hints:
                    hints = dict(hints)
                    hints.pop(TOKEN_HINT, None)
                    args = args[:8] + (hints,) + args[9:]
                if notify_callback:
                    notify_callback(*args)

            cls.__init__(self, bus, forward, close_callback)
            self._porthole_owner_match = bus.add_signal_receiver(
                self._porthole_owner_changed, signal_name='NameOwnerChanged',
                dbus_interface='org.freedesktop.DBus', bus_name='org.freedesktop.DBus')

        @dbus.service.method('org.freedesktop.Notifications', in_signature='susssasa{sv}i', out_signature='u', sender_keyword='sender')
        def Notify(self, app_name, replaces_nid, app_icon, summary, body, actions, hints, expire_timeout, sender=None):
            if replaces_nid:
                self.porthole_replies.close(replaces_nid)
            self._porthole_owner = str(sender) if sender else None
            try:
                return cls.Notify(self, app_name, replaces_nid, app_icon, summary, body, actions, hints, expire_timeout)
            finally:
                self._porthole_owner = None

        def _porthole_owner_changed(self, name, old_owner, new_owner):
            if str(name).startswith(':') and old_owner and not new_owner:
                self.porthole_replies.owner_lost(str(name))
                for owner, finish in tuple(self._porthole_pending.values()):
                    if owner == str(name):
                        finish('unknown')

        def submit_reply(self, owner, token, text, callback):
            key = object()
            timer = [None]
            done = [False]

            def finish(status, timed_out=False):
                if done[0]:
                    return False
                done[0] = True
                self._porthole_pending.pop(key, None)
                if timer[0] is not None and not timed_out:
                    GLib.source_remove(timer[0])
                callback(str(status) if status in ('accepted', 'rejected', 'unknown') else 'unknown')
                return False

            self._porthole_pending[key] = (owner, finish)
            timer[0] = GLib.timeout_add_seconds(120, lambda: finish('unknown', True))
            try:
                proxy = self.bus.get_object(owner, REPLY_PATH, introspect=False)
                interface = dbus.Interface(proxy, REPLY_INTERFACE)
                interface.SubmitReply(token, text, reply_handler=finish,
                    error_handler=lambda unused: finish('unknown'), timeout=120)
            except Exception:
                finish('unknown')

        def open_target(self, request, target, deadline_ms, callback):
            def failed(error):
                name = error.get_dbus_name() if hasattr(error, 'get_dbus_name') else ''
                callback('not-ready' if name in ('org.freedesktop.DBus.Error.ServiceUnknown',
                    'org.freedesktop.DBus.Error.NameHasNoOwner', 'org.freedesktop.DBus.Error.NoReply',
                    'org.freedesktop.DBus.Error.Disconnected') else 'unknown')
            try:
                pending = self.bus.call_async(NAVIGATION_INTERFACE, NAVIGATION_PATH,
                    NAVIGATION_INTERFACE, 'OpenTarget', 'ssx', (request, target, deadline_ms),
                    callback, failed, timeout=30)
                return pending.cancel
            except Exception:
                callback('not-ready')
                return None

        @dbus.service.method('org.freedesktop.Notifications', in_signature='u')
        def CloseNotification(self, nid):
            self.porthole_replies.close(nid)
            return cls.CloseNotification(self, nid)

        def notification_closed(self, nid, reason):
            self.porthole_replies.close(nid)
            return cls.notification_closed(self, nid, reason)

        @dbus.service.signal('org.freedesktop.Notifications', signature='us')
        def ActionInvoked(self, nid, action_key):
            self.porthole_replies.close(nid)

        def release(self):
            self.porthole_navigation.close()
            self._porthole_owner_match.remove()
            for unused, finish in tuple(self._porthole_pending.values()):
                finish('unknown')
            self.porthole_replies.active.clear()
            return cls.release(self)

    def parse_hints(hints):
        result = parser(hints)
        token = hints.get(TOKEN_HINT)
        if valid_token(token):
            result[TOKEN_HINT] = str(token)
        target = hints.get(NAVIGATION_HINT)
        if valid_target(target):
            result[NAVIGATION_HINT] = str(target)
        image = valid_image(hints.get(IMAGE_HINT)) if hints.get(IMAGE_HINT) is not None else None
        if image is not None:
            result[IMAGE_HINT] = image
        return result

    def get_capabilities():
        return list(capabilities()) + [CAPABILITY, CAPNAV, CAPACTIONS, CAPIMAGES]

    ns['parse_dbus_hints'] = parse_hints
    ns['get_capabilities'] = get_capabilities
    ns['DBUSNotificationsForwarder'] = ReplyForwarder
    return True


def _wire_text(value):
    if isinstance(value, bytes):
        try:
            return value.decode('utf-8')
        except UnicodeError:
            return None
    return value if isinstance(value, str) else None


def install_server(module):
    ns = _namespace(module)
    cls = ns.get('NotificationForwarder')
    if cls is not None and getattr(cls, '_porthole_reply_installed', False):
        return True
    names = ('get_server_features', 'init_packet_handlers', 'do_notify_callback')
    if not cls or not all(callable(getattr(cls, name, None)) for name in names) or not callable(ns.get('get_sources_by_type')) or ns.get('NotificationConnection') is None:
        return False
    if not _parameters(cls.get_server_features, ('self', '_source')) or not _parameters(cls.init_packet_handlers, ('self',)):
        return False
    if not _parameters(cls.do_notify_callback, ('self', 'dbus_id', 'nid', 'app_name', 'replaces_nid', 'app_icon', 'summary', 'body', 'actions', 'hints', 'expire_timeout')):
        return False
    original_features, original_handlers, original_notify = (getattr(cls, name) for name in names)

    def features(self, _source=None):
        result = original_features(self, _source)
        forwarder = self.notifications_forwarder
        if forwarder and getattr(forwarder, '_porthole_reply_installed', False):
            result[CAPABILITY] = True
            result[CAPNAV] = True
        return result

    def handlers(self):
        original_handlers(self)
        if self.notifications:
            self.add_packets('notification-reply', 'notification-navigate', main_thread=True)

    def notify(self, *args, **kwargs):
        result = original_notify(self, *args, **kwargs)
        nf = self.notifications_forwarder
        if nf and hasattr(nf, 'porthole_replies'):
            nid = args[1] if len(args) > 1 else kwargs.get('nid')
            viewers = ns['get_sources_by_type'](self, ns['NotificationConnection'])
            nf.porthole_replies.bind_viewers(nid, (source for source in viewers
                if getattr(source, 'send_notifications', False)
                and getattr(source, 'hello_sent', False)
                and not getattr(source, 'suspended', False)))
        return result

    def process(self, proto, packet):
        source = self.get_server_source(proto)
        if source is None:
            return
        nid = packet[1] if len(packet) > 1 and type(packet[1]) is int and 0 <= packet[1] <= 2**32-1 else 0
        token = _wire_text(packet[2]) if len(packet) > 2 else None
        text = _wire_text(packet[3]) if len(packet) > 3 else None

        def result(status):
            # Reconnecting to a different source never receives an old session ack.
            if self.get_server_source(proto) is source:
                source.send('notification-reply-result', nid, token or '', status)

        nf = self.notifications_forwarder
        if not self.notifications or not nf or not getattr(nf, '_porthole_reply_installed', False):
            result('unsupported')
            return
        if len(packet) != 4 or not valid_token(token) or not valid_text(text):
            result('rejected')
            return
        owner = nf.porthole_replies.consume(nid, token, source)
        if owner is None:
            result('rejected')
            return
        nf.submit_reply(owner, token, text, result)

    def navigate(self, proto, packet):
        source = self.get_server_source(proto)
        if source is None or not self.notifications or not isinstance(source, ns['NotificationConnection']):
            return
        if not getattr(source, 'send_notifications', False) or not getattr(source, 'hello_sent', False) or getattr(source, 'suspended', False):
            return
        request = _wire_text(packet[1]) if len(packet) > 1 else None
        target = _wire_text(packet[2]) if len(packet) > 2 else None
        if not valid_token(request):
            return
        reference = weakref.ref(source)

        def available():
            peer = reference()
            return peer is not None and self.get_server_source(proto) is peer and getattr(peer, 'send_notifications', False) and getattr(peer, 'hello_sent', False) and not getattr(peer, 'suspended', False)

        def result(status):
            if available():
                reference().send('notification-navigation-result', request, status)

        nf = self.notifications_forwarder
        if len(packet) != 3 or not valid_target(target):
            result('unsupported')
        elif not nf or not hasattr(nf, 'porthole_navigation'):
            result('unsupported')
        else:
            nf.porthole_navigation.navigate(source, request, target, result, available)

    cls.get_server_features = features
    cls.init_packet_handlers = handlers
    cls.do_notify_callback = notify
    cls._process_notification_reply = process
    cls._process_notification_navigate = navigate
    cls._porthole_reply_installed = True
    return True


def install_bootstraps():
    """Image-build installer; discover paths without importing server modules."""
    import importlib.util
    import os
    from pathlib import Path
    import stat
    import tempfile
    helper = str(Path(__file__).resolve())
    marker = '# Porthole notification reply extension (feature-checked)'
    changes = []
    for module_name, hook in (('xpra.dbus.notifications', 'install_forwarder'),
                              ('xpra.server.subsystem.notification', 'install_server')):
        spec = importlib.util.find_spec(module_name)
        if spec is None or not spec.origin:
            raise RuntimeError('Xpra notification module unavailable')
        path = Path(spec.origin)
        source = path.read_text()
        if marker in source:
            continue
        bootstrap = "\n\n" + marker + "\n" + f"""try:
    import importlib.util as _porthole_importlib
    _porthole_spec = _porthole_importlib.spec_from_file_location('porthole_notification_replies', {helper!r})
    _porthole_extension = _porthole_importlib.module_from_spec(_porthole_spec)
    _porthole_spec.loader.exec_module(_porthole_extension)
    _porthole_extension.{hook}(globals())
except Exception:
    pass  # Leave ordinary Xpra notifications available on incompatibility.
"""
        patched = source + bootstrap
        compile(patched, str(path), 'exec')
        changes.append((path, patched, stat.S_IMODE(path.stat().st_mode)))
    for path, patched, mode in changes:
        fd, temporary = tempfile.mkstemp(prefix='.porthole-replies-', dir=path.parent)
        try:
            with os.fdopen(fd, 'w') as stream:
                stream.write(patched)
            os.chmod(temporary, mode)
            os.replace(temporary, path)
        finally:
            if os.path.exists(temporary):
                os.unlink(temporary)
    return 0


if __name__ == '__main__':
    import argparse
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--install', action='store_true', required=True)
    parser.parse_args()
    raise SystemExit(install_bootstraps())
