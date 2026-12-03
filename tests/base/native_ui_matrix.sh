#!/bin/sh
# One disposable Linux session per capability probe; no user data or host filesystem mounts.
set -eu
image=${1:?usage: native_ui_matrix.sh probe-image family}
family=${2:?usage: native_ui_matrix.sh probe-image family}
repo=$(cd "$(dirname "$0")/../.." && pwd)
tar -C "$repo" -cf - tests/base/native_ui_session_probe.py tests/base/toolkit-probes |
    docker run --rm --network none -i --entrypoint sh "$image" -ec '
        mkdir /tmp/native-ui-fixture
        tar -xf - -C /tmp/native-ui-fixture
        family=$1
        case "$family" in
            transport) unset PORTHOLE_NATIVE_UI_PROBE_COMMAND ;;
            *) . "/tmp/native-ui-fixture/tests/base/toolkit-probes/native-ui/$family.sh" ;;
        esac
        export PORTHOLE_NATIVE_UI_PROBE_COMMAND
        dbus-run-session -- xpra start :199 --daemon=no --bind=/tmp/native-ui-xpra \
           --socket-dir=/tmp/xpra --socket-dirs=/tmp/xpra --notifications=no \
           --pulseaudio=no --mdns=no --exit-with-children=yes \
           --start-child="sh -c '\''python3 /tmp/native-ui-fixture/tests/base/native_ui_session_probe.py \"\${PORTHOLE_NATIVE_UI_PROBE_COMMAND:-null}\"; result=\$?; printf \"%s\\n\" \"\$result\" >/tmp/native-ui-status; exit \"\$result\"'\''"
        test "$(cat /tmp/native-ui-status)" = 0
        printf "PASS native UI matrix %s\n" "$family"
    ' sh "$family"
