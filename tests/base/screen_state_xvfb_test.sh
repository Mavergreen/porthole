#!/bin/sh
# platform: host-agnostic -- run inside the shared Linux base, or a container with Xvfb
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/pscreen-xvfb.XXXXXX")
trap 'kill "${pid:-}" 2>/dev/null || :; rm -rf "$work"' EXIT
Xvfb -displayfd 3 -s 0 -screen 0 640x480x24 -nolisten tcp 3>"$work/display" >"$work/xvfb.log" 2>&1 &
pid=$!
i=0
while [ ! -s "$work/display" ]; do
  i=$((i+1)); [ "$i" -lt 50 ] || { cat "$work/xvfb.log"; exit 1; }
  sleep 0.1
done
export DISPLAY=":$(cat "$work/display")" PORTHOLE_TEST_XVFB=1
python3 "$root/tests/base/test_screen_state.py"
