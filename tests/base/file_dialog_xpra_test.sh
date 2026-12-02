#!/bin/sh
# Synthetic peer and empty mapping fixture; never mounts or reads host files.
set -eu
mkdir -p /Mac/Users /Mac/Volumes
export PORTHOLE_CHOOSER_FIXTURE=/Mac/tmp/porthole-chooser-fixture
exec dbus-run-session -- xpra start :199 --daemon=no --bind=/tmp/chooser-xpra \
  --socket-dir=/tmp/xpra --socket-dirs=/tmp/xpra --notifications=no \
  --pulseaudio=no --mdns=no --exit-with-children=yes \
  --start-child="sh -c '. /usr/local/lib/porthole-file-dialog-env.sh && exec python3 /tmp/porthole-chooser-test/tests/base/file_dialog_session_probe.py'"
