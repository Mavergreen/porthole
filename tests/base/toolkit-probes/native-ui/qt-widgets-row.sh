# Sourced by a native_ui_matrix row in an image with the selected Qt SDK.
set -eu
probe=/tmp/native-ui-fixture/tests/base/toolkit-probes/native-ui/qt-ui-probe.cpp
bin=/tmp/native-ui-fixture/qt-ui-probe
if [ "$major" = 4 ]; then
    cflags=$(pkg-config --cflags QtGui QtCore | sed 's/-I/-isystem /g')
    libs=$(pkg-config --libs QtGui QtCore)
else
    cflags=$(pkg-config --cflags "Qt${major}Widgets")
    libs=$(pkg-config --libs "Qt${major}Widgets")
fi
g++ -std=c++17 -fPIC -Wall -Wextra -Werror $cflags "$probe" $libs -o "$bin"
export PORTHOLE_NATIVE_UI_PROBE_FIRST_VALUES='{"value":"1"}'
export PORTHOLE_NATIVE_UI_PROBE_REQUESTS=2
PORTHOLE_NATIVE_UI_PROBE_COMMAND='["sh","-ec","export LD_PRELOAD=/usr/local/lib/porthole-file-dialogs.so; /tmp/native-ui-fixture/qt-ui-probe static-choice; /tmp/native-ui-fixture/qt-ui-probe static-alert"]'
