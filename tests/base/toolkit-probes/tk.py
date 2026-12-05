# platform: host-agnostic -- runs in the Linux guest or its build
import tkinter as tk
from tkinter import filedialog
from pathlib import Path
root=tk.Tk();root.title('Synthetic Tk chooser');root.update()
filename=filedialog.askopenfilename(parent=root,title='Synthetic Tk Open',filetypes=[('Text',['*.txt']),('All','*')])
assert filename.startswith('/Mac/'),filename
assert Path(filename).read_bytes()==b'host fixture\n'
print('PASS Tk standard chooser and live file I/O',flush=True)
root.destroy()
