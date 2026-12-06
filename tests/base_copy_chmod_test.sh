#!/bin/sh
# platform: host-agnostic
# Users build the base on their own Macs. Container Tools 20261206.1 is the first to ship buildx, so
# Porthole requires at least that release, and the base sets executable modes with COPY --chmod.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
DF="$ROOT/base/Dockerfile"
PKG="$ROOT/packaging/macos/build_pkg.sh"
PIN="$ROOT/components/container-tools/version"
MIN=20261206.1
fail() { echo "$@" >&2; exit 1; }

grep -qF -- "--requires 'container-tools>=$MIN'" "$PKG" \
  || fail "build_pkg.sh: must require container-tools>=$MIN, the first release whose docker build uses BuildKit; COPY --chmod fails on an older one. Quote it: unquoted, the shell reads >= as a redirect"

pin=$(tr -d '[:space:]' < "$PIN")
oldest=$(printf '%s\n%s\n' "$pin" "$MIN" | sort -t. -k1,1n -k2,2n | head -n 1)
[ "$oldest" = "$MIN" ] \
  || fail "components/container-tools/version is $pin, older than the $MIN the pkg requires; the 10.9 guest would refuse to install Porthole"

copied=$(awk '$1 == "COPY" && $2 !~ /^--/ { print $NF }' "$DF")
chmodded=$(awk '
  /^RUN chmod / { on = 1; sub(/^RUN chmod [0-7]+ /, "") }
  on {
    cont = /\\$/
    sub(/\\$/, "")
    for (i = 1; i <= NF; i++) { if ($i == "&&") { on = 0; break } ; print $i }
    if (!cont) on = 0
  }' "$DF")
for f in $chmodded; do
  printf '%s\n' "$copied" | grep -qxF -- "$f" \
    && fail "base/Dockerfile: $f is COPYed and then chmodded; use COPY --chmod=755"
done
echo "ok: requires container-tools>=$MIN (pin $pin); no COPY is followed by a chmod of what it copied"
