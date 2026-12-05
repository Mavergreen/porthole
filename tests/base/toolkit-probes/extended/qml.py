# platform: host-agnostic -- runs in the Linux guest or its build
import sys
from pathlib import Path
major=sys.argv[1]
if major=='5':
    from PyQt5.QtCore import QObject,QEventLoop,QUrl,QTimer,pyqtSlot
    from PyQt5.QtGui import QGuiApplication
    from PyQt5.QtQml import QQmlApplicationEngine
else:
    from PyQt6.QtCore import QObject,QEventLoop,QUrl,QTimer,pyqtSlot
    from PyQt6.QtGui import QGuiApplication
    from PyQt6.QtQml import QQmlApplicationEngine
app=QGuiApplication([]);app.setQuitOnLastWindowClosed(False)
class Handler(QObject):
    def __init__(self):super().__init__();self.files=[];self.loop=QEventLoop()
    @pyqtSlot('QVariantList')
    def accepted(self,files):self.files=[QUrl(file).toLocalFile() for file in files];self.loop.quit()
    @pyqtSlot()
    def canceled(self):self.files=[];self.loop.quit()
engine=QQmlApplicationEngine()
queued=[];QTimer.singleShot(0,lambda:queued.append(True))
engine.loadData(b'import QtQml 2.15; QtObject {}')
assert not queued,'ordinary QML load dispatched application callbacks'
app.processEvents()
for mode in ('save','multiple','directory','cancel'):
    handler=Handler();engine.rootContext().setContextProperty('handler',handler)
    if major=='5':
        props='selectExisting: false' if mode=='save' else 'selectMultiple: true' if mode=='multiple' else 'selectFolder: true' if mode=='directory' else ''
        if props:props+=';'
        qml='import QtQuick 2.15\nimport QtQuick.Window 2.15\nimport QtQuick.Dialogs 1.3\nWindow { visible: true; FileDialog { id: chooser; title: "Porthole probe: '+mode+'"; '+props+' onAccepted: handler.accepted('+('Array.prototype.slice.call(fileUrls)' if mode=='multiple' else '[fileUrl]')+'); onRejected: handler.canceled() } Component.onCompleted: chooser.open() }'
    else:
        kind='FolderDialog' if mode=='directory' else 'FileDialog'
        prop='' if mode=='directory' else 'fileMode: FileDialog.'+('SaveFile' if mode=='save' else 'OpenFiles' if mode=='multiple' else 'OpenFile')+';'
        result='[selectedFolder]' if mode=='directory' else 'selectedFiles'
        qml='import QtQuick\nimport QtQuick.Window\nimport QtQuick.Dialogs\nWindow { visible: true; '+kind+' { id: chooser; title: "Porthole probe: '+mode+'"; '+prop+' onAccepted: handler.accepted('+result+'); onRejected: handler.canceled() } Component.onCompleted: chooser.open() }'
    engine.loadData(qml.encode());assert engine.rootObjects(),'QML fixture failed to load'
    handler.loop.exec();files=handler.files
    print('QML result',mode,repr(files),flush=True)
    assert len(files)==(0 if mode=='cancel' else 2 if mode=='multiple' else 1),files
    if files:
        assert all(file.startswith('/Mac/') for file in files),files
        if mode=='save':Path(files[0]).write_bytes(b'synthetic QML save\n')
        elif mode=='directory':assert Path(files[0]).is_dir()
    for window in engine.rootObjects():
        if hasattr(window,"close"):window.close()
    app.processEvents()
print('PASS Qt'+major+' QML Save/multiple/directory/cancel contracts',flush=True)
