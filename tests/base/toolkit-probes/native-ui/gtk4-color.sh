# platform: host-agnostic -- runs in the Linux guest or its build
dir=/tmp/native-ui-fixture
gcc -Wall -Wextra -Werror "$dir/tests/base/toolkit-probes/native-ui/gtk-color-probe.c" \
    $(pkg-config --cflags --libs gio-2.0) -l:libgtk-4.so.1 -o "$dir/gtk-color-probe"
export PORTHOLE_NATIVE_UI_PROBE_FIRST_VALUES='{"color":[56789,32100,1234,24680]}'
PORTHOLE_NATIVE_UI_PROBE_COMMAND='["env","PORTHOLE_NATIVE_UI_COLOR=1","LD_PRELOAD=/usr/local/lib/porthole-gtk-ui.so:/usr/local/lib/porthole-file-dialogs.so","/tmp/native-ui-fixture/gtk-color-probe","accept"]'
