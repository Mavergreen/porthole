# platform: host-agnostic -- runs in the Linux guest or its build
"""Generic native chooser transport. No app or notification dependencies."""
import json
import os
import stat
import time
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
NATIVE_UI_CAPABILITY = 'porthole.native-ui.v1'
NATIVE_UI_KINDS = ('form', 'alert', 'popup', 'color', 'font')
PRINT_KIND = 'print'
MAX_PDF_BYTES = 8 * 1024 * 1024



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


def native_ui_token(token):
    return isinstance(token, str) and re.fullmatch('[0-9a-f]{32}', token)


def native_ui_values_valid(request, action_id, values):
    actions = request.get('actions')
    if not isinstance(actions, list) or not any(
        isinstance(action, dict) and action.get('id') == action_id
        and action.get('enabled', True) is True and action.get('cancel', False) is False
        for action in actions
    ):
        return False
    fields = request.get('fields')
    if not isinstance(fields, list) or not isinstance(values, dict):
        return False
    checked = set()
    for field in fields:
        if not isinstance(field, dict) or not isinstance(field.get('id'), str):
            return False
        key, kind = field['id'], field.get('type')
        if kind == 'label':
            continue
        if key in checked or key not in values:
            return False
        checked.add(key)
        value = values[key]
        if kind == 'text':
            if not isinstance(value, str) or '\0' in value or len(value.encode('utf-8')) > 4096:
                return False
        elif kind == 'bool':
            if type(value) is not bool:
                return False
        elif kind == 'color':
            alpha = field.get('alpha')
            if (request.get('kind') != 'color' or type(alpha) is not bool
                    or not isinstance(value, list) or len(value) != 4
                    or any(type(component) is not int or not 0 <= component <= 65535 for component in value)
                    or (not alpha and value[3] != 65535)):
                return False
        elif kind == 'integer':
            low, high = field.get('min'), field.get('max')
            if (type(value) is not int or type(low) is not int or type(high) is not int
                    or not low <= value <= high or abs(value) > 9007199254740991):
                return False
        elif kind in ('choice', 'multi_choice'):
            dependency = field.get('depends_on')
            if dependency is not None:
                parent = values.get(dependency) if isinstance(dependency, str) else None
                branches = field.get('options_by_value')
                options = branches.get(parent) if isinstance(parent, str) and isinstance(branches, dict) else None
            else:
                options = field.get('options')
            if not isinstance(options, list):
                return False
            candidates = [option.get('id') for option in options
                          if isinstance(option, dict) and option.get('enabled', True) is True]
            chosen = [value] if kind == 'choice' else value
            if (not isinstance(chosen, list) or not all(isinstance(item, str) and item in candidates for item in chosen)
                    or len(set(chosen)) != len(chosen)):
                return False
        else:
            return False
    return checked == values.keys()


class NativeUIRequest:
    def __init__(self, viewer, owner, request, current, callback):
        self.viewer = viewer
        self.owner = owner
        self.request = request
        self.current = current
        self.callback = callback
        self.shown = False


class NativeUIRouter:
    def __init__(self, limit=32):
        self.pending = {}
        self.limit = limit

    def request(self, viewer, owner, request, wid, current, callback):
        token = request.get('request_id')
        if isinstance(token, str) and token in self.pending:
            callback(dict(request_id=token, outcome='cancelled'))
            return
        if (not native_ui_token(token) or request.get('kind') not in (*NATIVE_UI_KINDS, PRINT_KIND)
                or request.get('kind') not in getattr(viewer, 'porthole_native_ui', ())
                or len(self.pending) >= self.limit):
            callback(dict(request_id=token, outcome='unavailable'))
            return
        try:
            encoded = json.dumps({'request': request, 'wid': wid}, ensure_ascii=False, allow_nan=False)
            if len(encoded.encode('utf-8')) > MAX_BYTES:
                raise ValueError('oversized native UI request')
        except (ValueError, TypeError, UnicodeError):
            callback(dict(request_id=token, outcome='unavailable'))
            return
        self.pending[token] = NativeUIRequest(viewer, owner, request, current, callback)
        try:
            viewer.send('porthole-native-ui-request', encoded)
        except Exception:
            self.finish(token, 'cancelled')

    def presented(self, viewer, token):
        record = self.pending.get(token)
        if record and record.viewer is viewer:
            record.shown = True

    def result(self, viewer, response):
        if not isinstance(response, dict) or not native_ui_token(response.get('request_id')):
            return
        token = response['request_id']
        record = self.pending.get(token)
        if not record or record.viewer is not viewer:
            return
        if not record.current():
            self.finish(token, 'cancelled')
            return
        status = response.get('outcome')
        if status == 'accepted' and record.shown and record.request['kind'] == PRINT_KIND:
            if (response.get('prepare_id') == token and isinstance(response.get('settings'), dict)
                    and isinstance(response.get('page_setup'), dict)):
                self.finish(token, 'accepted', prepare_id=token, settings=response['settings'],
                            page_setup=response['page_setup'])
            else:
                self.finish(token, 'cancelled')
            return
        if status == 'accepted' and record.shown:
            try:
                valid = native_ui_values_valid(
                    record.request, response.get('action_id'), response.get('values'))
            except (TypeError, UnicodeError, ValueError):
                valid = False
            if valid:
                self.finish(token, 'accepted', action_id=response['action_id'], values=response['values'])
                return
        if status == 'unavailable' and not record.shown:
            self.finish(token, 'unavailable')
        else:
            self.finish(token, 'cancelled')

    def finish(self, token, outcome, **results):
        record = self.pending.pop(token, None)
        if record:
            record.callback(dict(request_id=token, outcome=outcome, **results))

    def cancel(self, token, owner):
        record = self.pending.get(token)
        if record and record.owner == owner:
            try:
                record.viewer.send('porthole-native-ui-cancel', token)
            except Exception:
                pass
            self.finish(token, 'cancelled')

    def owner_lost(self, owner):
        for token in tuple(self.pending):
            self.cancel(token, owner)

    def disconnected(self, peer):
        for token, record in tuple(self.pending.items()):
            if record.viewer is peer:
                self.finish(token, 'cancelled')


class PrintRouter:
    def __init__(self):
        self.prepared = {}
        self.pending = {}

    def record(self, peer, owner, token):
        now = time.monotonic()
        self.prepared = {key: value for key, value in self.prepared.items() if value[2] > now}
        if token in self.prepared or len(self.prepared) >= 16:
            return False
        self.prepared[token] = peer, owner, now + 300
        return True

    def submit(self, owner, request, pdf, reply, after):
        token, request_id = request.get('prepare_id'), request.get('request_id')
        record = self.prepared.get(token) if native_ui_token(token) else None
        if (not native_ui_token(request_id) or request_id in self.pending or not record or record[1] != owner):
            reply(dict(request_id=request_id, outcome='unavailable'))
            return
        del self.prepared[token]
        viewer, _, expires = record
        if expires <= time.monotonic() or not pdf.startswith(b'%PDF-') or len(pdf) > MAX_PDF_BYTES:
            reply(dict(request_id=request_id, outcome='cancelled'))
            return
        pending = (viewer, owner, reply)
        self.pending[request_id] = pending
        try:
            viewer.send('send-file', 'document.pdf', 'application/pdf', False, False, len(pdf), pdf,
                        {'porthole-print-token': token, 'porthole-print-request': request_id}, request_id)
        except Exception:
            self.finish(request_id, 'unknown', pending)
            return
        after(60, lambda: self.finish(request_id, 'unknown', pending))

    def result(self, viewer, request, outcome):
        record = self.pending.get(request)
        if record and record[0] is viewer:
            self.finish(request, 'accepted' if outcome == 'accepted' else 'unknown', record)

    def finish(self, request, outcome, record):
        if self.pending.get(request) is record:
            self.pending.pop(request)
            record[2](dict(request_id=request, outcome=outcome))
        return False

    def cancel(self, request, owner):
        record = self.pending.get(request)
        if record and record[1] == owner:
            self.finish(request, 'unknown', record)

    def remove(self, matches):
        for token, (peer, owner, _) in list(self.prepared.items()):
            if matches(peer, owner):
                del self.prepared[token]
        for request, record in list(self.pending.items()):
            if matches(record[0], record[1]):
                self.finish(request, 'unknown', record)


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
        self.porthole_native_ui = NativeUIRouter()
        self.porthole_print = PrintRouter()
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
        ss.porthole_native_ui = c.strtupleget(NATIVE_UI_CAPABILITY, ())
        return originals['parse_hello'](self, ss, c)

    def features(self, server_source=None):
        result = originals['get_server_features'](self, server_source)
        result[CAPABILITY] = self.porthole_chooser_service is not None
        if self.porthole_chooser_service is not None:
            result[NATIVE_UI_CAPABILITY] = NATIVE_UI_KINDS + ((PRINT_KIND,) if
                os.environ.get('PORTHOLE_NATIVE_UI_PRINT') == '1' else ())
        result[REVEAL_CAPABILITY] = bool(getattr(self.porthole_chooser_service, "file_manager", None))
        return result

    def handlers(self):
        originals['init_packet_handlers'](self)
        self.add_packets('porthole-file-dialog-result', 'porthole-native-ui-presented',
                         'porthole-native-ui-result', 'porthole-print-result', main_thread=True)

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

    def process_ui_presented(self, protocol, packet):
        source = self.get_server_source(protocol)
        if source is None or len(packet) != 2:
            return
        token = packet[1]
        if isinstance(token, bytes):
            token = token.decode('ascii', errors='ignore')
        if native_ui_token(token):
            self.porthole_native_ui.presented(source, token)

    def process_ui_result(self, protocol, packet):
        source = self.get_server_source(protocol)
        if source is None or len(packet) != 2:
            return
        raw = packet[1]
        if not isinstance(raw, (str, bytes)) or len(raw) > MAX_BYTES:
            return
        try:
            response = json.loads(raw)
        except (ValueError, UnicodeError):
            return
        self.porthole_native_ui.result(source, response)

    def process_print_result(self, protocol, packet):
        source = self.get_server_source(protocol)
        if source is None or len(packet) != 3:
            return
        token, outcome = packet[1:3]
        if isinstance(token, bytes):
            token = token.decode('ascii', errors='replace')
        if isinstance(outcome, bytes):
            outcome = outcome.decode('ascii', errors='replace')
        if native_ui_token(token):
            self.porthole_print.result(source, token, outcome)

    def cleanup_protocol(self, protocol):
        source = self.get_server_source(protocol)
        if source is not None:
            self.porthole_choosers.disconnected(source)
            self.porthole_native_ui.disconnected(source)
            self.porthole_print.remove(lambda peer, owner: peer is source)
        return originals['cleanup_protocol'](self, protocol)

    cls.__init__, cls.setup = init, setup
    cls.parse_hello, cls.get_server_features = parse_hello, features
    cls.init_packet_handlers, cls.cleanup_protocol = handlers, cleanup_protocol
    cls._process_porthole_file_dialog_result = process_result
    cls._process_porthole_native_ui_presented = process_ui_presented
    cls._process_porthole_native_ui_result = process_ui_result
    cls._process_porthole_print_result = process_print_result
    cls._porthole_file_dialogs_installed = True
    return True


def create_service(server):
    import dbus
    import dbus.service
    from dbus.mainloop.glib import DBusGMainLoop
    from gi.repository import GLib
    DBusGMainLoop(set_as_default=True)
    bus = dbus.SessionBus()
    name = dbus.service.BusName(BUS_NAME, bus=bus, do_not_queue=True)

    ui = getattr(server, 'porthole_native_ui', None)
    if ui is None:
        ui = server.porthole_native_ui = NativeUIRouter()

    printing = getattr(server, 'porthole_print', None)
    if printing is None:
        printing = server.porthole_print = PrintRouter()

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
                ui.owner_lost(str(owner))
                printing.remove(lambda peer, requester: requester == str(owner))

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

        @dbus.service.method(BUS_NAME, in_signature='s', out_signature='s',
                             sender_keyword='sender', async_callbacks=('reply', 'error'))
        def PresentUI(self, raw, sender, reply, error):
            self.present(raw, sender, reply, error, allow_print=False)

        @dbus.service.method(BUS_NAME, in_signature='s', out_signature='s',
                             sender_keyword='sender', async_callbacks=('reply', 'error'))
        def PreparePrint(self, raw, sender, reply, error):
            self.present(raw, sender, reply, error, allow_print=True)

        def present(self, raw, sender, reply, error, allow_print):
            try:
                if len(raw.encode('utf-8')) > MAX_BYTES:
                    raise ValueError('oversized native UI request')
                request = json.loads(str(raw))
                if not isinstance(request, dict) or not native_ui_token(request.get('request_id')):
                    raise ValueError('invalid native UI request')
                if allow_print:
                    if os.environ.get('PORTHOLE_NATIVE_UI_PRINT') != '1':
                        reply(json.dumps(dict(request_id=request['request_id'], outcome='unavailable')))
                        return
                    request['kind'] = PRINT_KIND
                elif request.get('kind') == PRINT_KIND:
                    raise ValueError('invalid native UI kind')
                windows = getattr(server, '_id_to_window', {})
                wid = parent_window_id(request.get('owner'), windows)
                window = windows.get(wid)
                kind = request.get('kind')
                candidates = [source for source in server._server_sources.values()
                              if kind in getattr(source, 'porthole_native_ui', ())]
                viewer = candidates[0] if len(candidates) == 1 else None
                if request.get('scope') == 'window' and not window:
                    viewer = None

                def current():
                    return not wid or getattr(server, '_id_to_window', {}).get(wid) is window

                def finished(result):
                    if (allow_print and result['outcome'] == 'accepted'
                            and not printing.record(viewer, str(sender), result['prepare_id'])):
                        result = dict(request_id=request['request_id'], outcome='cancelled')
                    reply(json.dumps(result, ensure_ascii=False))

                ui.request(viewer, str(sender), request, wid, current, finished)
            except (TypeError, ValueError, UnicodeError):
                error(dbus.exceptions.DBusException('Invalid native UI request'))

        @dbus.service.method(BUS_NAME, in_signature='sh', out_signature='s',
                             sender_keyword='sender', async_callbacks=('reply', 'error'))
        def PrintPDF(self, raw, descriptor, sender, reply, error):
            try:
                with os.fdopen(descriptor.take(), 'rb') as stream:
                    if os.environ.get('PORTHOLE_NATIVE_UI_PRINT') != '1' or len(raw.encode('utf-8')) > MAX_BYTES:
                        raise ValueError('print disabled or invalid request')
                    request = json.loads(str(raw))
                    file_stat = os.fstat(stream.fileno())
                    if (not isinstance(request, dict) or not stat.S_ISREG(file_stat.st_mode)
                            or not 0 < file_stat.st_size <= MAX_PDF_BYTES):
                        raise ValueError('invalid print data')
                    pdf = os.pread(stream.fileno(), file_stat.st_size, 0)
                    if len(pdf) != file_stat.st_size:
                        raise ValueError('incomplete PDF')
                printing.submit(str(sender), request, pdf, lambda result: reply(json.dumps(result)),
                                GLib.timeout_add_seconds)
            except (OSError, TypeError, ValueError, UnicodeError):
                error(dbus.exceptions.DBusException('Invalid PDF submission'))

        @dbus.service.method(BUS_NAME, in_signature='s', out_signature='', sender_keyword='sender')
        def Cancel(self, token, sender=None):
            server.porthole_choosers.cancel(str(token), str(sender))
            ui.cancel(str(token), str(sender))
            printing.cancel(str(token), str(sender))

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
