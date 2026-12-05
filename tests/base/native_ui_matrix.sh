#!/bin/sh
# platform: host-agnostic -- runs in the Linux guest or its build
# One disposable Linux session per capability probe; no user data or host filesystem mounts.
set -eu
image=${1:?usage: native_ui_matrix.sh probe-image family}
family=${2:?usage: native_ui_matrix.sh probe-image family}
repo=$(cd "$(dirname "$0")/../.." && pwd)
set --
case "$family" in
    electron) set -- --tmpfs /opt/Signal/resources:exec,size=4m ;;
    electron-alternate) set -- --tmpfs /opt/1Password/resources:exec,size=4m ;;
esac
if [ -n "${PORTHOLE_NATIVE_UI_TEST_BASE_SOURCE:-}" ]; then
    # Optional daemon-visible source for fixture runs against a preexisting runtime.
    set -- "$@" --mount "type=bind,src=$PORTHOLE_NATIVE_UI_TEST_BASE_SOURCE/porthole-file-dialog,dst=/usr/local/bin/porthole-file-dialog,readonly" \
        --mount "type=bind,src=$PORTHOLE_NATIVE_UI_TEST_BASE_SOURCE/porthole-file-dialog-transport.py,dst=/usr/local/lib/porthole-file-dialog-transport.py,readonly"
fi
if [ -n "${PORTHOLE_FIREFOX_TEST_SOURCE:-}" ]; then
    set -- "$@" --mount "type=bind,src=$PORTHOLE_FIREFOX_TEST_SOURCE,dst=/opt/porthole-firefox-fixture,readonly"
fi
tar -C "$repo" -cf - base/native-ui/electron.cjs base/porthole-print-portal.py base/print/portal/porthole-portals.conf tests/base/native_ui_session_probe.py tests/base/toolkit-probes |
    docker run --rm --network none --tmpfs /tmp:exec,size=512m --tmpfs /run:size=32m \
        --tmpfs /root:size=64m "$@" -i --entrypoint sh "$image" -ec '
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
