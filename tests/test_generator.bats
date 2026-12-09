#!/usr/bin/env bats
# platform: host-agnostic
# The generator must reproduce the checked-in examples, including uncommitted updates.
@test "generate-viewer thunderbird reproduces the example without drift" {
  cd "${BATS_TEST_DIRNAME}/.."
  [ -x bin/generate-viewer ] || skip "generator not built yet"
  local d
  d=$(mktemp -d "${TMPDIR:-/tmp}/phgen.XXXXXX")
  # Examples use :latest independently of the locally installed engine version.
  PORTHOLE_BASE_REF=ghcr.io/mavergreen/porthole-base:latest ./bin/generate-viewer examples/thunderbird.conf --out "$d" >/dev/null
  run sh -c 'diff -ru examples/thunderbird "$1/thunderbird" &&
    cmp examples/bin/thunderbird "$1/bin/thunderbird" &&
    cmp examples/thunderbird.container "$1/thunderbird.container"' _ "$d"
  rm -rf "$d"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "generate-viewer emits a resolved container spec (name/container/image/build-context)" {
  cd "${BATS_TEST_DIRNAME}/.."
  [ -x bin/generate-viewer ] || skip "generator not built yet"
  d="$(mktemp -d "${TMPDIR:-/tmp}/spec.XXXXXX")"; printf 'APP=Demo\nAPT_PKGS=demo-pkg\nUPDATE=float\nLIFECYCLE=ondemand\nDATADIR=/home/demo/.config/Demo\nUSER=demo\n' > "$d/demo.conf"
  ./bin/generate-viewer "$d/demo.conf" --out "$d" >/dev/null
  spec="$d/demo.container"
  [ -f "$spec" ] || { rm -rf "$d"; return 1; }
  grep -q "CONTAINER='demo-gui'" "$spec" || { cat "$spec"; rm -rf "$d"; return 1; }
  grep -q "IMAGE='mavericks-demo'" "$spec" || { rm -rf "$d"; return 1; }
  grep -q "BUILD_CONTEXT='demo'" "$spec" || { rm -rf "$d"; return 1; }
  rm -rf "$d"
}

@test "PTRACE=yes becomes CAPS SYS_PTRACE and EXTRA_VOLUMES flow into the spec" {
  cd "${BATS_TEST_DIRNAME}/.."
  [ -x bin/generate-viewer ] || skip "generator not built yet"
  d="$(mktemp -d "${TMPDIR:-/tmp}/caps.XXXXXX")"
  printf 'APP=Demo\nAPT_PKGS=demo-pkg\nUPDATE=float\nLIFECYCLE=stayup\nUSER=demo\nDATADIR=/home/demo/.config/Demo\nPTRACE=yes\nEXTRA_VOLUMES=demo-cli:/root/.config/demo\n' > "$d/demo.conf"
  ./bin/generate-viewer "$d/demo.conf" --out "$d" >/dev/null
  spec="$d/demo.container"
  grep -q "CAPS='SYS_PTRACE'" "$spec" || { cat "$spec"; rm -rf "$d"; return 1; }
  grep -q "EXTRA_VOLUMES='demo-cli:/root/.config/demo'" "$spec" || { rm -rf "$d"; return 1; }
  rm -rf "$d"
}

@test "generated launcher delegates container bring-up to porthole up (no inline docker run)" {
  cd "${BATS_TEST_DIRNAME}/.."
  grep -q 'porthole.*up' examples/bin/thunderbird || return 1
  grep -q 'thunderbird.container' examples/bin/thunderbird || return 1
  # the launcher must NOT build/run the container itself anymore -- Porthole's `up` is the creator
  ! grep -qE 'docker run -d --name|docker build -t' examples/bin/thunderbird || return 1
}

@test "generate-viewer defaults NAME to 'Linux <APP>' and emits the slug" {
  cd "${BATS_TEST_DIRNAME}/.."
  [ -x bin/generate-viewer ] || skip "generator not built yet"
  # :latest override so running with a dated VERSION present doesn't rewrite the committed examples.
  out="$(PORTHOLE_BASE_REF=ghcr.io/mavergreen/porthole-base:latest ./bin/generate-viewer examples/thunderbird.conf)"
  [[ "$out" == *'-DPORTHOLE_APP_NAME="Linux Thunderbird"'* ]] || return 1
  [[ "$out" == *'-DPORTHOLE_APP_SLUG="thunderbird"'* ]] || return 1
  grep -q 'Linux Thunderbird' examples/bin/thunderbird || return 1
}

@test "generate-viewer rejects UPDATE=pin when a package is unpinned" {
  cd "${BATS_TEST_DIRNAME}/.."
  [ -x bin/generate-viewer ] || skip "generator not built yet"
  d="$(mktemp -d "${TMPDIR:-/tmp}/porthole.XXXXXX")"; printf 'APP=Demo\nAPT_PKGS=demo-pkg\nUPDATE=pin\n' > "$d/demo.conf"
  run ./bin/generate-viewer "$d/demo.conf" --out "$d"
  rm -rf "$d"
  [ "$status" -ne 0 ] || return 1
  [[ "$output" == *"UPDATE=pin"* ]] || return 1
}

@test "generate-viewer rejects UPDATE=float when a package pins a =version" {
  cd "${BATS_TEST_DIRNAME}/.."
  [ -x bin/generate-viewer ] || skip "generator not built yet"
  d="$(mktemp -d "${TMPDIR:-/tmp}/porthole.XXXXXX")"; printf 'APP=Demo\nAPT_PKGS=demo-pkg=1.2.3\nUPDATE=float\n' > "$d/demo.conf"
  run ./bin/generate-viewer "$d/demo.conf" --out "$d"
  rm -rf "$d"
  [ "$status" -ne 0 ] || return 1
  [[ "$output" == *"UPDATE=float"* ]] || return 1
}

@test "generate-viewer accepts UPDATE=pin when every package is pinned" {
  cd "${BATS_TEST_DIRNAME}/.."
  [ -x bin/generate-viewer ] || skip "generator not built yet"
  d="$(mktemp -d "${TMPDIR:-/tmp}/porthole.XXXXXX")"; printf 'APP=Demo\nAPT_PKGS=%s\nUPDATE=pin\nLIFECYCLE=ondemand\n' 'a=1 b=2' > "$d/demo.conf"
  run ./bin/generate-viewer "$d/demo.conf" --out "$d"
  rm -rf "$d"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "generate-viewer rejects an unsupported PACKAGING backend" {
  cd "${BATS_TEST_DIRNAME}/.."
  [ -x bin/generate-viewer ] || skip "generator not built yet"
  d="$(mktemp -d "${TMPDIR:-/tmp}/porthole.XXXXXX")"; printf 'APP=Demo\nAPT_PKGS=demo-pkg\nPACKAGING=nix\n' > "$d/demo.conf"
  run ./bin/generate-viewer "$d/demo.conf" --out "$d"
  rm -rf "$d"
  [ "$status" -ne 0 ] || return 1
  [[ "$output" == *"PACKAGING"* ]] || return 1
}

@test "generated launchers detach the recovery watcher (closes stdin+fd3)" {
  cd "${BATS_TEST_DIRNAME}/.."
  grep -q 'nohup "$_root/bin/porthole-recover-watch" </dev/null >/dev/null 2>&1 3>&-' examples/bin/thunderbird || return 1
}

@test "generate-viewer requires an explicit UPDATE (no default)" {
  cd "${BATS_TEST_DIRNAME}/.."
  [ -x bin/generate-viewer ] || skip "generator not built yet"
  d="$(mktemp -d "${TMPDIR:-/tmp}/upd.XXXXXX")"; printf 'APP=Demo\nAPT_PKGS=demo-pkg\nLIFECYCLE=ondemand\n' > "$d/demo.conf"
  run ./bin/generate-viewer "$d/demo.conf" --out "$d"
  rm -rf "$d"
  [ "$status" -ne 0 ] || return 1
  [[ "$output" == *"UPDATE must be declared"* ]] || return 1
}

@test "generate-viewer requires an explicit LIFECYCLE (no default)" {
  cd "${BATS_TEST_DIRNAME}/.."
  [ -x bin/generate-viewer ] || skip "generator not built yet"
  d="$(mktemp -d "${TMPDIR:-/tmp}/lc.XXXXXX")"; printf 'APP=Demo\nAPT_PKGS=demo-pkg\nUPDATE=float\n' > "$d/demo.conf"
  run ./bin/generate-viewer "$d/demo.conf" --out "$d"
  rm -rf "$d"
  [ "$status" -ne 0 ] || return 1
  [[ "$output" == *"LIFECYCLE must be declared"* ]] || return 1
}

@test "generate-viewer rejects an invalid LIFECYCLE" {
  cd "${BATS_TEST_DIRNAME}/.."
  [ -x bin/generate-viewer ] || skip "generator not built yet"
  d="$(mktemp -d "${TMPDIR:-/tmp}/lci.XXXXXX")"; printf 'APP=Demo\nAPT_PKGS=demo-pkg\nUPDATE=float\nLIFECYCLE=forever\n' > "$d/demo.conf"
  run ./bin/generate-viewer "$d/demo.conf" --out "$d"
  rm -rf "$d"
  [ "$status" -ne 0 ] || return 1
  [[ "$output" == *"LIFECYCLE='forever' invalid"* ]] || return 1
}

@test "generate-viewer accepts a conf that declares both UPDATE and LIFECYCLE" {
  cd "${BATS_TEST_DIRNAME}/.."
  [ -x bin/generate-viewer ] || skip "generator not built yet"
  d="$(mktemp -d "${TMPDIR:-/tmp}/okc.XXXXXX")"; printf 'APP=Demo\nAPT_PKGS=demo-pkg\nUPDATE=float\nLIFECYCLE=ondemand\n' > "$d/demo.conf"
  run ./bin/generate-viewer "$d/demo.conf" --out "$d"
  rm -rf "$d"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "generate-viewer sanitizes an ENVPREFIX that would start with a digit (valid shell)" {
  cd "${BATS_TEST_DIRNAME}/.."
  [ -x bin/generate-viewer ] || skip "generator not built yet"
  # slug "1password" -> ENVPREFIX "1PASSWORD" -> ${1PASSWORD_*} is a shell "bad substitution" that
  # kills the launcher at line 1. It must be guarded to a valid name (_1PASSWORD).
  d="$(mktemp -d "${TMPDIR:-/tmp}/onep.XXXXXX")"; printf 'APP=1Test\nAPT_PKGS=x\nUPDATE=float\nLIFECYCLE=ondemand\n' > "$d/1test.conf"
  ./bin/generate-viewer "$d/1test.conf" --out "$d" >/dev/null
  sh -n "$d/bin/1test" || { echo "launcher is not valid sh"; rm -rf "$d"; return 1; }
  grep -q '${_1TEST_IMAGE' "$d/bin/1test" || { rm -rf "$d"; return 1; }
  rm -rf "$d"
}

@test "the shared base image has the pinned xpra runtime and NO vendor software" {
  cd "${BATS_TEST_DIRNAME}/.."
  df="base/Dockerfile"
  # The xpra pin lives in XPRA_VERSION (not duplicated per app, and no longer duplicated here): the
  # Dockerfile takes it as a build arg and pins the whole package set with it. Pinning only the
  # `xpra` meta-package is what broke the base-image job -- see tests/xpra_pin_test.sh.
  grep -q 'ARG XPRA_VERSION' "$df" || return 1
  grep -qF 'Package: xpra* python3-xpra' "$df" || return 1
  grep -qE '^[0-9]+\.[0-9]+(\.[0-9]+)?-r[0-9]+-[0-9]+$' XPRA_VERSION || return 1
  grep -q 'xvfb' "$df" || return 1
  # base is ours/OSS only -- no vendor app or vendor apt repo baked in (that's the whole point)
  ! grep -qiE 'signal|1password|helium|thunderbird|clion|jetbrains' "$df" || return 1
}

# The key is written where APT_REPO's signed-by says apt will look for it, whatever the slug is.
# (Linux Signal Desktop, 2026-09-24: slug signal-desktop -> the key went to
# signal-desktop-desktop-keyring.gpg, apt read signal-desktop-keyring.gpg, and the build failed.)
@test "generate-viewer writes the apt key to APT_REPO's signed-by path" {
  cd "${BATS_TEST_DIRNAME}/.."
  d="$(mktemp -d "${TMPDIR:-/tmp}/porthole.XXXXXX")"
  cat > "$d/vendor-app.conf" <<'CONF'
APP=Demo
APT_KEY_URL=https://example.com/key.asc
APT_REPO='deb [arch=amd64 signed-by=/usr/share/keyrings/somebody-keyring.gpg] https://example.com/apt stable main'
APT_PKGS=demo
UPDATE=float
LIFECYCLE=ondemand
CONF
  run ./bin/generate-viewer "$d/vendor-app.conf" --out "$d"
  df="$d/vendor-app/Dockerfile"; out="$output"
  grep -q 'gpg --dearmor -o /usr/share/keyrings/somebody-keyring.gpg' "$df"; ok=$?
  rm -rf "$d"
  [ "$status" -eq 0 ] || { echo "$out"; return 1; }
  [ "$ok" -eq 0 ]
}

@test "generate-viewer rejects a vendor APT_REPO that names no signed-by keyring" {
  cd "${BATS_TEST_DIRNAME}/.."
  d="$(mktemp -d "${TMPDIR:-/tmp}/porthole.XXXXXX")"
  printf "APP=Demo\nAPT_KEY_URL=https://example.com/key.asc\nAPT_REPO='deb https://example.com/apt stable main'\nAPT_PKGS=demo\nUPDATE=float\nLIFECYCLE=ondemand\n" > "$d/demo.conf"
  run ./bin/generate-viewer "$d/demo.conf" --out "$d"
  rm -rf "$d"
  [ "$status" -ne 0 ] || return 1
  [[ "$output" == *"signed-by"* ]] || return 1
}

conf_with() {  # a minimal valid conf plus LINE; sets $d and $C
  d="$(mktemp -d "${TMPDIR:-/tmp}/porthole.XXXXXX")"; C="$d/demo.conf"
  printf 'APP=Demo\nAPT_PKGS=demo-pkg\nUPDATE=float\nLIFECYCLE=ondemand\nDATADIR=/home/demo/.config/Demo\nUSER=demo\n%s\n' "$1" > "$C"
}

@test "generate-viewer rejects an ICON_GLOB with shell-active characters" {
  for g in '/usr/share/$(id).png' '/x/`id`.png' '/x/a b.png' '/x/"q".png' '/x/a;b.png'; do
    conf_with "ICON_GLOB='$g'"
    run ./bin/generate-viewer "$C" --out "$d"
    [ "$status" -ne 0 ] || { echo "accepted: $g"; return 1; }
    [[ "$output" == *ICON_GLOB* ]] || return 1
  done
}

@test "generate-viewer accepts a plain ICON_GLOB with wildcards and brackets" {
  conf_with "ICON_GLOB='/usr/share/icons/hicolor/[0-9]*x*/apps/signal-desktop?.png'"
  run ./bin/generate-viewer "$C" --out "$d"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "generate-viewer accepts a negated bracket in ICON_GLOB" {
  conf_with "ICON_GLOB='/usr/share/icons/hicolor/[!s]*/apps/demo.png'"
  run ./bin/generate-viewer "$C" --out "$d"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

# Each preset release names its version, so installing it changes the recipe and rebuilds the app with
# apt's newest package. The label sits right after FROM: a label further down would leave docker's cached
# apt layer in place, and the rebuild would install nothing new.
version_conf() {  # $1 = dir, $2 = APP_VERSION line or empty
  printf 'APP=Demo\nAPT_PKGS=demo-pkg\nUPDATE=float\nLIFECYCLE=ondemand\nDATADIR=/home/demo/.config/Demo\nUSER=demo\n%s' "$2" > "$1/demo.conf"
  ./bin/generate-viewer "$1/demo.conf" --out "$1" >/dev/null
}

@test "APP_VERSION becomes a label right after FROM, before the packages are installed" {
  cd "${BATS_TEST_DIRNAME}/.."
  d="$(mktemp -d "${TMPDIR:-/tmp}/ver.XXXXXX")"; version_conf "$d" 'APP_VERSION=1.2.3-mavericks.4
'
  df="$d/demo/Dockerfile"
  after_from=$(awk 'f { print; exit } /^FROM / { f = 1 }' "$df")
  [ "$after_from" = 'LABEL dev.mavergreen.porthole.app-version="1.2.3-mavericks.4"' ] || { cat "$df"; rm -rf "$d"; return 1; }
  [ "$(grep -n 'app-version' "$df" | cut -d: -f1)" -lt "$(grep -n 'apt-get' "$df" | head -1 | cut -d: -f1)" ] || { rm -rf "$d"; return 1; }
  rm -rf "$d"
}

@test "a conf without APP_VERSION renders no version label" {
  cd "${BATS_TEST_DIRNAME}/.."
  d="$(mktemp -d "${TMPDIR:-/tmp}/ver.XXXXXX")"; version_conf "$d" ''
  ! grep -q 'app-version' "$d/demo/Dockerfile" || { rm -rf "$d"; return 1; }
  rm -rf "$d"
}

@test "a new APP_VERSION is a new recipe" {
  cd "${BATS_TEST_DIRNAME}/.."
  fp() { sh -c 'PORTHOLE_LIB=1 PORTHOLE_SELF="$1"; . "$1"; recipe_fingerprint "$2"' _ "$PWD/bin/porthole" "$1"; }
  a="$(mktemp -d "${TMPDIR:-/tmp}/ver.XXXXXX")"; b="$(mktemp -d "${TMPDIR:-/tmp}/ver.XXXXXX")"
  version_conf "$a" 'APP_VERSION=1.0-mavericks.1
'; version_conf "$b" 'APP_VERSION=1.0-mavericks.2
'
  [ "$(fp "$a/demo")" != "$(fp "$b/demo")" ] || { rm -rf "$a" "$b"; return 1; }
  rm -rf "$a" "$b"
}

# The container's zone is the Mac's (PORTHOLE_TZ, set by porthole up), applied before the app starts:
# apps read it once, at start.
@test "the generated entrypoint sets the time zone before starting xpra and the app" {
  cd "${BATS_TEST_DIRNAME}/.."
  e=examples/thunderbird/start-thunderbird-gui.sh
  tz=$(grep -n 'zoneinfo/\$PORTHOLE_TZ" /etc/localtime' "$e" | head -1 | cut -d: -f1)
  xp=$(grep -n 'xpra start' "$e" | head -1 | cut -d: -f1)
  [ -n "$tz" ] && [ -n "$xp" ] && [ "$tz" -lt "$xp" ] || { echo "tz=$tz xpra=$xp"; return 1; }
}

# xpra's virtual screen is 8192x4096 with no DPI, so libXcursor's default size is its short side / 48
# (85 px): Signal drew 96 px cursors, one Mac point per pixel. Pin the X default to a normal size.
@test "the generated entrypoint gives the app a normal cursor size" {
  cd "${BATS_TEST_DIRNAME}/.."
  grep -q 'XCURSOR_SIZE=24' examples/thunderbird/start-thunderbird-gui.sh
}

# Xvfb starts its screensaver after 10 minutes without X input, and an app only gets X input while
# its window has the Mac's focus. 1Password locks on that screensaver ("ScreenSaverActivated"), so
# working in other Mac apps locked it every 10 minutes and dropped its SSH approvals.
@test "the generated entrypoint starts Xvfb with its screensaver off" {
  cd "${BATS_TEST_DIRNAME}/.."
  e=examples/thunderbird/start-thunderbird-gui.sh
  line="$(grep -E "^sed .*xvfb = Xvfb" "$e")"
  [ -n "$line" ]
  conf="$(mktemp "${TMPDIR:-/tmp}/phx11.XXXXXX")"
  printf '%s\n' 'xvfb = Xvfb -screen 0 8192x4096x24 +extension GLX \' '    -auth $XAUTHORITY' > "$conf"
  XPRA_X11_CONF="$conf" sh -c "$line"
  XPRA_X11_CONF="$conf" sh -c "$line"   # a container restart runs it again
  run head -1 "$conf"
  rm -f "$conf"
  [ "$output" = 'xvfb = Xvfb -s 0 -screen 0 8192x4096x24 +extension GLX \' ]
  # it runs before xpra starts
  s=$(grep -n -E "^sed .*xvfb = Xvfb" "$e" | cut -d: -f1)
  x=$(grep -n 'xpra start' "$e" | head -1 | cut -d: -f1)
  [ "$s" -lt "$x" ]
}

# The launcher's bridges run s6 inside the container, which only the base of the SAME Porthole
# version is sure to carry; an installed engine must never render FROM …:latest.
@test "an installed engine (with a VERSION) renders FROM the base of exactly that version" {
  e="$(mktemp -d "${TMPDIR:-/tmp}/phver.XXXXXX")"
  ( cd "${BATS_TEST_DIRNAME}/.." && cp -R bin templates build viewer XPRA_VERSION menu-daemon.py "$e/" ) 2>/dev/null || true
  [ -x "$e/bin/generate-viewer" ] || skip "generator not built yet"
  printf '20991231.1\n' > "$e/VERSION"
  out="$(mktemp -d "${TMPDIR:-/tmp}/phout.XXXXXX")"
  env -i PATH="$PATH" HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" \
    "$e/bin/generate-viewer" "${BATS_TEST_DIRNAME}/../examples/thunderbird.conf" --out "$out" >/dev/null
  df="$(find "$out" -name Dockerfile | head -1)"
  from="$(grep -m1 '^FROM ' "$df")"
  [ "$from" = "FROM ghcr.io/mavergreen/porthole-base:20991231.1" ] \
    || { echo "rendered: $from"; rm -rf "$e" "$out"; return 1; }
  rm -rf "$e" "$out"
}

@test "a camera app keeps WirePlumber running however slowly PipeWire starts" {
  cd "${BATS_TEST_DIRNAME}/.."
  [ -x bin/generate-viewer ] || skip "generator not built yet"
  d="$(mktemp -d "${TMPDIR:-/tmp}/wp.XXXXXX")"
  printf 'APP=Demo\nAPT_PKGS=demo-pkg\nUPDATE=float\nLIFECYCLE=ondemand\nDATADIR=/home/demo/.config/Demo\nUSER=demo\nCAMERA=yes\n' > "$d/demo.conf"
  ./bin/generate-viewer "$d/demo.conf" --out "$d" >/dev/null
  sed -n '/# porthole-keep-wireplumber {/,/# }/p' "$d/demo/demo-child.sh" > "$d/keep.sh"
  grep -q wireplumber "$d/keep.sh" || { cat "$d/demo/demo-child.sh"; rm -rf "$d"; return 1; }
  # A WirePlumber that, like the real one, exits when PipeWire isn't listening.
  mkdir "$d/fakebin" "$d/run"
  printf '#!/bin/sh\necho run >> "%s/runs"\n[ -S "$XDG_RUNTIME_DIR/pipewire-0" ] || exit 1\necho up >> "%s/runs"\necho $$ > "%s/wp.pid"\nexec sleep 30\n' "$d" "$d" "$d" > "$d/fakebin/wireplumber"
  chmod +x "$d/fakebin/wireplumber"
  # The first one dies on its own: PipeWire isn't up, so the keeper waits, then starts one that stays.
  XDG_RUNTIME_DIR="$d/run" PATH="$d/fakebin:$PATH" sh -c ". '$d/keep.sh'; echo \$! > '$d/keeper'"
  sleep 1
  [ ! -s "$d/runs" ] || { echo "started before PipeWire was up"; cat "$d/runs"; kill "$(cat "$d/keeper")"; rm -rf "$d"; return 1; }
  python3 -c "import socket,sys,time; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); time.sleep(20)" "$d/run/pipewire-0" &
  pw=$!
  sleep 2
  kill "$(cat "$d/wp.pid")"   # WirePlumber ends; the keeper starts it again
  sleep 2
  ups=$(grep -c up "$d/runs")
  kill "$(cat "$d/keeper")" "$(cat "$d/wp.pid")" "$pw" 2>/dev/null || true
  rm -rf "$d"
  [ "$ups" -ge 2 ] || { echo "ups=$ups"; return 1; }
}

a11y_gen() {  # a11y_gen EXTRA_CONF_LINES... ; sets $d, leaves the child/launcher under $d/demo
  d="$(mktemp -d "${TMPDIR:-/tmp}/a11y.XXXXXX")"
  printf 'APP=Demo\nAPT_PKGS=demo-pkg\nUPDATE=float\nLIFECYCLE=ondemand\nDATADIR=/home/demo/.config/Demo\nUSER=demo\nAPP_FLAGS=--no-sandbox\n' > "$d/demo.conf"
  for l in "$@"; do printf '%s\n' "$l" >> "$d/demo.conf"; done
  ./bin/generate-viewer "$d/demo.conf" --out "$d" >/dev/null
}

@test "an accessible preset starts the a11y bus once, the service and its bridge" {
  cd "${BATS_TEST_DIRNAME}/.."
  a11y_gen ACCESSIBILITY=yes
  c="$d/demo/demo-child.sh"
  [ "$(grep -c 'at-spi-bus-launcher' "$c")" -eq 1 ]
  grep -q 'IsEnabled' "$c"
  grep -q 'export GTK_MODULES=atk-bridge' "$c"
  grep -q 'QT_LINUX_ACCESSIBILITY_ALWAYS_ON=1' "$c"
  grep -q 'QT_ACCESSIBILITY=1' "$c"
  grep -q 'exec .*--no-sandbox --force-renderer-accessibility' "$c"
  grep -q 'porthole_a11y.py /run/user/1000/porthole-a11y.sock' "$c"
  # toolkit environment and bus come before the app starts
  [ "$(grep -n 'QT_ACCESSIBILITY=1' "$c" | cut -d: -f1)" -lt "$(grep -n '^exec ' "$c" | cut -d: -f1)" ]
  grep -rq 'demo-a11y.sock' "$d"
  grep -rq 'test -f /usr/local/lib/porthole_a11y.py' "$d"
  rm -rf "$d"
}

@test "ACCESSIBILITY=no leaves them out" {
  cd "${BATS_TEST_DIRNAME}/.."
  a11y_gen ACCESSIBILITY=no
  ! grep -rq 'porthole_a11y\|a11y.sock\|QT_ACCESSIBILITY\|force-renderer-accessibility\|at-spi-bus-launcher' "$d" || false
  rm -rf "$d"
}

@test "accessibility preset gets the structure volume" {
  cd "${BATS_TEST_DIRNAME}/.."
  a11y_gen ACCESSIBILITY=yes
  grep -q "^EXTRA_VOLUMES='demo-a11y:/var/lib/porthole-a11y'" "$d/demo.container"
  grep -q -- '--structure /var/lib/porthole-a11y/structure.json' "$d/demo/demo-child.sh"
  rm -rf "$d"
}

@test "an install's priming run starts the service in prime mode, and ends the app after it" {
  cd "${BATS_TEST_DIRNAME}/.."
  a11y_gen ACCESSIBILITY=yes
  c="$d/demo/demo-child.sh"
  # The service's start, then the app (a sleep, exec'd as child.sh does), with python3 standing in
  # for the service: it prints its arguments and exits, as a priming run does once it has saved.
  sed -n '/^if \[ -f \/usr\/local\/lib\/porthole_a11y.py \]/,/^fi$/p' "$c" | sed 's|\[ -f /usr/local/lib/porthole_a11y.py \]|true|' > "$d/start.sh"
  mkdir -p "$d/bin"; printf '#!/bin/sh\necho "$*"\n' > "$d/bin/python3"; chmod +x "$d/bin/python3"
  # Not priming: the app runs its course though the service has gone.
  rc=0; PATH="$d/bin:$PATH" XDG_RUNTIME_DIR="$d" sh -c '. "$1/start.sh"; exec sleep 2' _ "$d" || rc=$?
  plain=$(cat "$d/porthole-a11y.log")
  # Priming: the app is ended once the service is done (and a moment given to read the marker).
  t0=$(date +%s); prc=0
  PORTHOLE_A11Y_PRIME=1 PORTHOLE_A11Y_PRIME_GRACE=0 PATH="$d/bin:$PATH" XDG_RUNTIME_DIR="$d" \
    sh -c '. "$1/start.sh"; exec sleep 30' _ "$d" || prc=$?
  took=$(( $(date +%s) - t0 ))
  primed=$(cat "$d/porthole-a11y.log")
  grace=$(grep -c 'PORTHOLE_A11Y_PRIME_GRACE:-10' "$c" || true)
  rm -rf "$d"
  [ "$rc" -eq 0 ] || { echo "plain rc=$rc"; return 1; }
  [[ "$plain" == *'--structure /var/lib/porthole-a11y/structure.json' ]] || { echo "$plain"; return 1; }
  [[ "$plain" != *--prime* ]] || { echo "$plain"; return 1; }
  [[ "$primed" == *'--structure /var/lib/porthole-a11y/structure.json --prime' ]] || { echo "$primed"; return 1; }
  [ "$prc" -ne 0 ] && [ "$took" -lt 20 ] || { echo "prime rc=$prc took=$took"; return 1; }
  [ "$grace" -eq 1 ]
}

@test "a priming run's app that ignores TERM is still ended" {
  cd "${BATS_TEST_DIRNAME}/.."
  a11y_gen ACCESSIBILITY=yes
  c="$d/demo/demo-child.sh"
  sed -n '/^if \[ -f \/usr\/local\/lib\/porthole_a11y.py \]/,/^fi$/p' "$c" | sed 's|\[ -f /usr/local/lib/porthole_a11y.py \]|true|' > "$d/start.sh"
  mkdir -p "$d/bin"; printf '#!/bin/sh\necho "$*"\n' > "$d/bin/python3"; chmod +x "$d/bin/python3"
  t0=$(date +%s); prc=0
  PORTHOLE_A11Y_PRIME=1 PORTHOLE_A11Y_PRIME_GRACE=0 PORTHOLE_A11Y_PRIME_KILL=1 PATH="$d/bin:$PATH" XDG_RUNTIME_DIR="$d" \
    sh -c '. "$1/start.sh"; trap "" TERM; exec sleep 30' _ "$d" || prc=$?
  took=$(( $(date +%s) - t0 ))
  rm -rf "$d"
  [ "$prc" -ne 0 ] && [ "$took" -lt 20 ] || { echo "prime rc=$prc took=$took"; return 1; }
}

@test "the service is told where the structure is in one place" {
  cd "${BATS_TEST_DIRNAME}/.."
  a11y_gen ACCESSIBILITY=yes
  n=$(grep -c 'structure.json' "$d/demo/demo-child.sh")
  rm -rf "$d"
  [ "$n" -eq 1 ] || { echo "$n places"; return 1; }
}

@test "the structure volume is appended to the preset's own extra volumes" {
  cd "${BATS_TEST_DIRNAME}/.."
  a11y_gen ACCESSIBILITY=yes EXTRA_VOLUMES=demo-cli:/cfg
  grep -q "^EXTRA_VOLUMES='demo-cli:/cfg demo-a11y:/var/lib/porthole-a11y'" "$d/demo.container"
  rm -rf "$d"
}

@test "non-accessibility preset gets no structure volume" {
  cd "${BATS_TEST_DIRNAME}/.."
  a11y_gen EXTRA_VOLUMES=demo-cli:/cfg
  grep -q "^EXTRA_VOLUMES='demo-cli:/cfg'" "$d/demo.container"
  ! grep -rq '/var/lib/porthole-a11y\|structure\.json' "$d" || false
  rm -rf "$d"
}

@test "ACCESSIBILITY=maybe is refused" {
  cd "${BATS_TEST_DIRNAME}/.."
  d="$(mktemp -d "${TMPDIR:-/tmp}/a11y.XXXXXX")"
  printf 'APP=Demo\nAPT_PKGS=demo-pkg\nUPDATE=float\nLIFECYCLE=ondemand\nDATADIR=/x\nUSER=demo\nACCESSIBILITY=maybe\n' > "$d/demo.conf"
  run ./bin/generate-viewer "$d/demo.conf" --out "$d"
  rm -rf "$d"
  [ "$status" -ne 0 ]
  [[ "$output" == *"ACCESSIBILITY must be yes or no"* ]] || false
}

@test "an accessible menu-producer preset starts the bus once" {
  cd "${BATS_TEST_DIRNAME}/.."
  a11y_gen ACCESSIBILITY=yes MENU_PRODUCER=yes
  [ "$(grep -c 'at-spi-bus-launcher' "$d/demo/demo-child.sh")" -eq 1 ]
  grep -q 'porthole-menu-daemon.py' "$d/demo/demo-child.sh"
  rm -rf "$d"
}

@test "a preset with neither MENU_PRODUCER nor ACCESSIBILITY gets no a11y bus, toolkit settings or bridge" {
  cd "${BATS_TEST_DIRNAME}/.."
  a11y_gen
  ! grep -rq 'at-spi-bus-launcher\|QT_ACCESSIBILITY\|porthole_a11y.py\|a11y.sock' "$d" || false
  rm -rf "$d"
}
