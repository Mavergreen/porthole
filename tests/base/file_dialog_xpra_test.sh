#!/bin/sh
# platform: host-agnostic -- runs in the Linux guest or its build
# Synthetic peer and empty mapping fixture; never mounts or reads host files.
set -eu
mkdir -p /Mac/Users /Mac/Volumes
export PORTHOLE_CHOOSER_FIXTURE=/Mac/tmp/porthole-chooser-fixture
# A second desktop backend makes an unconfigured Xpra portal choose the wrong
# implementation. Porthole must select its backend even before child policy runs.
cat > /usr/share/xdg-desktop-portal/portals/porthole-test-other.portal <<'PORTAL'
[portal]
DBusName=dev.mavergreen.test.UnavailableChooser
Interfaces=org.freedesktop.impl.portal.FileChooser;
UseIn=Xpra;
PORTAL
rm -f /tmp/porthole-chooser-test-status
# Xpra's exit status does not propagate its child failure: retain it explicitly.
dbus-run-session -- xpra start :199 --daemon=no --bind=/tmp/chooser-xpra \
  --socket-dir=/tmp/xpra --socket-dirs=/tmp/xpra --notifications=no \
  --pulseaudio=no --mdns=no --exit-with-children=yes \
  --start-child="sh -c 'dbus-update-activation-environment DISPLAY XDG_CURRENT_DESKTOP XDG_RUNTIME_DIR; dbus-send --session --print-reply --dest=org.freedesktop.portal.Desktop /org/freedesktop/portal/desktop org.freedesktop.DBus.Introspectable.Introspect >/dev/null; . /usr/local/lib/porthole-file-dialog-env.sh && python3 /tmp/porthole-chooser-test/tests/base/file_dialog_session_probe.py; status=\$?; printf \"%s\\n\" \"\$status\" >/tmp/porthole-chooser-test-status; exit \"\$status\"'"
[ "$(cat /tmp/porthole-chooser-test-status 2>/dev/null || true)" = 0 ]
