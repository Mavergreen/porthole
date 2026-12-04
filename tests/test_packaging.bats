#!/usr/bin/env bats
# platform: macOS-only -- runs pkgutil
# build_pkg.sh stages the Porthole.app engine + the engine CLI/templates + the CLI wrapper
# into a productbuild .pkg with a 10.9.5 floor. Uses a fake minimal Porthole.app so the test
# needs no compiled viewer (real pkgbuild/productbuild, which macOS provides).

setup() {
  ENGINE="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  WORK="$(mktemp -d "${TMPDIR:-/tmp}/porthole-pkg-test.XXXXXX")"
  FAKEAPP="$WORK/Porthole.app"
  mkdir -p "$FAKEAPP/Contents/MacOS" "$FAKEAPP/Contents/Resources"
  printf '#!/bin/sh\n' > "$FAKEAPP/Contents/MacOS/Porthole"; chmod 755 "$FAKEAPP/Contents/MacOS/Porthole"
  # stevedore parses a bundle component's Info.plist, so the fake must be a well-formed one.
  cat > "$FAKEAPP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleIdentifier</key>
	<string>org.mavergreen.porthole</string>
	<key>CFBundleExecutable</key>
	<string>Porthole</string>
	<key>CFBundleShortVersionString</key>
	<string>9.9.9</string>
	<key>CFBundleVersion</key>
	<string>9.9.9</string>
</dict>
</plist>
PLIST
}
teardown() { [ -n "$WORK" ] && rm -rf "$WORK"; }

@test "build_pkg stages the app, the engine CLI, and the wrapper into the payload" {
  run sh "$ENGINE/packaging/macos/build_pkg.sh" 9.9.9 "$WORK/out.pkg" "$FAKEAPP"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ -f "$WORK/out.pkg" ]
  d="$WORK/expand"; pkgutil --expand "$WORK/out.pkg" "$d"
  files="$(lsbom "$d/porthole-component.pkg/Bom")"
  echo "$files" | grep -q 'Applications/Porthole.app/Contents/MacOS/Porthole'
  echo "$files" | grep -q 'Applications/Porthole.app/Contents/Resources/engine/bin/porthole'
  echo "$files" | grep -q 'Applications/Porthole.app/Contents/Resources/engine/bin/generate-viewer'
  echo "$files" | grep -q 'Applications/Porthole.app/Contents/Resources/engine/bin/porthole-icon-lib.sh'
  echo "$files" | grep -q 'Applications/Porthole.app/Contents/Resources/engine/bin/porthole-say.sh'
  echo "$files" | grep -q 'Applications/Porthole.app/Contents/Resources/engine/templates/launcher.tmpl'
  echo "$files" | grep -q 'usr/local/mavergreen/porthole/bin/porthole'
  echo "$files" | grep -q 'usr/local/mavergreen/porthole/mavergreen.plist'
  if echo "$files" | grep -q 'usr/local/bin/'; then false; fi
}

@test "the pkg declares a 10.9.5 minimum" {
  sh "$ENGINE/packaging/macos/build_pkg.sh" 9.9.9 "$WORK/out.pkg" "$FAKEAPP" >/dev/null
  d="$WORK/expand"; pkgutil --expand "$WORK/out.pkg" "$d"
  grep -q 'os-version min="10.9.5"' "$d/Distribution"
  [ "$(sed -n 's/.*<line choice="\([^"]*\)".*/\1/p' "$d/Distribution" | grep -v '^default$' | head -1)" = dev.mavergreen.base ]
}

@test "build_pkg stages engine/bin/s6-ipcserver when transport binaries are provided" {
  command -v pkgbuild >/dev/null 2>&1 || skip "pkgbuild not available"
  command -v pkgutil >/dev/null 2>&1 || skip "pkgutil not available"
  tdir="$WORK/transport"; mkdir -p "$tdir"
  for b in s6-ipcserver s6-ipcserver-socketbinder s6-ipcserverd s6-setlock; do
    printf 'fake\n' > "$tdir/$b"; chmod +x "$tdir/$b"
  done
  PORTHOLE_TRANSPORT_DIR="$tdir" run sh "$ENGINE/packaging/macos/build_pkg.sh" \
      9.9.9 "$WORK/out-transport.pkg" "$FAKEAPP"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  d="$WORK/expand-transport"; pkgutil --expand "$WORK/out-transport.pkg" "$d"
  files="$(lsbom "$d/porthole-component.pkg/Bom")"
  echo "$files" | grep -q 'engine/bin/s6-ipcserver' \
    || { echo "transport not in payload: $files"; return 1; }
  for _b in s6-ipcserver-socketbinder s6-ipcserverd s6-setlock; do
    echo "$files" | grep -q "engine/bin/$_b" \
      || { echo "missing engine/bin/$_b in payload"; return 1; }
  done
}

@test "build_pkg stages the stand-in tools: the bridge always, the Mac binaries when provided" {
  command -v pkgbuild >/dev/null 2>&1 || skip "pkgbuild not available"
  command -v pkgutil >/dev/null 2>&1 || skip "pkgutil not available"
  sdir="$WORK/standin"; mkdir -p "$sdir"
  for b in porthole-caller porthole-watch-exit; do
    printf 'fake\n' > "$sdir/$b"; chmod +x "$sdir/$b"
  done
  PORTHOLE_STANDIN_DIR="$sdir" run sh "$ENGINE/packaging/macos/build_pkg.sh" \
      9.9.9 "$WORK/out-standin.pkg" "$FAKEAPP"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  d="$WORK/expand-standin"; pkgutil --expand "$WORK/out-standin.pkg" "$d"
  files="$(lsbom "$d/porthole-component.pkg/Bom")"
  for _b in porthole-standin-bridge porthole-standin-run porthole-caller porthole-watch-exit porthole-spec-lib.sh porthole-cli porthole-badge-watch porthole-screen-state porthole-follow porthole-native-host porthole-menubar-art; do
    echo "$files" | grep -q "engine/bin/$_b" \
      || { echo "missing engine/bin/$_b in payload: $files"; return 1; }
  done
}

# Each materialized app carries its own copy of the engine, so a Porthole upgrade that left them
# alone would leave every app running the old one. The pkg's postinstall updates a
# preset once its new Linux base is available.
@test "postinstall keeps the old preset until the new Linux base is available" {
  command -v pkgutil >/dev/null 2>&1 || skip "pkgutil not available"
  sh "$ENGINE/packaging/macos/build_pkg.sh" 9.9.9 "$WORK/out.pkg" "$FAKEAPP" >/dev/null
  d="$WORK/expand"; pkgutil --expand "$WORK/out.pkg" "$d"
  T="$WORK/target"; mkdir -p "$T"
  (cd "$T" && gzip -dc "$d/porthole-component.pkg/Payload" | cpio -id --quiet) || return 1
  (cd "$T" && gzip -dc "$d/mavergreen-base.pkg/Payload" | cpio -id --quiet) || return 1
  P="$T/usr/local/mavergreen/thunderbird-preset/share/porthole/presets"; mkdir -p "$P"
  cp "$ENGINE/examples/thunderbird.conf" "$P/"
  mkdir -p "$T/Applications/Linux Thunderbird.app/Contents/MacOS"
  printf 'stale\n' > "$T/Applications/Linux Thunderbird.app/Contents/MacOS/Porthole"

  mkdir -p "$WORK/bin"
  cat > "$WORK/bin/docker" <<'EOF'
#!/bin/sh
[ "${TEST_BASE_AVAILABLE:-}" = 1 ] && [ "$*" = 'image inspect ghcr.io/mavergreen/porthole-base:9.9.9' ]
EOF
  chmod +x "$WORK/bin/docker"
  export PATH="$WORK/bin:$PATH"

  run env TEST_BASE_AVAILABLE=0 sh "$d/porthole-component.pkg/Scripts/postinstall" "$WORK/out.pkg" "$T" "$T" "$T"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'stale' "$T/Applications/Linux Thunderbird.app/Contents/MacOS/Porthole"

  run env TEST_BASE_AVAILABLE=1 sh "$d/porthole-component.pkg/Scripts/postinstall" "$WORK/out.pkg" "$T" "$T" "$T"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  cmp -s "$FAKEAPP/Contents/MacOS/Porthole" "$T/Applications/Linux Thunderbird.app/Contents/MacOS/Porthole"
  [ -f "$T/Applications/Linux Thunderbird.app/Contents/Resources/thunderbird.container" ]
}

@test "postinstall with no presets installed does nothing and succeeds" {
  command -v pkgutil >/dev/null 2>&1 || skip "pkgutil not available"
  sh "$ENGINE/packaging/macos/build_pkg.sh" 9.9.9 "$WORK/out.pkg" "$FAKEAPP" >/dev/null
  d="$WORK/expand"; pkgutil --expand "$WORK/out.pkg" "$d"
  T="$WORK/target"; mkdir -p "$T"
  (cd "$T" && gzip -dc "$d/porthole-component.pkg/Payload" | cpio -id --quiet) || return 1
  (cd "$T" && gzip -dc "$d/mavergreen-base.pkg/Payload" | cpio -id --quiet) || return 1
  run sh "$d/porthole-component.pkg/Scripts/postinstall" "$WORK/out.pkg" "$T" "$T" "$T"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ -z "$(ls "$T/Applications" | grep -v '^Porthole.app$')" ]
}

@test "the tree's porthole is an exec shim into the engine, so the farm link keeps \$0 resolution" {
  sh "$ENGINE/packaging/macos/build_pkg.sh" 9.9.9 "$WORK/out.pkg" "$FAKEAPP" >/dev/null
  d="$WORK/expand"; pkgutil --expand "$WORK/out.pkg" "$d"
  T="$WORK/target"; mkdir -p "$T"
  (cd "$T" && gzip -dc "$d/porthole-component.pkg/Payload" | cpio -id --quiet) || return 1
  shim="$T/usr/local/mavergreen/porthole/bin/porthole"
  [ -x "$shim" ]
  [ ! -L "$shim" ]
  grep -qx 'exec "/Applications/Porthole.app/Contents/Resources/engine/bin/porthole" "$@"' "$shim"
}
