# platform: host-agnostic -- runs in the Linux guest or its build
# Sourced by the synthetic Xpra matrix in a Qt 6 developer image.
set -eu
probe=/tmp/native-ui-fixture/tests/base/toolkit-probes/native-ui/qt-color-probe.cpp
g++ -std=c++17 -fPIC -Wall -Wextra -Werror $(pkg-config --cflags Qt6Widgets) "$probe" \
    $(pkg-config --libs Qt6Widgets) -o /tmp/native-ui-fixture/qt-color-probe
export PORTHOLE_NATIVE_UI_PROBE_FIRST_VALUES='{"color":[4660,17767,35243,52719]}'
PORTHOLE_NATIVE_UI_PROBE_COMMAND='["env","PORTHOLE_NATIVE_UI_COLOR=1","LD_PRELOAD=/usr/local/lib/porthole-qt-color.so:/usr/local/lib/porthole-file-dialogs.so","/tmp/native-ui-fixture/qt-color-probe","rgba"]'
