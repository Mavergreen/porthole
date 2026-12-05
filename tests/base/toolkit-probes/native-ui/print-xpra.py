# platform: host-agnostic -- runs in the Linux guest or its build
"""Exercise the private print service against the isolated Xpra peer."""
import json
import secrets
import tempfile

import dbus
from dbus.types import UnixFd

from test_print_portal import two_page_pdf

bus = dbus.SessionBus()
service = 'dev.mavergreen.Porthole.FileDialogs'
transport = dbus.Interface(bus.get_object(service, '/dev/mavergreen/Porthole/FileDialogs'), service)
request_id = secrets.token_hex(16)
request = {'request_id': request_id, 'title': 'Synthetic two-page PDF',
           'scope': 'application', 'settings': {}, 'page_setup': {}}
prepared = json.loads(transport.PreparePrint(json.dumps(request)))
assert prepared['outcome'] == 'accepted'
assert prepared['settings']['page-ranges'] == '1'
assert prepared['page_setup']['Width'] == 215.9
with tempfile.TemporaryFile() as file:
    file.write(two_page_pdf())
    file.flush()
    file.seek(19)
    request = {'request_id': secrets.token_hex(16), 'prepare_id': prepared['prepare_id']}
    reply = json.loads(transport.PrintPDF(json.dumps(request), UnixFd(file.fileno())))
    assert reply['outcome'] == 'accepted'
    assert file.tell() == 19
    request['request_id'] = secrets.token_hex(16)
    replay = json.loads(transport.PrintPDF(json.dumps(request), UnixFd(file.fileno())))
    assert replay['outcome'] == 'unavailable'
print('PASS prepared PDF round-tripped through D-Bus and Xpra once', flush=True)
