#!/bin/sh
# platform: host-agnostic -- runs in the Linux guest or its build
# Build-only verified legacy SDK. Extract without changing host ownership.
set -eu
sdk=${1:?usage: qt4-sdk.sh output-directory}
source_dir=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/porthole-qt4-sdk.XXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir -p "$sdk"
while read -r name checksum url; do
  case "$name" in ''|'#'*) continue ;; *[!a-z0-9-]*) exit 1 ;; esac
  case "$url" in https://archive.debian.org/debian/pool/main/q/qt4-x11/*.deb) ;; *) exit 1 ;; esac
  [ "${#checksum}" = 64 ] || exit 1
  case "$checksum" in *[!a-f0-9]*) exit 1 ;; esac
  archive="$work/$name.deb"
  curl --fail --silent --show-error --location --proto '=https' "$url" -o "$archive"
  printf '%s  %s\n' "$checksum" "$archive" | sha256sum --check --status
  dpkg-deb --fsys-tarfile "$archive" > "$work/payload.tar"
  tar --no-same-owner -xf "$work/payload.tar" -C "$sdk"
done < "$source_dir/qt4-packages.tsv"
