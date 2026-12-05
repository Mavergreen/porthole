#!/bin/sh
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
jar cf "$work/porthole-jetbrains-menu.jar" -C "$work/classes" . -C "$source_dir/resources" .
mkdir -p "$output/PortholeNativeMenus/lib"
install -m 0644 "$work/porthole-jetbrains-menu.jar" "$output/PortholeNativeMenus/lib/"
