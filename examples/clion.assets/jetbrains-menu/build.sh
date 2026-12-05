#!/bin/sh
# platform: host-agnostic -- runs in the Linux guest or its build
set -eu
ide=$(CDPATH= cd -- "${1:?usage: build.sh IDE-directory output-directory}" && pwd)
output=${2:?output-directory}
source_dir=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/porthole-jetbrains-menu.XXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/classes" "$work/test"
javac --release 17 -cp "$ide/lib/*" -d "$work/classes" "$source_dir"/src/dev/mavergreen/porthole/menu/*.java
javac --release 17 -cp "$work/classes:$ide/lib/*" -d "$work/test" "$source_dir/MenuWireTest.java"
java -cp "$work/test:$work/classes:$ide/lib/*" MenuWireTest
if command -v jar >/dev/null 2>&1; then
  jar cf "$work/porthole-jetbrains-menu.jar" -C "$work/classes" . -C "$source_dir/resources" .
else
  # CLion's Linux runtime has javac but can omit the jar archiver.
  python3 - "$work/porthole-jetbrains-menu.jar" "$work/classes" "$source_dir/resources" <<'PYTHON'
from pathlib import Path
import sys
from zipfile import ZIP_DEFLATED, ZipFile

with ZipFile(sys.argv[1], "w", ZIP_DEFLATED) as archive:
    for directory in sys.argv[2:]:
        root = Path(directory)
        for entry in sorted(root.rglob("*")):
            if entry.is_file():
                archive.write(entry, entry.relative_to(root).as_posix())
PYTHON
fi
mkdir -p "$output/PortholeNativeMenus/lib"
install -m 0644 "$work/porthole-jetbrains-menu.jar" "$output/PortholeNativeMenus/lib/"
