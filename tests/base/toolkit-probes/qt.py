# platform: host-agnostic -- runs in the Linux guest or its build
import sys
from pathlib import Path
if sys.argv[1]=='5':
    from PyQt5.QtWidgets import QApplication,QWidget,QFileDialog
else:
    from PyQt6.QtWidgets import QApplication,QWidget,QFileDialog
app=QApplication([]);window=QWidget();window.setWindowTitle('Synthetic Qt chooser');window.show()
if sys.argv[2]=='direct':
    chooser=QFileDialog(window,'Synthetic Qt direct Open')
    chooser.setOption(QFileDialog.Option.DontUseNativeDialog,True)
    chooser.setFileMode(QFileDialog.FileMode.ExistingFile)
    assert chooser.exec()==1
    filename=chooser.selectedFiles()[0]
else:
    filename,selected=QFileDialog.getOpenFileName(window,'Synthetic Qt Open','','Text files (*.txt)')
assert filename.startswith('/Mac/'),filename
assert Path(filename).read_bytes()==b'host fixture\n'
print('PASS Qt'+sys.argv[1]+' '+sys.argv[2]+' chooser and live file I/O',flush=True)
