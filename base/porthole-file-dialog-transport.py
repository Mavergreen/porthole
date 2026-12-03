"""Generic native chooser transport. No app or notification dependencies."""
import json
import secrets
import re
from urllib.parse import urlsplit, unquote

CAPABILITY = 'porthole.file-dialogs'
REVEAL_CAPABILITY = 'porthole.file-reveal'
FILE_MANAGER = 'org.freedesktop.FileManager1'
FILE_MANAGER_PATH = '/org/freedesktop/FileManager1'
MAX_BYTES = 262144
BUS_NAME = 'dev.mavergreen.Porthole.FileDialogs'
OBJECT_PATH = '/dev/mavergreen/Porthole/FileDialogs'


def valid_uri(value):
    if not isinstance(value, str) or '\0' in value:
        return False
    try:
        parsed = urlsplit(value)
        path = unquote(parsed.path, errors='strict')
        return (parsed.scheme == 'file' and not parsed.netloc and not parsed.query and not parsed.fragment
                and path.startswith('/Mac/') and '\0' not in path and '..' not in path.split('/'))
    except (ValueError, UnicodeError):
        return False


def forward_reveal(sources, folders, uris):
    if not 0 < len(uris) <= 32 or any(not valid_uri(uri) for uri in uris):
        raise ValueError('Expected Mac file URIs')
    paths = [unquote(urlsplit(uri).path, errors='strict') for uri in uris]
    if any('.' in path.split('/') for path in paths) or sum(len(p.encode('utf-8')) for p in paths) > 65536:
        raise ValueError('Invalid Mac file paths')
    viewers = [source for source in sources if getattr(source, 'porthole_file_reveal', False)]
    if len(viewers) != 1:
        raise ValueError('No single Mac viewer supports revealing files')
    viewers[0].send('porthole-file-reveal', int(folders), paths)


def parent_window_id(parent, windows):
    if not isinstance(parent,str) or re.fullmatch(r'x11:[0-9a-fA-F]{1,8}',parent) is None:
        return 0
    xid=int(parent[4:],16)
    for wid,window in windows.items():
        try:
            if int(window.get_property('xid'))==xid:
                return int(wid)
        except (AttributeError,TypeError,ValueError):
            continue
    return 0


def valid_selection(options, selection):
    if (not isinstance(options, dict) or not isinstance(selection, list) or len(selection) != 2
            or not all(isinstance(item, str) for item in selection)):
        return False
    groups = options.get('groups')
    if not isinstance(groups, list):
        return False
    for group in groups:
        if (isinstance(group, list) and len(group) == 3 and group[0] == selection[0]
                and isinstance(group[2], list)):
            return any(isinstance(item, list) and len(item) == 2 and item[0] == selection[1]
                       for item in group[2])
    return False


class ChooserRouter:
    def __init__(self, limit=32):
        self.pending = {}
        self.limit = limit

    def request(self, peer, owner, request, callback):
        token = request.get('id', secrets.token_hex(16))
        if not isinstance(token, str) or re.fullmatch('[0-9a-f]{32}', token) is None:
            token = secrets.token_hex(16)
            callback(dict(id=token, response=2, results={}))
            return token
        payload = dict(request, id=token)
        try:
            encoded = json.dumps(payload, ensure_ascii=False).encode('utf-8')
        except (ValueError, TypeError, UnicodeError):
            encoded = b''
        if token in self.pending or not peer or len(self.pending) >= self.limit or not encoded or len(encoded) > MAX_BYTES:
            callback(dict(id=token, response=2, results={}))
            return token
        self.pending[token] = (peer, owner, callback, payload)
        try:
            peer.send('porthole-file-dialog', encoded.decode('utf-8'))
        except Exception:
            self._finish(token, 2)
        return token

    def _finish(self, token, response, results=None, cancel_panel=False):
        record = self.pending.pop(token, None)
        if record:
            peer, owner, callback, _ = record
            if cancel_panel:
                try:
                    peer.send('porthole-file-dialog-cancel', token)
                except Exception:
                    pass
            callback(dict(id=token, response=response, results=results or {}))

    def result(self, peer, payload):
        if not isinstance(payload, dict):
            return
        token = payload.get('id')
        if not isinstance(token, str):
            return
        record = self.pending.get(token)
        if not record or record[0] is not peer:
            return
        response, results = payload.get('response'), payload.get('results')
        if type(response) is not int or response not in (0, 1, 2) or not isinstance(results, dict):
            self._finish(token, 2)
        elif response == 0 and record[3].get('operation') == 'SelectPair':
            selected = results.get('selected')
            if valid_selection(record[3].get('options'), selected):
                self._finish(token, 0, {'selected': selected})
            else:
                self._finish(token, 2)
        elif response == 0:
            uris = results.get('uris')
            if not isinstance(uris, list) or not uris or len(uris) > 1024 or not all(valid_uri(uri) for uri in uris):
                self._finish(token, 2)
            else:
                self._finish(token, 0, results)
        else:
            self._finish(token, response)

    def cancel(self, token, owner):
        record = self.pending.get(token)
        if record and record[1] == owner:
            self._finish(token, 1, cancel_panel=True)

    def owner_lost(self, owner):
        for token, record in tuple(self.pending.items()):
            if record[1] == owner:
                self._finish(token, 1, cancel_panel=True)

    def disconnected(self, peer):
        for token, record in tuple(self.pending.items()):
            if record[0] is peer:
                self._finish(token, 1)

    def close(self):
        for token in tuple(self.pending):
            self._finish(token, 1, cancel_panel=True)


def install_server(namespace):
    """Patch the generic server base, independently of notification settings."""
    import inspect
    cls = namespace.get('ServerBase')
    if not cls or getattr(cls, '_porthole_file_dialogs_installed', False):
        return bool(cls)
    expected = {'__init__': ('self',), 'setup': ('self',),
                'parse_hello': ('self', 'ss', 'c'), 'cleanup_protocol': ('self', 'protocol'),
                'get_server_features': ('self', 'server_source'), 'init_packet_handlers': ('self',)}
    originals = {}
    for name, parameters in expected.items():
        method = getattr(cls, name, None)
        if not callable(method) or tuple(inspect.signature(method).parameters) != parameters:
            return False
        originals[name] = method

    def init(self):
        originals['__init__'](self)
        self.porthole_choosers = ChooserRouter()
        self.porthole_chooser_service = None

    def setup(self):
        originals['setup'](self)
        try:
            self.porthole_chooser_service = create_service(self)
        except Exception:
            # Incompatible/disabled D-Bus must not break the display server.
            print('Porthole file-dialog transport unavailable', flush=True)

    def parse_hello(self, ss, c):
        ss.porthole_file_reveal = c.boolget(REVEAL_CAPABILITY, False)
        ss.porthole_file_dialogs = c.boolget(CAPABILITY, False)
        return originals['parse_hello'](self, ss, c)

    def features(self, server_source=None):
        result = originals['get_server_features'](self, server_source)
        result[CAPABILITY] = self.porthole_chooser_service is not None
        result[REVEAL_CAPABILITY] = bool(getattr(self.porthole_chooser_service, "file_manager", None))
        return result

    def handlers(self):
        originals['init_packet_handlers'](self)
        self.add_packets('porthole-file-dialog-result', main_thread=True)

    def process_result(self, protocol, packet):
        source = self.get_server_source(protocol)
        if source is None or len(packet) != 2:
            return
        raw = packet[1]
        if not isinstance(raw, (str, bytes)) or len(raw) > MAX_BYTES:
            return
        try:
            payload = json.loads(raw)
        except (ValueError, UnicodeError):
            return
        self.porthole_choosers.result(source, payload)

    def cleanup_protocol(self, protocol):
        source = self.get_server_source(protocol)
        if source is not None:
            self.porthole_choosers.disconnected(source)
        return originals['cleanup_protocol'](self, protocol)

    cls.__init__, cls.setup = init, setup
    cls.parse_hello, cls.get_server_features = parse_hello, features
    cls.init_packet_handlers, cls.cleanup_protocol = handlers, cleanup_protocol
    cls._process_porthole_file_dialog_result = process_result
    cls._porthole_file_dialogs_installed = True
    return True


def create_service(server):
    import dbus
    import dbus.service
    from dbus.mainloop.glib import DBusGMainLoop
    DBusGMainLoop(set_as_default=True)
    bus = dbus.SessionBus()
    name = dbus.service.BusName(BUS_NAME, bus=bus, do_not_queue=True)

    class FileManager(dbus.service.Object):
        def show(self, uris, folders):
            try:
                forward_reveal(server._server_sources.values(), folders, uris)
            except (ValueError, OSError) as error:
                raise dbus.exceptions.DBusException(str(error)) from None

        @dbus.service.method(FILE_MANAGER, in_signature='ass', out_signature='')
        def ShowItems(self, uris, startup_id):
            self.show(uris, False)

        @dbus.service.method(FILE_MANAGER, in_signature='ass', out_signature='')
        def ShowFolders(self, uris, startup_id):
            self.show(uris, True)

    class Service(dbus.service.Object):
        def __init__(self):
            super().__init__(name, OBJECT_PATH)
            self.file_manager = None
            try:
                file_manager_name = dbus.service.BusName(FILE_MANAGER, bus=bus, do_not_queue=True)
            except dbus.exceptions.NameExistsException:
                pass
            else:
                self.file_manager = FileManager(file_manager_name, FILE_MANAGER_PATH)
            self.owner_watch = bus.add_signal_receiver(self.owner_changed,
                signal_name='NameOwnerChanged', dbus_interface='org.freedesktop.DBus')

        def owner_changed(self, owner, old, new):
            if old and not new:
                server.porthole_choosers.owner_lost(str(owner))

        @dbus.service.method(BUS_NAME, in_signature='s', out_signature='s',
                             sender_keyword='sender', async_callbacks=('reply', 'error'))
        def Request(self, raw, sender, reply, error):
            try:
                if len(raw.encode('utf-8')) > MAX_BYTES:
                    raise ValueError('oversized request')
                request = json.loads(str(raw))
                if not isinstance(request, dict) or request.get('operation') not in ('OpenFile', 'SaveFile', 'SaveFiles', 'SelectPair'):
                    raise ValueError('invalid operation')
                request['parent_wid']=parent_window_id(request.get('parent'),getattr(server,'_id_to_window',{}))
                if request['operation'] == 'SelectPair':
                    options = request.get('options')
                    if (not request['parent_wid'] or not isinstance(options, dict)
                            or not valid_selection(options, options.get('selected'))):
                        raise ValueError('invalid choice sheet')
                candidates = [source for source in server._server_sources.values()
                              if getattr(source, 'porthole_file_dialogs', False)]
                # Multiple viewers have no unambiguous panel owner; fail explicitly.
                source = candidates[0] if len(candidates) == 1 else None
                server.porthole_choosers.request(source, str(sender), request,
                    lambda result: reply(json.dumps(result, ensure_ascii=False)))
            except (ValueError, TypeError, UnicodeError):
                error(dbus.exceptions.DBusException('Invalid chooser request'))

        @dbus.service.method(BUS_NAME, in_signature='s', out_signature='', sender_keyword='sender')
        def Cancel(self, token, sender=None):
            server.porthole_choosers.cancel(str(token), str(sender))

    return Service()


def install():
    import importlib.util
    from pathlib import Path
    spec = importlib.util.find_spec('xpra.server.base')
    path = Path(spec.origin)
    source = path.read_text()
    marker = '# Porthole native file dialogs v1'
    if marker in source:
        return
    hook = '''
# Porthole native file dialogs v1
import importlib.util as _porthole_fd_import
_porthole_fd_spec = _porthole_fd_import.spec_from_file_location('porthole_file_dialog_transport', '/usr/local/lib/porthole-file-dialog-transport.py')
_porthole_fd_module = _porthole_fd_import.module_from_spec(_porthole_fd_spec)
_porthole_fd_spec.loader.exec_module(_porthole_fd_module)
if not _porthole_fd_module.install_server(globals()):
    raise RuntimeError('unsupported Xpra file-dialog integration')
'''
    path.write_text(source + hook)


if __name__ == '__main__':
    import sys
    if sys.argv[1:] != ['--install']:
        raise SystemExit('usage: porthole-file-dialog-transport.py --install')
    install()
