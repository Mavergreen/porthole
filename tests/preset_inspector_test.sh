#!/bin/sh
# platform: host-agnostic
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
exec python3 -B "$HERE/test_preset_inspector.py"
