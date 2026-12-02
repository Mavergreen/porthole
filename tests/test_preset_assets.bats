#!/usr/bin/env bats
# platform: host-agnostic
setup() {
  ENGINE="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  WORK=$(mktemp -d "${TMPDIR:-/tmp}/porthole-assets.XXXXXX")
  cp "$ENGINE/examples/thunderbird.conf" "$WORK/probe.conf"
}
teardown() { rm -rf "$WORK"; }
@test "preset assets enter the build context before app setup" {
  mkdir -p "$WORK/probe.assets/nested"
  printf payload > "$WORK/probe.assets/nested/adapter.js"
  "$ENGINE/bin/generate-viewer" "$WORK/probe.conf" --out "$WORK/out" >/dev/null
  cmp "$WORK/probe.assets/nested/adapter.js" "$WORK/out/probe/preset-assets/nested/adapter.js"
  grep -q '^COPY preset-assets/ /usr/local/share/porthole/preset-assets/' "$WORK/out/probe/Dockerfile"
}
@test "presets without assets do not acquire a COPY dependency" {
  "$ENGINE/bin/generate-viewer" "$WORK/probe.conf" --out "$WORK/out" >/dev/null
  ! grep -q 'COPY preset-assets' "$WORK/out/probe/Dockerfile"
}
@test "materialized app retains its preset assets" {
  command -v /usr/libexec/PlistBuddy >/dev/null || skip 'macOS only'
  mkdir -p "$WORK/probe.assets"
  printf adapter > "$WORK/probe.assets/adapter.js"
  PORTHOLE_MATERIALIZE_NO_ICON=1 "$ENGINE/bin/porthole" materialize "$WORK/probe.conf" --apps-dir "$WORK/apps" >/dev/null
  cmp "$WORK/probe.assets/adapter.js" "$WORK/apps/Linux Thunderbird.app/Contents/Resources/probe/preset-assets/adapter.js"
}
