# platform: host-agnostic -- runs in the Linux guest or its build
import gi
gi.require_version('Gtk','4.0')
from gi.repository import Gtk,GLib
from pathlib import Path
window=Gtk.Window();window.set_title('Synthetic GTK4 direct');window.present()
loop=GLib.MainLoop()
chooser=Gtk.FileChooserDialog(title='Synthetic GTK4 Open',transient_for=window,action=Gtk.FileChooserAction.OPEN)
chooser.add_buttons('Cancel',Gtk.ResponseType.CANCEL,'Open',Gtk.ResponseType.ACCEPT)
def done(dialog,response):
    assert response==Gtk.ResponseType.ACCEPT,response
    filename=dialog.get_file().get_path()
    assert filename.startswith('/Mac/'),filename
    assert Path(filename).read_bytes()==b'host fixture\n'
    print('PASS GTK4 direct FileChooserDialog and live file I/O',flush=True)
    dialog.destroy();loop.quit()
chooser.connect('response',done);chooser.present();loop.run()
