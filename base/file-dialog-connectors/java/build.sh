#!/bin/sh
# platform: host-agnostic -- runs in the Linux guest or its build
set -eu
source_dir=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
output=$1
work=$(mktemp -d "${TMPDIR:-/tmp}/porthole-java-dialogs.XXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/classes" "$(dirname "$output")"
javac -Xlint:-options --release 8 -cp /usr/share/java/asm.jar -d "$work/classes" "$source_dir"/dev/mavergreen/porthole/*.java
(cd "$work/classes" && jar xf /usr/share/java/asm.jar && rm -f META-INF/MANIFEST.MF module-info.class) || exit 1
jar cfm "$output" "$source_dir/MANIFEST.MF" -C "$work/classes" .
