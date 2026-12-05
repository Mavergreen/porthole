#!/usr/bin/env bats
# platform: host-agnostic -- the device boundary is the Docker client
bats_require_minimum_version 1.5.0
setup() {
  W=$(mktemp -d "${TMPDIR:-/tmp}/pbadge.XXXXXX")
  export STATE="$W/state" PORTHOLE_APPS_DIRS="$W/apps" DOCKER_HOST=tcp://192.0.2.1:2376
  mkdir -p "$STATE" "$W/bin" "$PORTHOLE_APPS_DIRS/Linux Demo.app/Contents/Resources"
  cat > "$PORTHOLE_APPS_DIRS/Linux Demo.app/Contents/Resources/demo.container" <<'SPEC'
NAME='Linux Demo'
CONTAINER='demo-gui'
APP_USER='demo'
APP_HOME='/home/demo'
SPEC
  cat > "$W/bin/docker" <<'STUB'
#!/bin/sh
printf '%s\n' "$1" >> "$STATE/commands"
case $1 in
  inspect)
    [ ! -f "$STATE/unreachable" ] || { echo 'error during connect: timeout' >&2; exit 1; }
    [ -f "$STATE/running" ] && echo true || echo false ;;
  exec)
    printf '[%s]' "$@" > "$STATE/argv"
    [ ! -f "$STATE/missing" ] || { echo 'python3: cannot open helper' >&2; exit 2; }
    [ ! -f "$STATE/fail" ] || { echo 'desktop state service unavailable' >&2; exit 23; }
    cat > "$STATE/stdin"
    printf '%s\n' '{"known":true,"count":7,"visible":true}' ;;
  *) echo 'MUST NOT START ANYTHING' >&2; exit 99 ;;
esac
STUB
  chmod +x "$W/bin/docker"
  export PATH="$W/bin:$PATH"
  TOOL="$BATS_TEST_DIRNAME/../bin/porthole-badge-watch"
}
teardown() { rm -rf "$W"; }

@test "badge watcher rejects malformed arguments before app lookup or Docker" {
  for args in '' 'demo extra' '../demo' 'demo;id'; do
    run "$TOOL" $args
    [ "$status" -eq 2 ]
    [[ "$output" == *usage:* ]] || false
  done
  [ ! -e "$STATE/commands" ]
}

@test "badge watcher never starts a stopped app or an unreachable VM" {
  run "$TOOL" demo
  [ "$status" -eq 1 ]
  [[ "$output" == *"isn't running"* ]] || false
  [ "$(cat "$STATE/commands")" = inspect ]
  : > "$STATE/commands"; touch "$STATE/unreachable"
  run "$TOOL" demo
  [ "$status" -eq 1 ]
  [[ "$output" == *"Docker VM isn't answering"* ]] || false
  [ "$(cat "$STATE/commands")" = inspect ]
}

@test "badge watcher reports a missing installed app without Docker" {
  run "$TOOL" unknown
  [ "$status" -eq 1 ]
  [[ "$output" == *"no installed app"* ]] || false
  [ ! -e "$STATE/commands" ]
}

@test "badge watcher preserves stdin and emits helper JSON as the app user" {
  touch "$STATE/running"
  run sh -c 'printf keepalive | "$1" demo' _ "$TOOL"
  [ "$status" -eq 0 ]
  [ "$output" = '{"known":true,"count":7,"visible":true}' ]
  [ "$(cat "$STATE/stdin")" = keepalive ]
  [ "$(cat "$STATE/argv")" = '[exec][-i][-u][demo][-e][HOME=/home/demo][-e][XDG_RUNTIME_DIR=/run/user/1000][demo-gui][python3][/usr/local/bin/porthole-desktop-state][watch]' ]
}

@test "badge watcher preserves helper failure status and stderr" {
  touch "$STATE/running" "$STATE/fail"
  run "$TOOL" demo
  [ "$status" -eq 23 ]
  [[ "$output" == *'desktop state service unavailable'* ]] || false
}
