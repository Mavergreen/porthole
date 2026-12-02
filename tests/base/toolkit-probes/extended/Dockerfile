ARG PORTHOLE_BASE
FROM ${PORTHOLE_BASE}
# Disposable conformance image; these SDKs/runtimes never enter the product.
RUN apt-get update && apt-get install -y --no-install-recommends gcc g++ pkg-config \
 libgtk2.0-dev libgtk-3-dev gir1.2-gtk-4.0 libfltk1.3-dev libopenjfx-java libopenjfx-jni libswt-gtk-4-java libswt-cairo-gtk-4-jni \
 openjdk-21-jdk libkf5kio-dev libkf6kio-dev kio kdialog zenity libjson-glib-dev libaudio2 \
 qtbase5-dev qt6-base-dev python3-pyqt5.qtquick python3-pyqt6.qtquick \
 qml6-module-qtquick-dialogs qml6-module-qtquick qml6-module-qtquick-window \
 qml6-module-qtqml-workerscript qml6-module-qtquick-templates qml6-module-qtquick-controls \
 qml-module-qtquick-dialogs qml-module-qtquick2 qml-module-qtquick-window2 \
 qml-module-qtquick-controls qml-module-qtquick-layouts \
 && rm -rf /var/lib/apt/lists/*
COPY base/file-dialog-connectors/qt4-sdk.sh base/file-dialog-connectors/qt4-packages.tsv /tmp/qt4-sdk/
RUN sh /tmp/qt4-sdk/qt4-sdk.sh /opt/porthole-qt4 && rm -rf /tmp/qt4-sdk
