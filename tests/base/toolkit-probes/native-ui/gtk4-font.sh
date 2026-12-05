# platform: host-agnostic -- runs in the Linux guest or its build
dir=/tmp/native-ui-fixture
gcc -Wall -Wextra -Werror "$dir/tests/base/toolkit-probes/native-ui/gtk-font-probe.c" \
    $(pkg-config --cflags --libs gio-2.0 pangocairo) -l:libgtk-4.so.1 -o "$dir/gtk-font-probe"
export PORTHOLE_NATIVE_UI_FONT=1
export PORTHOLE_NATIVE_UI_PROBE_FONT=1
PORTHOLE_NATIVE_UI_PROBE_COMMAND='["env","LD_PRELOAD=/usr/local/lib/porthole-gtk-ui.so:/usr/local/lib/porthole-file-dialogs.so","/tmp/native-ui-fixture/gtk-font-probe","accept"]'
