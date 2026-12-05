# platform: host-agnostic -- runs in the Linux guest or its build
import gi
gi.require_version('Gtk','4.0')
from gi.repository import Gtk,GLib
from pathlib import Path
window=Gtk.Window();window.set_title('Synthetic GTK4 FileDialog');window.present()
loop=GLib.MainLoop();chooser=Gtk.FileDialog(title='Synthetic GTK4 Native Open')
def done(dialog,result):
    file=dialog.open_finish(result)
    assert file.get_path().startswith('/Mac/'),file.get_path()
    assert Path(file.get_path()).read_bytes()==b'host fixture\n'
    print('PASS GTK4 FileDialog and live file I/O',flush=True);loop.quit()
chooser.open(window,None,done);loop.run()
