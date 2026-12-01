#!/usr/bin/env bats
# platform: host-agnostic
bats_require_minimum_version 1.5.0
setup() {
  W=$(mktemp -d "${TMPDIR:-/tmp}/pscreen.XXXXXX"); export STATE="$W/state"; mkdir -p "$STATE" "$W/bin"
  export PORTHOLE_APPS_DIRS="$W/apps" DOCKER_HOST=tcp://192.0.2.1:2376
  mkdir -p "$PORTHOLE_APPS_DIRS/Linux Demo.app/Contents/Resources"
  cat > "$PORTHOLE_APPS_DIRS/Linux Demo.app/Contents/Resources/demo.container" <<'EOF'
NAME='Linux Demo'
CONTAINER='demo-gui'
APP_USER='demo'
APP_HOME='/home/demo'
EOF
  cat > "$W/bin/docker" <<'EOF'
#!/bin/sh
printf '%s\n' "$1" >> "$STATE/commands"
case $1 in
  inspect)
    [ ! -f "$STATE/unreachable" ] || { echo 'error during connect: timeout' >&2; exit 1; }
    [ -f "$STATE/running" ] && echo true || echo false ;;
  exec)
    printf '[%s]' "$@" > "$STATE/argv"
    [ ! -f "$STATE/missing" ] || exit 127
    [ ! -f "$STATE/fail" ] || { echo 'X authority failed' >&2; exit 23; }
    ;;
  *) echo 'MUST NOT START ANYTHING' >&2; exit 99 ;;
esac
EOF
  chmod +x "$W/bin/docker"
  export PATH="$W/bin:$PATH"
  TOOL="$BATS_TEST_DIRNAME/../bin/porthole-screen-state"
}
teardown() { rm -rf "$W"; }

@test "malformed state arguments fail before Docker or app lookup" {
  for args in '' 'demo' 'demo bogus' 'demo active extra' '../demo active'; do
    run "$TOOL" $args
    [ "$status" -eq 2 ]
    [[ "$output" == *usage:* ]] || false
  done
  [ ! -e "$STATE/commands" ]
}

@test "stopped app is reported and never started" {
  run "$TOOL" demo active
  [ "$status" -eq 1 ]
  [[ "$output" == *"isn't running"* ]] || false
  [ "$(cat "$STATE/commands")" = inspect ]
}

@test "missing app is reported without touching Docker" {
  run "$TOOL" unknown active
  [ "$status" -ne 0 ]
  [[ "$output" == *"no installed app"* ]] || false
  [ ! -e "$STATE/commands" ]
}

@test "unreachable Docker is reported without starting the VM" {
  touch "$STATE/unreachable"
  run "$TOOL" demo active
  [ "$status" -eq 1 ]
  [[ "$output" == *"Docker VM isn't answering"* ]] || false
  [ "$(cat "$STATE/commands")" = inspect ]
}

@test "both states reach the helper as the app user with X authority environment" {
  touch "$STATE/running"
  for state in active inactive; do
    run "$TOOL" demo "$state"
    [ "$status" -eq 0 ]
    [ "$(cat "$STATE/argv")" = "[exec][-u][demo][-e][HOME=/home/demo][-e][DISPLAY=:100][-e][XDG_RUNTIME_DIR=/run/user/1000][demo-gui][porthole-x-screen-state][$state]" ]
  done
  [ "$(cat "$STATE/commands")" = "$(printf 'inspect\nexec\ninspect\nexec')" ]
}

@test "old image missing the helper names the required image refresh" {
  touch "$STATE/running" "$STATE/missing"
  run -127 "$TOOL" demo active
  [ "$status" -eq 127 ]
  [[ "$output" == *"rebuild"* ]] || false
}

@test "helper failures preserve status and diagnostic" {
  touch "$STATE/running" "$STATE/fail"
  run "$TOOL" demo active
  [ "$status" -eq 23 ]
  [[ "$output" == *'X authority failed'* ]] || false
}
