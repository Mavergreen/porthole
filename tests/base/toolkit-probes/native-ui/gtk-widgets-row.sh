# platform: host-agnostic -- runs in the Linux guest or its build
# Sourced by the native UI matrix with the selected GTK fixture family.
set -eu
dir=/tmp/native-ui-fixture
case "$family" in
    gtk2-alert) major=2; library=libgtk-x11-2.0.so.0; mode=accept; count=2 ;;
    gtk4-alert) major=4; library=libgtk-4.so.1; mode=accept; count=1 ;;
    gtk4-menu) major=4; library=libgtk-4.so.1; mode=menu; count=2; export PORTHOLE_NATIVE_UI_PROBE_ACTION=last ;;
esac
gcc -Wall -Wextra -Werror -DGTK_UI_PROBE_MAJOR="$major" \
    "$dir/tests/base/toolkit-probes/native-ui/gtk-ui-probe.c" \
    $(pkg-config --cflags --libs gio-2.0) "-l:$library" -o "$dir/gtk-ui-probe"
export PORTHOLE_NATIVE_UI_PROBE_REQUESTS="$count"
PORTHOLE_NATIVE_UI_PROBE_COMMAND="[\"env\", \"LD_PRELOAD=/usr/local/lib/porthole-gtk-ui.so:/usr/local/lib/porthole-file-dialogs.so\", \"$dir/gtk-ui-probe\", \"$mode\"]"
