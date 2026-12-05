# platform: host-agnostic -- runs in the Linux guest or its build
import wx
from pathlib import Path
app=wx.App(False);frame=wx.Frame(None,title='Synthetic wx chooser');frame.Show()
chooser=wx.FileDialog(frame,'Synthetic wx Open',wildcard='Text files (*.txt)|*.txt|All files (*.*)|*.*',style=wx.FD_OPEN|wx.FD_FILE_MUST_EXIST)
assert chooser.ShowModal()==wx.ID_OK
filename=chooser.GetPath()
assert filename.startswith('/Mac/'),filename
assert Path(filename).read_bytes()==b'host fixture\n'
print('PASS wxGTK standard chooser and live file I/O',flush=True)
chooser.Destroy();frame.Destroy()
