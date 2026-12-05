# platform: host-agnostic -- runs in the Linux guest or its build
"""Run a real Linux client against a synthetic native peer in an isolated Xpra session."""
import json
import os
import re
import socket
import struct
import subprocess
import sys
import time

from gi.repository import GLib
from xpra.net.rencodeplus.rencodeplus import dumps, loads


def as_text(value):
    return value.decode('utf-8') if isinstance(value, bytes) else value


class Session:
    def __init__(self, command=None):
        self.buffer = bytearray()
        self.requests = 0
        self.child = None
        self.print_packets = 0
        self.print_token = None
        self.font_test = os.environ.get('PORTHOLE_NATIVE_UI_PROBE_FONT') == '1'
        self.print_test = os.environ.get('PORTHOLE_NATIVE_UI_PROBE_PRINT') == '1'
        self.print_page_count = int(os.environ.get('PORTHOLE_NATIVE_UI_PROBE_PDF_PAGES', '2'))
        self.errors = []
        self.command = command
        self.pending_termination = None
        self.owner_cancelled = False
        self.electron_windows = []
        self.loop = GLib.MainLoop()
        self.peer = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        deadline = time.monotonic() + 10
        while True:
            try:
                self.peer.connect('/tmp/native-ui-xpra')
                break
            except (FileNotFoundError, ConnectionRefusedError):
                if time.monotonic() >= deadline:
                    raise
                time.sleep(0.05)
        self.peer.setblocking(False)

    def send(self, *packet):
        body = dumps(packet)
        self.peer.sendall(struct.pack('!BBBBL', ord('P'), 16, 0, 0, len(body)) + body)

    def fail(self, detail):
        self.errors.append(str(detail))
        self.loop.quit()
        return False

    def read(self, fd, condition):
        try:
            chunk = self.peer.recv(262144)
            if not chunk:
                return self.fail('Xpra peer disconnected')
            self.buffer.extend(chunk)
            while len(self.buffer) >= 8:
                marker, flags, compression, index, size = struct.unpack('!BBBBL', self.buffer[:8])
                if marker != ord('P') or compression or index or size > 1048576:
                    return self.fail('invalid probe packet')
                if len(self.buffer) < 8 + size:
                    break
                packet = loads(bytes(self.buffer[8:8 + size]))
                del self.buffer[:8 + size]
                self.receive(packet)
        except Exception as error:
            return self.fail(error)
        return True

    def receive(self, packet):
        name = as_text(packet[0])
        if name == 'hello':
            caps = packet[1].get('porthole.native-ui.v1', packet[1].get(b'porthole.native-ui.v1', []))
            if 'form' not in map(as_text, caps):
                raise AssertionError('native UI did not negotiate')
            self.launch()
        elif name == 'porthole-native-ui-request':
            envelope = json.loads(packet[1])
            request = envelope['request']
            token = request['request_id']
            self.requests += 1
            if os.environ.get('PORTHOLE_NATIVE_UI_PROBE_ELECTRON'):
                self.check_electron_request(request, envelope['wid'])
            print(f"PROBE native {request['kind']} #{self.requests}", flush=True)
            phase = os.environ.get('PORTHOLE_NATIVE_UI_PROBE_OUTCOME', 'accepted')
            if not self.command:
                phase = ('accepted', 'cancelled', 'unavailable', 'owner_loss')[self.requests - 1]
                if envelope['wid'] != 0 or request['scope'] != 'application':
                    raise AssertionError('application scope changed')
            if phase == 'owner_loss':
                self.pending_termination = token
                self.child.terminate()
                return
            if phase != 'unavailable':
                self.send('porthole-native-ui-presented', token)
            result = dict(request_id=token, outcome=phase)
            if phase == 'accepted' and request['kind'] == 'print':
                self.print_token = token
                result.update(prepare_id=token, settings={'print-pages': 'ranges', 'page-ranges': '1',
                                                        'n-copies': '1', 'collate': 'false'},
                              page_setup={'Name': 'na_letter', 'Width': 215.9, 'Height': 279.4})
            elif phase == 'accepted':
                actions = [action['id'] for action in request['actions']
                           if action.get('enabled', True) and not action.get('cancel')]
                result['action_id'] = actions[-1] if os.environ.get('PORTHOLE_NATIVE_UI_PROBE_ACTION') == 'last' else actions[0]
                result['values'] = {field['id']: field['initial'] for field in request['fields']
                                    if field['type'] != 'label'}
                if not self.command:
                    result['values'] = {'format': 'plain', 'includeMetadata': False}
                elif self.requests == 1 and 'PORTHOLE_NATIVE_UI_PROBE_FIRST_VALUES' in os.environ:
                    result['values'].update(json.loads(os.environ['PORTHOLE_NATIVE_UI_PROBE_FIRST_VALUES']))
                elif 'PORTHOLE_NATIVE_UI_PROBE_VALUES' in os.environ:
                    result['values'].update(json.loads(os.environ['PORTHOLE_NATIVE_UI_PROBE_VALUES']))
                if self.font_test:
                    face = next(id for id, name in request['postscript_names'].items()
                                if name == 'NimbusSans-BoldItalic')
                    result['values'].update(face=face, size=14848)
            self.send('porthole-native-ui-result', json.dumps(result))
        elif name == 'send-file' and self.print_test:
            _, _, mime, printing, opening, size, data, options, _ = packet
            if as_text(mime) != 'application/pdf' or printing or opening:
                raise AssertionError('invalid private PDF route')
            if size != len(data) or not data.startswith(b'%PDF-'):
                raise AssertionError(f'prepared PDF length mismatch: expected {size}, got {len(data)}')
            if options['porthole-print-token'] != self.print_token:
                raise AssertionError('prepared token was not preserved')
            info = subprocess.run(['pdfinfo', '-'], input=data, capture_output=True,
                                  check=True, timeout=5, env={**os.environ, 'LC_ALL': 'C'}).stdout
            pages = re.search(rb'^Pages:[ \t]+([0-9]+)$', info, re.MULTILINE)
            if not pages or int(pages[1]) != self.print_page_count:
                raise AssertionError('unexpected number of pages in synthetic PDF')
            self.print_packets += 1
            self.send('porthole-print-result', options['porthole-print-request'], 'accepted')
        elif name == 'porthole-native-ui-cancel':
            if as_text(packet[1]) != self.pending_termination:
                raise AssertionError('unexpected request cancellation')
            self.owner_cancelled = True
            self.loop.quit()
        elif name == 'disconnect':
            raise RuntimeError('Xpra rejected synthetic peer')

    def check_electron_request(self, request, wid):
        kind = ('form', 'alert', 'popup')[self.requests - 1]
        if request['kind'] != kind or request['scope'] != 'window' or not wid:
            raise AssertionError('Electron operation or scope changed')
        self.electron_windows.append(wid)
        if self.requests == 2 and self.electron_windows[0] == wid:
            raise AssertionError('Electron requests resolved to the same window')
        if self.requests == 3 and (wid != self.electron_windows[0] or request.get('anchor') != {'x': 35, 'y': 48}):
            raise AssertionError('Electron popup owner or anchor changed')

    def launch(self):
        if self.command:
            self.child = subprocess.Popen(self.command)
        else:
            request = {'kind': 'form', 'scope': 'application', 'title': 'Export fixture',
                       'fields': [
                           {'id': 'format', 'label': 'Format', 'type': 'choice', 'initial': 'pdf',
                            'options': [{'id': 'pdf', 'label': 'PDF'}, {'id': 'plain', 'label': 'Plain text'}]},
                           {'id': 'includeMetadata', 'label': 'Include metadata', 'type': 'bool', 'initial': True},
                       ],
                       'actions': [{'id': 'export', 'label': 'Export'}, {'id': 'cancel', 'label': 'Cancel', 'cancel': True}]}
            self.child = subprocess.Popen(['/usr/local/bin/porthole-file-dialog', '--native-ui'],
                                          stdin=subprocess.PIPE, stdout=subprocess.PIPE)
            self.child.stdin.write(json.dumps(request).encode('utf-8'))
            self.child.stdin.close()
        GLib.timeout_add(50, self.poll)

    def poll(self):
        if self.child.poll() is None:
            return True
        if self.command:
            expected = int(os.environ.get('PORTHOLE_NATIVE_UI_PROBE_REQUESTS', '1'))
            if self.child.returncode or self.requests != expected:
                return self.fail(f'probe exit {self.child.returncode}; requests {self.requests}, expected {expected}')
            if self.print_test and self.print_packets != 1:
                return self.fail('the prepared print job was not transferred exactly once')
            self.loop.quit()
            return False
        if self.pending_termination:
            return False
        try:
            result = json.load(self.child.stdout)
            expected = ('accepted', 'cancelled', 'unavailable')[self.requests - 1]
            if result['outcome'] != expected:
                raise AssertionError('unexpected native UI outcome')
            if expected == 'accepted' and result['values'] != {'format': 'plain', 'includeMetadata': False}:
                raise AssertionError('native values were lost')
        except (IndexError, ValueError, KeyError, AssertionError) as error:
            return self.fail(error)
        self.launch()
        return False

    def run(self):
        GLib.io_add_watch(self.peer, GLib.IO_IN | GLib.IO_HUP, self.read)
        GLib.timeout_add_seconds(25, self.fail, 'native UI probe timed out')
        self.send('hello', {'version': '6.5.6', 'client_type': 'PortholeTest',
                            'username': 'fixture', 'uuid': 'native-ui-test', 'rencodeplus': True,
                            'compressors': [], 'encodings': ['rgb'], 'windows': False,
                            'keyboard': False, 'clipboard': False, 'notifications': False,
                            'porthole.native-ui.v1': ['form', 'alert', 'popup', 'color', 'font'] +
                            (['print'] if self.print_test else [])})
        try:
            self.loop.run()
            if self.errors:
                raise SystemExit(f'FAIL: {self.errors}')
            if not self.command and not self.owner_cancelled:
                raise SystemExit('FAIL: missing owner cancellation')
        finally:
            self.peer.close()
            if self.child and self.child.poll() is None:
                self.child.terminate()


Session(json.loads(sys.argv[1]) if len(sys.argv) > 1 else None).run()
print('PASS native UI synthetic Xpra peer and Linux result', flush=True)
