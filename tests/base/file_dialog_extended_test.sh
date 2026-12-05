#!/bin/sh
# platform: host-agnostic -- runs in the Linux guest or its build
# Run from the Mac with its managed share mounted in the Docker VM.
set -eu
image=${1:?usage: file_dialog_extended_test.sh probe-image family Mac-fixture}
family=${2:?probe family}
fixture=${3:?Mac synthetic fixture path}
root=$(CDPATH= cd -- "$(dirname "$0")/../.." && pwd)
case "$family" in gtk2|gtk2-legacy|gtk3|gtk4|qt5|qt6|java-swing|java-awt|gtk3-lifetime|gtk3-reuse|qt4|qt4-lifetime|qt4-hide-lifetime|kio5|kio6|kio5-lifetime|kio6-lifetime|kio5-child-lifetime|kio6-child-lifetime|kio5-suffix|kio6-suffix|kio5-scope|kio6-scope|kio5-mixed|kio6-mixed|fltk-native|fltk-forced|fltk-direct|fltk-run|javafx|swt|qml5|qml6|zenity|kdialog) ;; *) exit 2;; esac
exec docker run --rm --security-opt seccomp=unconfined --security-opt apparmor=unconfined --shm-size 512m \
 -v "$root:/src:ro" -v "${PORTHOLE_MAC_VM_ROOT:-/mnt/porthole-mac}:/Mac" \
 -e "PORTHOLE_CHOOSER_FIXTURE=/Mac$fixture" -e "PORTHOLE_PROBE_TIMEOUT=45" \
 -e "PORTHOLE_QT4_SDK=${PORTHOLE_QT4_SDK:-/opt/porthole-qt4}" -e "PORTHOLE_EXTENDED_FAMILY=$family" \
 -e QT_QUICK_BACKEND=software -e LIBGL_ALWAYS_SOFTWARE=1 \
 --entrypoint sh "$image" -ec '
 dbus-run-session -- xpra start :199 --daemon=no --bind=/tmp/chooser-xpra \
  --socket-dir=/tmp/xpra --socket-dirs=/tmp/xpra --notifications=no --pulseaudio=no --mdns=no --exit-with-children=yes \
  --start-child="sh -c '\''sh /src/tests/base/toolkit-probes/extended/run.sh \"$PORTHOLE_EXTENDED_FAMILY\"; status=\$?; printf \"%s\\n\" \"\$status\" >/tmp/porthole-probe-status; exit \"\$status\"'\''"
 test -f /tmp/porthole-probe-status
 exit "$(cat /tmp/porthole-probe-status)"
 '
