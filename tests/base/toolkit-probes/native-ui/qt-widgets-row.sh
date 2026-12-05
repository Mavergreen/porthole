# platform: host-agnostic -- runs in the Linux guest or its build
# Sourced by a native_ui_matrix row in an image with the selected Qt SDK.
set -eu
probe=/tmp/native-ui-fixture/tests/base/toolkit-probes/native-ui/qt-ui-probe.cpp
bin=/tmp/native-ui-fixture/qt-ui-probe
if [ "$major" = 4 ]; then
    sdk=${PORTHOLE_QT4_SDK:-/opt/porthole-qt4}
    cflags=$(PKG_CONFIG_LIBDIR="$sdk/usr/lib/x86_64-linux-gnu/pkgconfig" PKG_CONFIG_SYSROOT_DIR="$sdk" \
        pkg-config --cflags QtGui QtCore | sed 's/-I/-isystem /g')
    libs=$(PKG_CONFIG_LIBDIR="$sdk/usr/lib/x86_64-linux-gnu/pkgconfig" PKG_CONFIG_SYSROOT_DIR="$sdk" \
        pkg-config --libs QtGui QtCore)
    export LD_LIBRARY_PATH="$sdk/usr/lib/x86_64-linux-gnu${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
else
    cflags=$(pkg-config --cflags "Qt${major}Widgets")
    libs=$(pkg-config --libs "Qt${major}Widgets")
fi
g++ -std=c++17 -fPIC -Wall -Wextra -Werror $cflags "$probe" $libs -o "$bin"
export PORTHOLE_NATIVE_UI_PROBE_FIRST_VALUES='{"value":"1"}'
export PORTHOLE_NATIVE_UI_PROBE_REQUESTS=2
PORTHOLE_NATIVE_UI_PROBE_COMMAND='["sh","-ec","export LD_PRELOAD=/usr/local/lib/porthole-file-dialogs.so; /tmp/native-ui-fixture/qt-ui-probe static-choice; /tmp/native-ui-fixture/qt-ui-probe static-alert"]'
