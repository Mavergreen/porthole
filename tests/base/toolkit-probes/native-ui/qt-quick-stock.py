#!/usr/bin/python3
# platform: host-agnostic -- runs in the Linux guest or its build
"""Exercise Qt Quick MessageDialog and a custom dialog on their installed backend."""

import os
import sys
from pathlib import Path

major, mode = sys.argv[1:]
if major == "5":
    from PyQt5.QtCore import QObject, QTimer, pyqtSlot
    from PyQt5.QtQml import QQmlApplicationEngine
    from PyQt5.QtWidgets import QApplication
else:
    from PyQt6.QtCore import QObject, QTimer, pyqtSlot
    from PyQt6.QtQml import QQmlApplicationEngine
    from PyQt6.QtWidgets import QApplication

app = QApplication([])
app.setQuitOnLastWindowClosed(False)


class Result(QObject):
    @pyqtSlot(bool)
    def done(self, displayed):
        app.exit(0 if displayed else 3)


result = Result()
engine = QQmlApplicationEngine()
engine.rootContext().setContextProperty("probe", result)
if major == "5":
    imports = "import QtQuick 2.15\nimport QtQuick.Window 2.15\nimport QtQuick.Dialogs 1.3 as Dialogs"
    standard = 'Dialogs.MessageDialog { id: alert; title: "Native UI probe"; text: "Stock message" }'
    custom = 'Dialogs.Dialog { id: alert; title: "Native UI probe"; contentItem: Rectangle { width: 200; height: 100 } }'
else:
    imports = "import QtQuick\nimport QtQuick.Dialogs as Dialogs\nimport QtQuick.Controls as Controls"
    standard = 'Dialogs.MessageDialog { id: alert; title: "Native UI probe"; text: "Stock message" }'
    custom = 'Controls.Dialog { id: alert; title: "Native UI probe"; contentItem: Rectangle { width: 200; height: 100 } }'

body = """
Window {
    width: 320
    height: 240
    visible: true
    DIALOG
    Timer {
        interval: 500
        running: true
        onTriggered: {
            var displayed = alert.visible
            alert.close()
            probe.done(displayed)
        }
    }
    Component.onCompleted: alert.open()
}
"""
engine.loadData((imports + "\n" + body.replace("DIALOG", standard if mode == "message" else custom)).encode())
assert engine.rootObjects(), "QML fixture failed to load"
QTimer.singleShot(3500, lambda: app.exit(4))
status = app.exec()
record = Path(os.environ["PORTHOLE_QT_UI_RECORD"])
assert not record.exists() or not record.stat().st_size, "expected stock Qt Quick rendering"
sys.exit(status)
