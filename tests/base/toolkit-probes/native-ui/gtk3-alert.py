# platform: host-agnostic -- runs in the Linux guest or its build
"""A stock GTK3 alert through the deployed semantic interposer."""
import os

import gi

gi.require_version('Gtk', '3.0')
from gi.repository import GLib, Gtk

window = Gtk.Window(title='GTK alert fixture')
window.set_default_size(260, 120)
window.show_all()
expected = Gtk.ResponseType.CANCEL if os.environ.get('PORTHOLE_GTK_ALERT_CANCEL') else Gtk.ResponseType.OK
result = None


def confirm():
    global result
    dialog = Gtk.MessageDialog(transient_for=window, modal=True, buttons=Gtk.ButtonsType.OK_CANCEL,
                               message_type=Gtk.MessageType.OTHER, text='Continue?')
    dialog.set_default_response(Gtk.ResponseType.OK)
    result = dialog.run()
    dialog.destroy()
    window.destroy()
    Gtk.main_quit()
    return False


GLib.timeout_add(200, confirm)
Gtk.main()
assert result == expected
print('PASS GTK3 GtkMessageDialog reached the shared presenter', flush=True)
