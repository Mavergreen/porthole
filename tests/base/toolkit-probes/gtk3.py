# platform: host-agnostic -- runs in the Linux guest or its build
import gi
gi.require_version('Gtk','3.0')
from gi.repository import Gtk,GLib
from pathlib import Path
window=Gtk.Window(); window.set_title('Synthetic GTK'); window.show_all()
chooser=Gtk.FileChooserNative.new('Synthetic GTK Open',window,Gtk.FileChooserAction.OPEN,'Open','Cancel')
def done(dialog,response):
    assert response==Gtk.ResponseType.ACCEPT,response
    filename=dialog.get_filename()
    assert filename.startswith('/Mac/'),filename
    assert Path(filename).read_bytes()==b'host fixture\n'
    print('PASS GTK3 FileChooserNative and live file I/O',flush=True)
    Gtk.main_quit()
chooser.connect('response',done); chooser.show(); Gtk.main()
