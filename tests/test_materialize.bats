#!/usr/bin/env bats
# platform: macOS-only -- runs PlistBuddy
# porthole materialize: render a preset conf into a standalone "Linux <App>.app" that
# wraps the SHARED installed Porthole engine. Structural test -- no live container
# (icon extraction skipped via PORTHOLE_MATERIALIZE_NO_ICON).

setup() {
  ENGINE="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  APPS="$(mktemp -d "${TMPDIR:-/tmp}/porthole-apps.XXXXXX")"
  # Never read this Mac's real icon caches.
  export PORTHOLE_ICON_CACHE="$APPS/sys-icons" PORTHOLE_USER_ICON_CACHE="$APPS/user-icons"
}
teardown() {
  [ -n "$APPS" ] && rm -rf "$APPS"
}

@test "materialize builds a standalone Linux <App>.app from a preset conf" {
  run "$ENGINE/bin/porthole" materialize "$ENGINE/examples/thunderbird.conf" --apps-dir "$APPS"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ -d "$APPS/Linux Thunderbird.app" ]
}

@test "installer materialization keeps the old app until the new base is available" {
  export PORTHOLE_MATERIALIZE_NO_ICON=1 PORTHOLE_LSREGISTER=/usr/bin/true
  bundle="$APPS/Linux Thunderbird.app"
  recipe="$bundle/Contents/Resources/thunderbird/Dockerfile"
  mkdir -p "$APPS/bin"
  cat > "$APPS/bin/docker" <<'EOF'
#!/bin/sh
case "$*" in
  'image inspect fixture/base:next') [ "${FIXTURE_BASE:-}" = local ] ;;
  'manifest inspect fixture/base:next') [ "${FIXTURE_BASE:-}" = registry ] ;;
  *) exit 1 ;;
esac
EOF
  chmod +x "$APPS/bin/docker"
  export PATH="$APPS/bin:$PATH"
  conf="$ENGINE/examples/thunderbird.conf"

  for source in local registry; do
    PORTHOLE_BASE_REF=fixture/base:previous "$ENGINE/bin/porthole" materialize "$conf" --apps-dir "$APPS"
    touch "$bundle/keep-me"
    run env PORTHOLE_BASE_REF=fixture/base:next "$ENGINE/bin/porthole" materialize "$conf" \
      --apps-dir "$APPS" --keep-existing-if-base-unavailable
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ -f "$bundle/keep-me" ]
    grep -qx 'FROM fixture/base:previous' "$recipe"

    run env FIXTURE_BASE="$source" PORTHOLE_BASE_REF=fixture/base:next "$ENGINE/bin/porthole" \
      materialize "$conf" --apps-dir "$APPS" --keep-existing-if-base-unavailable
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ ! -e "$bundle/keep-me" ]
    grep -qx 'FROM fixture/base:next' "$recipe"
  done
}

@test "the stub starts the viewer first, handing it the launcher" {
  fake="$APPS/fake-engine"; printf '#!/bin/sh\necho "VIEWER $*"\n' > "$fake"; chmod +x "$fake"
  PORTHOLE_ENGINE_BIN="$fake" "$ENGINE/bin/porthole" materialize "$ENGINE/examples/thunderbird.conf" --apps-dir "$APPS" >/dev/null
  B="$APPS/Linux Thunderbird.app/Contents"
  run "$B/MacOS/thunderbird" --rebuild
  [ "$output" = "VIEWER --launch $(cd "$B/Resources/bin" && pwd)/thunderbird --rebuild" ]
}

@test "the launcher's viewer path is exactly the one the stub starts (the watcher matches it)" {
  "$ENGINE/bin/porthole" materialize "$ENGINE/examples/thunderbird.conf" --apps-dir "$APPS" >/dev/null
  L="$APPS/Linux Thunderbird.app/Contents/Resources/bin/thunderbird"
  grep -q '_bin="${THUNDERBIRD_VIEWER_BIN:-$(cd "$_root/../MacOS" \&\& pwd)/Porthole}"' "$L"
}

@test "the bundle carries the launch protocol library" {
  "$ENGINE/bin/porthole" materialize "$ENGINE/examples/thunderbird.conf" --apps-dir "$APPS" >/dev/null
  [ -f "$APPS/Linux Thunderbird.app/Contents/Resources/bin/porthole-say.sh" ]
}

@test "the bundle carries the rendered container recipe" {
  "$ENGINE/bin/porthole" materialize "$ENGINE/examples/thunderbird.conf" --apps-dir "$APPS" >/dev/null
  [ -f "$APPS/Linux Thunderbird.app/Contents/Resources/thunderbird/Dockerfile" ]
}

@test "the materialized app retains its preset assets" {
  cp "$ENGINE/examples/thunderbird.conf" "$APPS/probe.conf"
  mkdir -p "$APPS/probe.assets"
  printf adapter > "$APPS/probe.assets/adapter.js"
  PORTHOLE_MATERIALIZE_NO_ICON=1 "$ENGINE/bin/porthole" materialize "$APPS/probe.conf" --apps-dir "$APPS"
  cmp "$APPS/probe.assets/adapter.js" "$APPS/Linux Thunderbird.app/Contents/Resources/probe/preset-assets/adapter.js"
}

@test "Info.plist names the app and the per-app bundle id" {
  "$ENGINE/bin/porthole" materialize "$ENGINE/examples/thunderbird.conf" --apps-dir "$APPS" >/dev/null
  P="$APPS/Linux Thunderbird.app/Contents/Info.plist"
  [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleName' "$P")" = "Linux Thunderbird" ]
  [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$P")" = "dev.mavergreen.porthole.thunderbird" ]
}

@test "the app carries its OWN engine binary + recovery watcher and execs it in place" {
  # A copied binary makes each materialized app a distinct LaunchServices app (own icon/name/instance),
  # so several viewers can run at once -- rather than all reactivating one shared Porthole.app.
  fake="$APPS/fake-engine"; printf '#!/bin/sh\nexit 0\n' > "$fake"; chmod +x "$fake"
  PORTHOLE_ENGINE_BIN="$fake" "$ENGINE/bin/porthole" \
    materialize "$ENGINE/examples/thunderbird.conf" --apps-dir "$APPS" >/dev/null
  B="$APPS/Linux Thunderbird.app/Contents"
  [ -x "$B/MacOS/Porthole" ]                                 # its own copy of the viewer engine binary
  [ -x "$B/Resources/bin/porthole-recover-watch" ]          # the recovery watcher, bundled
  grep -q 'exec "$_bin" "$XPRA_SOCK"' "$B/Resources/bin/thunderbird"   # runs it IN PLACE
  ! grep -q 'open "$APP"' "$B/Resources/bin/thunderbird" || false     # not `open` of a shared app
}

@test "the app carries the viewer's Frameworks beside its engine binary" {
  # The viewer links Recaulk's accessibility stand-in from @executable_path/../Frameworks.
  fake="$APPS/engine/Contents/MacOS/Porthole"; mkdir -p "${fake%/*}" "$APPS/engine/Contents/Frameworks"
  printf '#!/bin/sh\nexit 0\n' > "$fake"; chmod +x "$fake"
  printf 'stand-in\n' > "$APPS/engine/Contents/Frameworks/libRecaulkAppKit.dylib"
  PORTHOLE_ENGINE_BIN="$fake" "$ENGINE/bin/porthole" \
    materialize "$ENGINE/examples/thunderbird.conf" --apps-dir "$APPS" >/dev/null
  cmp "$APPS/engine/Contents/Frameworks/libRecaulkAppKit.dylib" \
    "$APPS/Linux Thunderbird.app/Contents/Frameworks/libRecaulkAppKit.dylib"
}

@test "the app carries the outside accessibility reader beside its engine binary" {
  fake="$APPS/engine/Contents/MacOS/Porthole"; mkdir -p "${fake%/*}"
  printf '#!/bin/sh\nexit 0\n' > "$fake"; chmod +x "$fake"
  printf '#!/bin/sh\nexit 0\n' > "$APPS/engine/Contents/MacOS/porthole-a11y-reader"
  chmod +x "$APPS/engine/Contents/MacOS/porthole-a11y-reader"
  PORTHOLE_ENGINE_BIN="$fake" "$ENGINE/bin/porthole" \
    materialize "$ENGINE/examples/thunderbird.conf" --apps-dir "$APPS" >/dev/null
  B="$APPS/Linux Thunderbird.app/Contents/MacOS"
  [ -x "$B/porthole-a11y-reader" ] || false
  cmp "$APPS/engine/Contents/MacOS/porthole-a11y-reader" "$B/porthole-a11y-reader" || false
}

# Icons: fixtures from our own penguin; logger stubbed to a file; both caches in the temp dir.
icon_setup() {
  command -v sips >/dev/null 2>&1 || skip "needs sips (macOS)"
  export PORTHOLE_ICON_CACHE="$APPS/sys-icons" PORTHOLE_USER_ICON_CACHE="$APPS/user-icons"
  mkdir -p "$APPS/bin"; printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "%s/logger.log"\n' "$APPS" > "$APPS/bin/logger"
  chmod +x "$APPS/bin/logger"; export PATH="$APPS/bin:$PATH"
  ln -s "$BATS_TEST_DIRNAME/stubs/dscl" "$APPS/bin/dscl"; export STUB_LOG="$APPS/stub.log"; : > "$STUB_LOG"
  sips -s format png "$ENGINE/packaging/macos/penguin.icns" --out "$APPS/p1024.png" >/dev/null
  sips -z 180 180 "$APPS/p1024.png" --out "$APPS/p180.png" >/dev/null
  sips -z 512 512 "$APPS/p1024.png" --out "$APPS/p512.png" >/dev/null
  unset PORTHOLE_MATERIALIZE_NO_ICON
  sed '/^ICON_URL=/d' "$ENGINE/examples/thunderbird.conf" > "$APPS/thunderbird.conf"
}
with_icon_url() { printf 'ICON_URL=%s\n' "$1" >> "$APPS/thunderbird.conf"; }
mat() { "$ENGINE/bin/porthole" materialize "$APPS/thunderbird.conf" --apps-dir "$APPS" >/dev/null; }
R() { printf '%s' "$APPS/Linux Thunderbird.app/Contents/Resources"; }

@test "no icon anywhere: the penguin, recorded as width 0" {
  icon_setup; mat
  cmp -s "$(R)/AppIcon.icns" "$ENGINE/packaging/macos/penguin.icns"
  [ "$(cat "$(R)/AppIcon.width")" = 0 ]
  [ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIconFile' "$APPS/Linux Thunderbird.app/Contents/Info.plist")" = AppIcon ]
}

@test "ICON_URL of any size lands in the system cache and the bundle" {
  icon_setup; with_icon_url "file://$APPS/p180.png"; mat
  [ -f "$APPS/sys-icons/thunderbird.icns" ]
  w=$(cat "$(R)/AppIcon.width"); [ "$w" -gt 0 ] && [ "$w" -le 180 ]   # never upscaled: 128 for a 180 source
  cmp -s "$(R)/AppIcon.icns" "$APPS/sys-icons/thunderbird.icns"
}

@test "a 404 ICON_URL keeps the cached icon, succeeds, and logs why" {
  icon_setup; with_icon_url "file://$APPS/p512.png"; mat
  cp "$APPS/sys-icons/thunderbird.icns" "$APPS/before.icns"
  sed -i '' "s|^ICON_URL=.*|ICON_URL=file://$APPS/gone.png|" "$APPS/thunderbird.conf"
  run "$ENGINE/bin/porthole" materialize "$APPS/thunderbird.conf" --apps-dir "$APPS"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  cmp -s "$APPS/sys-icons/thunderbird.icns" "$APPS/before.icns"
  [ "$(cat "$(R)/AppIcon.width")" = 512 ]
  grep -q 'porthole thunderbird: ICON_URL fetch failed' "$APPS/logger.log"
}

@test "an ICON_URL serving a non-PNG keeps the cached icon and logs why" {
  icon_setup; with_icon_url "file://$APPS/p512.png"; mat
  printf '<html>moved</html>' > "$APPS/page.png"
  sed -i '' "s|^ICON_URL=.*|ICON_URL=file://$APPS/page.png|" "$APPS/thunderbird.conf"
  mat
  [ "$(icon_w "$APPS/sys-icons/thunderbird.icns")" = 512 ]
  grep -q 'thunderbird: ICON_URL is not a PNG' "$APPS/logger.log"
}
icon_w() { sips -g pixelWidth "$1" | awk '/pixelWidth/{print $2}'; }

@test "the app's own icon wins over a larger ICON_URL icon, and the bundle records which it wears" {
  icon_setup; with_icon_url "file://$APPS/p512.png"; mat
  [ "$(cat "$(R)/AppIcon.source")" = url ]
  mkdir -p "$APPS/user-icons"
  . "$ENGINE/bin/porthole-icon-lib.sh"; icon_png_to_icns "$APPS/p180.png" "$APPS/user-icons/thunderbird.icns"
  mat
  cmp -s "$(R)/AppIcon.icns" "$APPS/user-icons/thunderbird.icns"
  [ "$(cat "$(R)/AppIcon.source")" = app ]
}

@test "the penguin is recorded as the penguin" {
  icon_setup; mat
  [ "$(cat "$(R)/AppIcon.source")" = penguin ]
}

@test "re-materializing keeps a cached real icon (no penguin reset)" {
  icon_setup; with_icon_url "file://$APPS/p512.png"; mat
  export PORTHOLE_MATERIALIZE_NO_ICON=1; mat
  [ "$(cat "$(R)/AppIcon.width")" = 512 ]
}

@test "PORTHOLE_MATERIALIZE_NO_ICON makes no fetch" {
  icon_setup; with_icon_url "file://$APPS/p512.png"
  PORTHOLE_MATERIALIZE_NO_ICON=1 "$ENGINE/bin/porthole" materialize "$APPS/thunderbird.conf" --apps-dir "$APPS" >/dev/null
  [ ! -f "$APPS/sys-icons/thunderbird.icns" ]
}

@test "a console user found through the directory, home with a space, supplies the icon" {
  icon_setup; unset PORTHOLE_USER_ICON_CACHE
  export STUB_HOME="$APPS/home dir"; mkdir -p "$STUB_HOME/Library/Caches/dev.mavergreen.porthole"
  . "$ENGINE/bin/porthole-icon-lib.sh"; icon_png_to_icns "$APPS/p512.png" "$STUB_HOME/Library/Caches/dev.mavergreen.porthole/thunderbird.icns"
  run env PORTHOLE_CONSOLE_USER=alice "$ENGINE/bin/porthole" materialize "$APPS/thunderbird.conf" --apps-dir "$APPS"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q '^dscl /Search -read /Users/alice NFSHomeDirectory$' "$STUB_LOG" || return 1
  [ "$(cat "$(R)/AppIcon.width")" = 512 ]
}

@test "no console user (root, or none at all): the user cache is never read, and the log says so" {
  icon_setup; unset PORTHOLE_USER_ICON_CACHE
  export STUB_HOME="$APPS/home"; mkdir -p "$STUB_HOME/Library/Caches/dev.mavergreen.porthole"
  . "$ENGINE/bin/porthole-icon-lib.sh"; icon_png_to_icns "$APPS/p512.png" "$STUB_HOME/Library/Caches/dev.mavergreen.porthole/thunderbird.icns"
  for u in root ''; do
    run env PORTHOLE_CONSOLE_USER="$u" "$ENGINE/bin/porthole" materialize "$APPS/thunderbird.conf" --apps-dir "$APPS"
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
    [ "$(cat "$(R)/AppIcon.width")" = 0 ] || return 1
  done
  ! grep -q '^dscl' "$STUB_LOG" || return 1
  grep -q 'thunderbird: no console user; used only the system icon cache' "$APPS/logger.log" || return 1
  grep -q 'thunderbird: no cached icon; the app wears the penguin' "$APPS/logger.log"
}

@test "a system icon cache it can't create is logged as such, not as a failed conversion" {
  icon_setup; with_icon_url "file://$APPS/p512.png"
  export PORTHOLE_ICON_CACHE="$APPS/ro/icons"; mkdir -p "$APPS/ro"; chmod 0555 "$APPS/ro"
  run "$ENGINE/bin/porthole" materialize "$APPS/thunderbird.conf" --apps-dir "$APPS"
  chmod 0755 "$APPS/ro"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" != *"mkdir"* ]] || return 1
  grep -q "thunderbird: can't write the icon cache $APPS/ro/icons" "$APPS/logger.log" || return 1
  ! grep -q 'could not be converted' "$APPS/logger.log" || return 1
}

@test "the bundle carries the icon library for its launcher" {
  icon_setup; mat
  [ -f "$(R)/bin/porthole-icon-lib.sh" ]
}

# materialize runs as root in a pkg postinstall; the user cache is the console user's to write. Root
# must never follow a symlink there (it could copy a root-only file into a world-readable bundle).
@test "a symlink in the user's icon cache is never followed by root" {
  icon_setup; mkdir -p "$APPS/user-icons"
  . "$ENGINE/bin/porthole-icon-lib.sh"; icon_png_to_icns "$APPS/p512.png" "$APPS/elsewhere.icns"
  ln -s "$APPS/elsewhere.icns" "$APPS/user-icons/thunderbird.icns"
  mat
  [ "$(cat "$(R)/AppIcon.width")" = 0 ]
}

@test "a non-image in the user's icon cache is never chosen" {
  icon_setup; mkdir -p "$APPS/user-icons"; printf 'root:secret\n' > "$APPS/user-icons/thunderbird.icns"
  mat
  [ "$(cat "$(R)/AppIcon.width")" = 0 ]
  cmp -s "$(R)/AppIcon.icns" "$ENGINE/packaging/macos/penguin.icns"
}

# An app whose own About can be opened directly (1Password: a settings link handed to the running app)
# names the command; its About menu item runs it in the container instead of the generic panel.
about_conf() {
  mkdir -p "$APPS/conf"
  sed '/^ABOUT_CMD=/d' "$ENGINE/examples/thunderbird.conf" > "$APPS/conf/thunderbird.conf"
  printf "ABOUT_CMD='/usr/bin/demo-app --show about'\n" >> "$APPS/conf/thunderbird.conf"
}

@test "an ABOUT_CMD app's launcher opens its About in the container, and nothing more" {
  about_conf
  "$ENGINE/bin/porthole" materialize "$APPS/conf/thunderbird.conf" --apps-dir "$APPS" >/dev/null
  B="$APPS/Linux Thunderbird.app/Contents"
  [ "$(/usr/libexec/PlistBuddy -c 'Print :PortholeHasAbout' "$B/Info.plist")" = true ] || return 1
  d="$APPS/stubs"; mkdir -p "$d"
  printf '#!/bin/sh\necho "docker $*" >> "%s/log"\n' "$APPS" > "$d/docker"
  printf '#!/bin/sh\n[ "$1" = status ] && echo running\nexit 0\n' > "$d/docker-machine-ctl"
  printf '#!/bin/sh\nexit 0\n' > "$d/docker-machine"
  printf '#!/bin/sh\necho "porthole $*" >> "%s/log"\n' "$APPS" > "$d/porthole"
  chmod +x "$d"/*
  run env PATH="$d:/usr/bin:/bin" PORTHOLE_BIN="$d/porthole" DOCKER_HOST= DOCKER_CONTEXT= "$B/Resources/bin/thunderbird" --about
  [ "$status" -eq 0 ] || { echo "$output"; cat "$APPS/log"; return 1; }
  grep -q "^docker exec -d -u thunderbird -e DISPLAY=:100 -e HOME=/home/thunderbird -e XDG_RUNTIME_DIR=/run/user/1000 thunderbird-gui sh -c /usr/bin/demo-app --show about$" "$APPS/log" || { cat "$APPS/log"; return 1; }
  ! grep -q '^porthole ' "$APPS/log" || { cat "$APPS/log"; return 1; }
}

@test "an app without ABOUT_CMD keeps the generic About" {
  "$ENGINE/bin/porthole" materialize "$ENGINE/examples/thunderbird.conf" --apps-dir "$APPS" >/dev/null
  B="$APPS/Linux Thunderbird.app/Contents"
  ! /usr/libexec/PlistBuddy -c 'Print :PortholeHasAbout' "$B/Info.plist" >/dev/null 2>&1 || return 1
  ! grep -q -- '--about' "$B/Resources/bin/thunderbird" || false
}

# A preset's URL_SCHEMES make the app the Mac's handler for them (open sgnl://... reaches Signal).
@test "the app declares the preset's URL schemes in its Info.plist" {
  cp "$ENGINE/examples/thunderbird.conf" "$APPS/thunderbird.conf"
  printf "URL_SCHEMES='x-demo x-other'\n" >> "$APPS/thunderbird.conf"
  printf '#!/bin/sh\necho "$@" >> "%s/lsreg"\n' "$APPS" > "$APPS/lsregister"; chmod +x "$APPS/lsregister"
  run env PORTHOLE_LSREGISTER="$APPS/lsregister" "$ENGINE/bin/porthole" materialize "$APPS/thunderbird.conf" --apps-dir "$APPS"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  # Registered now, so its links work before its first launch (the pkg's postinstall makes it).
  [ "$(cat "$APPS/lsreg")" = "-f $APPS/Linux Thunderbird.app" ]
  P="$APPS/Linux Thunderbird.app/Contents/Info.plist"
  pb() { /usr/libexec/PlistBuddy -c "Print :$1" "$P"; }
  [ "$(pb CFBundleURLTypes:0:CFBundleURLName)" = "Linux Thunderbird URL" ]
  [ "$(pb CFBundleURLTypes:0:CFBundleURLSchemes:0)" = x-demo ]
  [ "$(pb CFBundleURLTypes:0:CFBundleURLSchemes:1)" = x-other ]
}

@test "an app without URL schemes declares none" {
  printf '#!/bin/sh\necho "$@" >> "%s/lsreg"\n' "$APPS" > "$APPS/lsregister"; chmod +x "$APPS/lsregister"
  PORTHOLE_LSREGISTER="$APPS/lsregister" "$ENGINE/bin/porthole" materialize "$ENGINE/examples/thunderbird.conf" --apps-dir "$APPS" >/dev/null
  ! /usr/libexec/PlistBuddy -c "Print :CFBundleURLTypes" "$APPS/Linux Thunderbird.app/Contents/Info.plist" 2>/dev/null || false
  [ ! -e "$APPS/lsreg" ]
}

# A preset's websites go into its app, so anything that fills or routes by site can read them unlaunched.
@test "materialize writes a preset's websites into its Info.plist" {
  cp "$ENGINE/examples/thunderbird.conf" "$APPS/thunderbird.conf"
  printf "WEBSITES='zoom.us zoom.com'\n" >> "$APPS/thunderbird.conf"
  run "$ENGINE/bin/porthole" materialize "$APPS/thunderbird.conf" --apps-dir "$APPS"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  P="$APPS/Linux Thunderbird.app/Contents/Info.plist"
  [ "$(/usr/libexec/PlistBuddy -c 'Print :PortholeWebsites:0' "$P")" = zoom.us ]
  [ "$(/usr/libexec/PlistBuddy -c 'Print :PortholeWebsites:1' "$P")" = zoom.com ]
  ! /usr/libexec/PlistBuddy -c 'Print :PortholeWebsites:2' "$P" >/dev/null 2>&1 || false
}

@test "an app without websites declares none" {
  "$ENGINE/bin/porthole" materialize "$ENGINE/examples/thunderbird.conf" --apps-dir "$APPS" >/dev/null
  ! /usr/libexec/PlistBuddy -c 'Print :PortholeWebsites' "$APPS/Linux Thunderbird.app/Contents/Info.plist" >/dev/null 2>&1 || false
}

@test "a website with a scheme or a path is refused, naming the key" {
  for _w in https://zoom.us zoom.us/join localhost 'zoom.us<x>'; do
    rm -rf "$APPS/Linux Thunderbird.app"
    cp "$ENGINE/examples/thunderbird.conf" "$APPS/bad.conf"
    printf "WEBSITES='%s'\n" "$_w" >> "$APPS/bad.conf"
    run "$ENGINE/bin/porthole" materialize "$APPS/bad.conf" --apps-dir "$APPS"
    [ "$status" -ne 0 ] || { echo "accepted $_w: $output"; return 1; }
    [[ "$output" == *WEBSITES* ]] || { echo "$output"; return 1; }
  done
}

@test "badge opt-in reaches the native-first viewer through bundle metadata" {
  cp "$ENGINE/examples/thunderbird.conf" "$APPS/badge.conf"
  printf '\nBADGES=yes\n' >> "$APPS/badge.conf"
  "$ENGINE/bin/porthole" materialize "$APPS/badge.conf" --apps-dir "$APPS" >/dev/null
  [ "$(/usr/libexec/PlistBuddy -c 'Print :PortholeBadges' "$APPS/Linux Thunderbird.app/Contents/Info.plist")" = true ]
}

@test "badge opt-in stays disabled for presets that do not request it" {
  "$ENGINE/bin/porthole" materialize "$ENGINE/examples/thunderbird.conf" --apps-dir "$APPS" >/dev/null
  [ "$(/usr/libexec/PlistBuddy -c 'Print :PortholeBadges' "$APPS/Linux Thunderbird.app/Contents/Info.plist")" = false ]
}
