# platform: host-agnostic -- runs in the Linux guest or its build
"""Exercise distinct public return contracts, using synthetic mapped files only."""
import os,sys
from pathlib import Path
family=sys.argv[1]
if family.startswith('qt'):
    if family=='qt5':from PyQt5.QtWidgets import QApplication,QWidget,QFileDialog
    else:from PyQt6.QtWidgets import QApplication,QWidget,QFileDialog
    app=QApplication([]);parent=QWidget();parent.show()
elif family=='gtk3':
    import gi
    gi.require_version('Gtk','3.0')
    from gi.repository import Gtk
    parent=Gtk.Window();parent.show_all()
else:
    import tkinter as tk
    from tkinter import filedialog
    parent=tk.Tk();parent.update()
for mode in ('save','multiple','directory','cancel'):
    title='Porthole probe: '+mode
    print('Begin '+family+' '+mode,flush=True)
    if family.startswith('qt'):
        chooser=QFileDialog(parent,title);chooser.setOption(QFileDialog.Option.DontUseNativeDialog,True)
        chooser.accepted.connect(lambda:print("Qt accepted signal",flush=True))
        chooser.rejected.connect(lambda:print("Qt rejected signal",flush=True))
        chooser.setAcceptMode(QFileDialog.AcceptMode.AcceptSave if mode=='save' else QFileDialog.AcceptMode.AcceptOpen)
        chooser.setFileMode(QFileDialog.FileMode.Directory if mode=='directory' else QFileDialog.FileMode.ExistingFiles if mode=='multiple' else QFileDialog.FileMode.AnyFile if mode=='save' else QFileDialog.FileMode.ExistingFile)
        code=chooser.exec();files=chooser.selectedFiles() if code else []
    elif family=='gtk3':
        chooser=Gtk.FileChooserDialog(title=title,transient_for=parent,action=Gtk.FileChooserAction.SAVE if mode=='save' else Gtk.FileChooserAction.SELECT_FOLDER if mode=='directory' else Gtk.FileChooserAction.OPEN)
        chooser.add_buttons('Cancel',Gtk.ResponseType.CANCEL,'Choose',Gtk.ResponseType.ACCEPT)
        chooser.set_select_multiple(mode=='multiple')
        code=chooser.run();files=chooser.get_filenames() if code==Gtk.ResponseType.ACCEPT else [];chooser.destroy()
    else:
        if mode=='save':value=filedialog.asksaveasfilename(parent=parent,title=title,defaultextension='.txt')
        elif mode=='directory':value=filedialog.askdirectory(parent=parent,title=title)
        elif mode=='multiple':value=filedialog.askopenfilenames(parent=parent,title=title)
        else:value=filedialog.askopenfilename(parent=parent,title=title)
        files=list(value) if isinstance(value,(tuple,list)) else [value] if value else []
    print('Returned '+family+' '+mode+' '+repr(files),flush=True)
    if mode=='cancel':assert not files,files
    else:
        assert len(files)==(2 if mode=='multiple' else 1),files
        assert all(file.startswith('/Mac/') for file in files),files
        if mode=='directory':assert Path(files[0]).is_dir()
        elif mode=='save':Path(files[0]).write_bytes(b'synthetic modes save\n')
        else:assert all(Path(file).read_bytes()==b'host fixture\n' for file in files)
print('PASS '+family+' Save/multiple/directory/cancel contracts',flush=True)
parent.destroy() if family in ('gtk3','tk') else parent.close()
