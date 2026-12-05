# platform: host-agnostic -- runs in the Linux guest or its build
"""A GTK client for a form unrelated to a Signal timer."""
import json
import os
import subprocess

import gi

gi.require_version('Gtk', '3.0')
gi.require_version('GdkX11', '3.0')
from gi.repository import GLib, Gtk

window = Gtk.Window(title='Export fixture')
window.set_default_size(260, 120)
window.show_all()
errors = []


def export():
    try:
        xid = window.get_window().get_xid()
        request = {
            'kind': 'form', 'scope': 'window', 'owner': f'x11:{xid:x}', 'title': 'Export',
            'fields': [
                {'id': 'format', 'label': 'Format', 'type': 'choice', 'initial': 'pdf',
                 'options': [{'id': 'pdf', 'label': 'PDF'}, {'id': 'plain', 'label': 'Plain text'}]},
                {'id': 'includeMetadata', 'label': 'Include metadata', 'type': 'bool', 'initial': True},
            ],
            'actions': [{'id': 'export', 'label': 'Export', 'default': True},
                        {'id': 'cancel', 'label': 'Cancel', 'cancel': True}],
        }
        result = subprocess.check_output(['/usr/local/bin/porthole-file-dialog', '--native-ui'],
                                         input=json.dumps(request), text=True, timeout=8)
        outcome = os.environ.get('PORTHOLE_EXPORT_OUTCOME', 'accepted')
        result = json.loads(result)
        assert result['outcome'] == outcome
        if outcome == 'accepted':
            assert result['action_id'] == 'export'
            assert result['values'] == {'format': 'plain', 'includeMetadata': False}
        else:
            assert 'values' not in result
        print(f'PASS GTK export fixture {outcome}', flush=True)
    except Exception as error:
        errors.append(error)
    finally:
        window.destroy()
        Gtk.main_quit()
    return False


GLib.timeout_add(150, export)
Gtk.main()
if errors:
    raise SystemExit(errors[0])
