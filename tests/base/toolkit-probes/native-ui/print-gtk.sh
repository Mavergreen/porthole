# platform: host-agnostic -- runs in the Linux guest or its build
export PORTHOLE_NATIVE_UI_PRINT=1
export PORTHOLE_NATIVE_UI_PROBE_PRINT=1
export PORTHOLE_NATIVE_UI_PROBE_PDF_PAGES=1
export GTK_USE_PORTAL=1 GTK_PRINT_BACKENDS=file XDG_CURRENT_DESKTOP=Porthole
# The print fixture has no text input. Keep IBus from starting its own portal concurrently.
export XPRA_IBUS=0 GTK_IM_MODULE=xim
export XDG_CONFIG_HOME=/tmp/native-print-config
export XDG_RUNTIME_DIR=/tmp/native-print-runtime
mkdir -p "$XDG_CONFIG_HOME/xdg-desktop-portal"
mkdir -m 700 "$XDG_RUNTIME_DIR"
cp /tmp/native-ui-fixture/base/print/portal/porthole-portals.conf "$XDG_CONFIG_HOME/xdg-desktop-portal/porthole-portals.conf"
cp /tmp/native-ui-fixture/base/print/portal/porthole-portals.conf "$XDG_CONFIG_HOME/xdg-desktop-portal/xpra-portals.conf"
PORTHOLE_NATIVE_UI_PROBE_COMMAND='["sh", "-ec", "dbus-update-activation-environment DISPLAY XAUTHORITY XDG_CURRENT_DESKTOP XDG_CONFIG_HOME XDG_RUNTIME_DIR; dbus-send --session --print-reply --dest=org.freedesktop.portal.Desktop /org/freedesktop/portal/desktop org.freedesktop.DBus.Properties.Get string:org.freedesktop.portal.Print string:version; exec python3 /tmp/native-ui-fixture/tests/base/toolkit-probes/native-ui/print_portal_gtk.py"]'
