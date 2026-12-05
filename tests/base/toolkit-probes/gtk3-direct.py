# platform: host-agnostic -- runs in the Linux guest or its build
import gi
gi.require_version('Gtk','3.0')
from gi.repository import Gtk
from pathlib import Path
window=Gtk.Window();window.set_title('Synthetic GTK direct');window.show_all()
chooser=Gtk.FileChooserDialog(title='Synthetic direct GTK Open',transient_for=window,action=Gtk.FileChooserAction.OPEN)
chooser.add_buttons('Cancel',Gtk.ResponseType.CANCEL,'Open',Gtk.ResponseType.ACCEPT)
chooser.add_choice('synthetic-flag','Synthetic option',None,None)
chooser.set_choice('synthetic-flag','false')
response=chooser.run()
assert response==Gtk.ResponseType.ACCEPT,response
assert chooser.get_choice('synthetic-flag')=='true'
filename=chooser.get_filename()
assert filename.startswith('/Mac/'),filename
assert Path(filename).read_bytes()==b'host fixture\n'
print('PASS GTK3 direct FileChooserDialog and live file I/O',flush=True)
chooser.destroy()
