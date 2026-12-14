#!/usr/bin/env bats
# platform: host-agnostic
# `porthole check-a11y <app>`, observing: finds the app's spec and viewer, has the reader set observe,
# waits until the window has drawn and stopped changing (`settle`, polled; the app's container must run
# the accessibility service), dump, set observe again (the log then holds none of the dump's own questions), read the log and set
# off, then has the app's container check what it read. Whatever ends it, check mode goes back off.
# With --record DIR it also reads the window's records before off and has the container scramble them
# into a fixture per window there. With --walk it reads the viewer's stats, says it is taking the
# screen, waits 5 s and has the reader walk the app with VoiceOver, before the log is read.

load test_helper

REPO="$BATS_TEST_DIRNAME/.."

setup() {
  _td=${TMPDIR:-/tmp}
  WORK="$(mktemp -d "${_td%/}/check-a11y.XXXXXX")"
  export STUB_DIR="$WORK/stub" STUB_LOG="$WORK/stub/log"
  mkdir -p "$STUB_DIR" "$WORK/bin"; : > "$STUB_LOG"
  APPS="$WORK/Applications"; export BUNDLE; BUNDLE="$APPS/Linux Demo.app"
  mkdir -p "$BUNDLE/Contents/Resources/bin" "$BUNDLE/Contents/MacOS"
  cat > "$BUNDLE/Contents/Resources/demo.container" <<'SPEC'
NAME='Linux Demo'
SLUG='demo'
CONTAINER='demo-gui'
IMAGE='mavericks-demo'
VOLUME='demo-gui-data'
SPEC
  cp "$BATS_TEST_DIRNAME/stubs/porthole-a11y-reader" "$BUNDLE/Contents/MacOS/porthole-a11y-reader"
  cat > "$BUNDLE/Contents/Resources/bin/demo" <<'LAUNCHER'
#!/bin/sh
_pass() { :; }; _pass PORTHOLE_CONTAINER="${DEMO_CONTAINER:-}" PORTHOLE_VOLUME="${DEMO_VOLUME:-}"  # as the real launcher passes them to `porthole up`
printf 'launcher DEMO_CONTAINER=%s DEMO_VOLUME=%s DEMO_NETWORK=%s PORTHOLE_A11Y_SOCK=%s PORTHOLE_CHECK_LABEL=%s\n' \
  "${DEMO_CONTAINER:-}" "${DEMO_VOLUME:-}" "${DEMO_NETWORK:-}" "${PORTHOLE_A11Y_SOCK:-}" "${PORTHOLE_CHECK_LABEL:-}" >> "$STUB_LOG"
[ -f "$STUB_DIR/launcher-fails" ] && { echo "launch failed" >&2; exit 1; }
# `porthole up`, in the foreground as the real launcher runs it; hanging, it makes the container late.
if [ -f "$STUB_DIR/up-hangs" ]; then
  sh -c 'echo $$ > "$STUB_DIR/up-pid"; /bin/sleep 8; : > "$STUB_DIR/running.$1"' up "$DEMO_CONTAINER"
fi
[ -n "${DEMO_CONTAINER:-}" ] && : > "$STUB_DIR/running.${DEMO_CONTAINER}"
# The instance's own sockets, where the real launcher puts them.
_sd="${TMPDIR%/}/ph-$(printf '%s' "$DEMO_CONTAINER" | cksum | cut -d' ' -f1)"
mkdir -p "$_sd" && : > "$_sd/demo-xpra.sock"
if [ -n "${DEMO_VOLUME:-}" ]; then
  printf '%s\n' "${DEMO_VOLUME}" > "$STUB_DIR/seen-volume"
  : > "$STUB_DIR/vol.${DEMO_VOLUME}"
fi
_td=${TMPDIR:-/tmp}
exec "$BUNDLE/Contents/MacOS/Porthole" "${_td%/}/${DEMO_CONTAINER:-demo-gui}-xpra.sock"
LAUNCHER
  cat > "$BUNDLE/Contents/MacOS/Porthole" <<'VIEWER'
#!/bin/sh
printf 'viewer %s\n' "$*" >> "$STUB_LOG"
echo $$ > "$STUB_DIR/throwaway-viewer.pid"
trap ': > "$STUB_DIR/throwaway-viewer-quit"; exit 0' TERM
while :; do /bin/sleep 0.1; done
VIEWER
  chmod 755 "$BUNDLE/Contents/Resources/bin/demo" "$BUNDLE/Contents/MacOS/Porthole"
  SPEC="$BUNDLE/Contents/Resources/demo.container"
  cat > "$WORK/bin/docker" <<'SH'
#!/bin/sh
printf 'docker %s\n' "$*" >> "$STUB_LOG"
case "$*" in
  "info") exit 0 ;;
  "inspect -f {{.State.Running}} demo-gui"|"container inspect -f {{.State.Running}} demo-gui")
    [ -f "$STUB_DIR/stopped" ] && echo false || echo true ;;
  "inspect -f {{.State.Running}} demo-gui-check"|"container inspect -f {{.State.Running}} demo-gui-check")
    [ -f "$STUB_DIR/running.demo-gui-check" ] && echo true || echo false ;;
  "volume inspect demo-gui-data")
    [ -f "$STUB_DIR/no-data-vol" ] && exit 1; exit 0 ;;
  "volume create "*)
    eval "_v=\${$#}"
    : > "$STUB_DIR/vol.$_v"
    _lbl=""
    while [ $# -gt 1 ]; do
      case "$1" in --label) _lbl="$_lbl $2"; shift 2 ;; *) shift ;; esac
    done
    printf '%s%s\n' "$_v" "$_lbl" >> "$STUB_DIR/volumes" ;;
  "volume rm "*)
    eval "_v=\${$#}"
    # A volume a container still has (the copy's, running) can't be removed.
    for _r in "$STUB_DIR"/running.*-copy; do [ -f "$_r" ] && { echo "volume is in use" >&2; exit 1; }; done
    rm -f "$STUB_DIR/vol.$_v"
    if [ -f "$STUB_DIR/volumes" ]; then
      grep -v "^$_v " "$STUB_DIR/volumes" > "$STUB_DIR/volumes.t" 2>/dev/null || true
      mv "$STUB_DIR/volumes.t" "$STUB_DIR/volumes"
    fi ;;
  "volume ls "*)
    if [ -f "$STUB_DIR/volumes" ]; then
      case "$*" in
        *porthole.check=1*) grep 'porthole\.check=1' "$STUB_DIR/volumes" | awk '{print $1}' ;;
        *porthole.slug=*)
          _args="$*"
          _s=${_args##*porthole.slug=}
          _s=${_s%% *}
          grep "porthole\\.slug=$_s" "$STUB_DIR/volumes" | awk '{print $1}' ;;
      esac
    fi ;;
  "ps "*) : ;;
  "rm -f "*)
    eval "_c=\${$#}"
    rm -f "$STUB_DIR/running.$_c" ;;
  "run --rm "*--entrypoint\ cp*)
    # Hanging, the copy's container runs on whatever happens to the client, which ignores TERM.
    if [ -f "$STUB_DIR/copy-hangs" ]; then
      _n=anonymous-copy; _p=
      for _a in "$@"; do [ "$_p" = --name ] && _n=$_a; _p=$_a; done
      : > "$STUB_DIR/running.$_n"
      trap '' TERM; echo $$ > "$STUB_DIR/copy-pid"; exec /bin/sleep 600
    fi
    [ -f "$STUB_DIR/copy-fails" ] && exit 1
    exit 0 ;;
  *"python3 /usr/local/lib/porthole_a11y_check.py --protocol")
    [ -f "$STUB_DIR/old-image" ] && exit 1   # no module in the image
    [ -f "$STUB_DIR/no-protocol" ] && { echo "usage: porthole_a11y_check.py" >&2; exit 2; }
    [ -f "$STUB_DIR/other-protocol" ] && { echo 99; exit 0; }
    echo 3 ;;
  *"test -S /run/user/1000/porthole-a11y.sock") [ -f "$STUB_DIR/no-a11y-service" ] && exit 1; exit 0 ;;
  *"porthole_a11y_check.py --scramble")
    # Dying before it reads anything: the reader then can't write the records.
    [ -f "$STUB_DIR/scramble-dies" ] && { echo "python3: can't open file" >&2; exit 2; }
    cat > "$STUB_DIR/raw"
    # As the real one: nothing to read is bad records.
    [ -s "$STUB_DIR/raw" ] || { echo "bad records" >&2; exit 2; }
    [ -f "$STUB_DIR/scramble-slow" ] && { /bin/sleep 1; echo "scramble done" >> "$STUB_LOG"; }
    # The raw records hold names and text: none may sit in a file of the run's while they're scrambled.
    find "$TMPDIR" -path '*porthole-check.*' -type f -exec grep -l 'Secret Name' {} + >> "$STUB_DIR/raw-on-disk" 2>/dev/null
    [ -f "$STUB_DIR/old-scramble" ] && { echo "usage: porthole_a11y_check.py" >&2; exit 2; }
    echo '{"records":[{"label":"xxx","ref":":1.1/node/0"}],"window":{"size":[800,600]}}'
    echo '{"records":[{"label":"xx","ref":":1.1/node/0"}],"window":{"size":[10,10]}}' ;;
  "exec -i "*" python3 /usr/local/lib/porthole_a11y_check.py"*)
    cat > "$STUB_DIR/merged"; echo "the report"; exit "$(cat "$STUB_DIR/report-exit" 2>/dev/null || echo 0)" ;;
esac
SH
  # pgrep over a fake process table, "pid argv" a line: the viewer first, its launcher its child
  # (how a double-click runs), after another app's viewer. $STUB_DIR/direct makes it the launcher's
  # own exec of the viewer instead.
  cat > "$WORK/bin/pgrep" <<'SH'
#!/bin/sh
printf 'pgrep %s\n' "$*" >> "$STUB_LOG"
[ -f "$STUB_DIR/no-viewer" ] && exit 1
{
  echo "1111 /Applications/Linux Other.app/Contents/MacOS/Porthole --launch /Applications/Linux Other.app/Contents/Resources/bin/other"
  if [ -f "$STUB_DIR/direct" ]; then
    echo "4242 $BUNDLE/Contents/MacOS/Porthole /tmp/demo-xpra.sock"
  else
    echo "4242 $BUNDLE/Contents/MacOS/Porthole --launch $BUNDLE/Contents/Resources/bin/demo"
    echo "4243 /bin/sh $BUNDLE/Contents/Resources/bin/demo"
  fi
} | while read -r pid args; do
  printf '%s\n' "$args" | grep -Eq -- "$2" && echo "$pid"
done
exit 0
SH
  chmod 755 "$WORK/bin/docker" "$WORK/bin/pgrep"
  export PATH="$WORK/bin:$PATH" DOCKER_HOST=tcp://192.0.2.1:2376 PORTHOLE_APPS_DIRS="$APPS" TMPDIR="$WORK"
  export PORTHOLE_CHECK_SETTLE_EVERY=0   # the settle polls' 3 s, not waited here
  PORTHOLE="$REPO/bin/porthole"
}
teardown() {
  for _f in up-pid copy-pid; do [ -f "$STUB_DIR/$_f" ] && kill -KILL "$(cat "$STUB_DIR/$_f")" 2>/dev/null; done
  rm -rf "$WORK"
}

readerlog() { grep '^reader ' "$STUB_LOG" | sed 's/ --pid 4242//'; }

@test "an app that isn't running is said so and nothing is asked" {
  : > "$STUB_DIR/stopped"
  run "$PORTHOLE" check-a11y demo
  [ "$status" -eq 2 ] || false
  [ "$output" = "Linux Demo isn't running; open it first." ] || false
  ! grep -q '^reader ' "$STUB_LOG" || false
  ! grep -q '^pgrep ' "$STUB_LOG" || false
}

@test "an app nobody installed is said so" {
  run "$PORTHOLE" check-a11y nonesuch
  [ "$status" -eq 2 ] || false
  [[ "$output" == *"no installed app or container spec for 'nonesuch'"* ]] || false
}

@test "a viewer not found is said so" {
  : > "$STUB_DIR/no-viewer"
  run "$PORTHOLE" check-a11y demo
  [ "$status" -eq 2 ] || false
  [ "$output" = "Linux Demo's viewer isn't running; open it first." ] || false
  grep -qF 'pgrep -f ^/' "$STUB_LOG" || false
  ! grep -q '^reader ' "$STUB_LOG" || false
}

@test "the viewer is found when the app was opened as a double-click does (viewer first, launcher its child)" {
  run "$PORTHOLE" check-a11y demo
  [ "$status" -eq 0 ] || false
  [ "$(readerlog | head -1)" = "reader mode observe" ] || false
  grep -q '^reader mode --pid 4242 observe$' "$STUB_LOG" || false
}

@test "the viewer is found when its launcher ran it directly with the socket" {
  : > "$STUB_DIR/direct"
  run "$PORTHOLE" check-a11y demo
  [ "$status" -eq 0 ] || false
  grep -q '^reader mode --pid 4242 observe$' "$STUB_LOG" || false
}

@test "an old image is told to rebuild, before any dump" {
  : > "$STUB_DIR/old-image"
  run "$PORTHOLE" check-a11y demo
  [ "$status" -eq 2 ] || false
  [ "$output" = "Linux Demo's image predates this Porthole's accessibility check; rebuild it with: porthole up --rebuild $SPEC" ] || false
  ! grep -q '^reader ' "$STUB_LOG" || false
}

@test "an image whose check module doesn't know --protocol is told to rebuild, before any dump" {
  : > "$STUB_DIR/no-protocol"
  run "$PORTHOLE" check-a11y demo
  [ "$status" -eq 2 ] || false
  [ "$output" = "Linux Demo's image predates this Porthole's accessibility check; rebuild it with: porthole up --rebuild $SPEC" ] || false
  ! grep -q '^reader ' "$STUB_LOG" || false
}

@test "an image speaking another protocol is told to rebuild, before any dump" {
  : > "$STUB_DIR/other-protocol"
  run "$PORTHOLE" check-a11y demo
  [ "$status" -eq 2 ] || false
  [ "$output" = "Linux Demo's image predates this Porthole's accessibility check; rebuild it with: porthole up --rebuild $SPEC" ] || false
  ! grep -q '^reader ' "$STUB_LOG" || false
}

@test "an image speaking the same protocol is checked" {
  run "$PORTHOLE" check-a11y demo
  [ "$status" -eq 0 ] || false
  grep -q '^docker exec demo-gui python3 /usr/local/lib/porthole_a11y_check.py --protocol$' "$STUB_LOG" || false
}

@test "--act with an image speaking another protocol is told to rebuild and leaves nothing" {
  : > "$STUB_DIR/other-protocol"
  run "$PORTHOLE" check-a11y --act=empty demo
  [ "$status" -eq 2 ] || false
  [[ "$output" == *"Linux Demo's image predates this Porthole's accessibility check; rebuild it with: porthole up --rebuild $SPEC"* ]] || false
  ! grep -q '^reader dump' "$STUB_LOG" || false
  grep -q "^docker rm -f demo-gui-check\$" "$STUB_LOG" || false
}

@test "the app may be named by its name, in any case, or by its spec" {
  run "$PORTHOLE" check-a11y "linux DEMO"
  [ "$status" -eq 0 ] || false
  run "$PORTHOLE" check-a11y "$SPEC"
  [ "$status" -eq 0 ] || false
}

@test "a file in the current directory named like the app is never sourced; the installed app is checked" {
  mkdir "$WORK/here"
  printf ': > "%s"\n' "$STUB_DIR/sourced" > "$WORK/here/demo"
  run sh -c 'cd "$1" && exec "$2" check-a11y demo' _ "$WORK/here" "$PORTHOLE"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ ! -e "$STUB_DIR/sourced" ] || { echo "sourced ./demo"; return 1; }
  [[ "$output" == *"the report"* ]] || false
  # A relative path is still taken as a spec.
  run sh -c 'cd "$1" && exec "$2" check-a11y "Linux Demo.app/Contents/Resources/demo.container"' _ "$APPS" "$PORTHOLE"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "an installed spec that won't source is skipped, and the search goes on" {
  mkdir -p "$APPS/Linux Broken.app/Contents/Resources"
  printf "NAME='Linux Broken'\nSLUG=\"\$NO_SUCH_VARIABLE\"\n" > "$APPS/Linux Broken.app/Contents/Resources/broken.container"
  run "$PORTHOLE" check-a11y demo
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"the report"* ]] || false
}

@test "observe sets observe, dumps, sets observe, reads the log, sets off, and reports" {
  run "$PORTHOLE" check-a11y demo
  [ "$status" -eq 0 ] || false
  [ "$output" = "the report" ] || false
  [ "$(readerlog)" = "reader mode observe
reader settle
reader settle
reader dump
reader mode observe
reader log
reader mode off" ] || false
  # the check ran after check mode went off
  [ "$(grep -n ' off$' "$STUB_LOG" | cut -d: -f1)" -lt "$(grep -n 'python3 .*--from-reader' "$STUB_LOG" | cut -d: -f1)" ] || false
  grep -q 'docker exec -i demo-gui python3 /usr/local/lib/porthole_a11y_check.py --from-reader$' "$STUB_LOG" || false
  [ "$(tr -d "\n" < "$STUB_DIR/merged")" = '{"meta":{},"dump":{"windows":[{"title_present":true,"outside":null,"inside":null,"linux":null,"partial":false}]},"log":{"log":[],"stats":{"refused":0}}}' ] || false
}

@test "--json is passed to the check" {
  run "$PORTHOLE" check-a11y --json demo
  [ "$status" -eq 0 ] || false
  grep -q 'porthole_a11y_check.py --from-reader --json$' "$STUB_LOG" || false
}

@test "the report's exit status passes through" {
  echo 1 > "$STUB_DIR/report-exit"
  run "$PORTHOLE" check-a11y demo
  [ "$status" -eq 1 ] || false
  echo 2 > "$STUB_DIR/report-exit"
  run "$PORTHOLE" check-a11y demo
  [ "$status" -eq 2 ] || false
}

@test "a terminal not allowed to use accessibility exits 3 with what the reader said, nothing set" {
  echo 3 > "$STUB_DIR/reader-exit.mode"
  run "$PORTHOLE" check-a11y demo
  [ "$status" -eq 3 ] || false
  [[ "$output" == *"allow Terminal in System Preferences"* ]] || false
  [ "$(readerlog)" = "reader mode observe" ] || false
}

@test "a failed dump still sets off, and exits 2" {
  echo 2 > "$STUB_DIR/reader-exit.dump"
  run "$PORTHOLE" check-a11y demo
  [ "$status" -eq 2 ] || false
  [ "$(readerlog | tail -1)" = "reader mode off" ] || false
  ! grep -q 'python3 .*--from-reader' "$STUB_LOG" || false
}

@test "Ctrl-C mid-dump still sets off" {
  : > "$STUB_DIR/dump-hangs"
  # A background job starts with INT ignored, which a shell can't trap; perl puts it back.
  perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV' "$PORTHOLE" check-a11y demo >"$WORK/out" 2>&1 &
  _pid=$!
  for _i in $(seq 100); do [ -f "$STUB_DIR/dump-started" ] && break; sleep 0.1; done
  [ -f "$STUB_DIR/dump-started" ] || false
  kill -INT "$_pid"
  _rc=0; wait "$_pid" || _rc=$?
  [ "$_rc" -eq 130 ] || false
  [ "$(readerlog | tail -1)" = "reader mode off" ] || false
  ! kill -0 "$(cat "$STUB_DIR/dump-started")" 2>/dev/null || false
  ! grep -q 'python3 .*--from-reader' "$STUB_LOG" || false
  [ -z "$(ls -d "$WORK"/porthole-check.* 2>/dev/null)" ] || false
}

@test "a reader that never answers is ended, says so, exits 2, and mode still goes off" {
  : > "$STUB_DIR/dump-hangs"
  run env PORTHOLE_CHECK_DUMP_TIMEOUT=1 "$PORTHOLE" check-a11y demo
  [ "$status" -eq 2 ] || false
  [[ "$output" == *"Linux Demo's viewer didn't answer"* ]] || false
  ! kill -0 "$(cat "$STUB_DIR/dump-started")" 2>/dev/null || false
  [ "$(readerlog | tail -1)" = "reader mode off" ] || false
  ! grep -q 'python3 .*--from-reader' "$STUB_LOG" || false
}

@test "a mode call that never answers is bounded too" {
  : > "$STUB_DIR/mode-hangs"
  run env PORTHOLE_CHECK_TIMEOUT=1 "$PORTHOLE" check-a11y demo
  [ "$status" -eq 2 ] || false
  [[ "$output" == *"viewer didn't answer"* ]] || false
  # the viewer may have gone to observe before it stopped answering: off is sent regardless
  [ "$(readerlog | tail -1)" = "reader mode off" ] || false
}

@test "Ctrl-C during the first observe still sets off" {
  : > "$STUB_DIR/mode-hangs"
  perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV' "$PORTHOLE" check-a11y demo >"$WORK/out" 2>&1 &
  _pid=$!
  for _i in $(seq 100); do [ -f "$STUB_DIR/mode-started" ] && break; sleep 0.1; done
  [ -f "$STUB_DIR/mode-started" ] || false
  kill -INT "$_pid"
  _rc=0; wait "$_pid" || _rc=$?
  [ "$_rc" -eq 130 ] || false
  [ "$(readerlog | tail -1)" = "reader mode off" ] || false
}

@test "--record reads the records before off, has the container scramble them, writes a fixture per window" {
  mkdir "$WORK/fixtures"
  run "$PORTHOLE" check-a11y --record "$WORK/fixtures" demo
  [ "$status" -eq 0 ] || false
  [[ "$output" == *"the report"* ]] || false
  [ "$(readerlog)" = "reader mode observe
reader settle
reader settle
reader dump
reader mode observe
reader log
reader record
reader mode off" ] || false
  # what the reader said went to the container as it was, and only there
  grep -q 'Secret Name' "$STUB_DIR/raw" || false
  [ "$(cat "$WORK/fixtures/demo-0.json")" = '{"records":[{"label":"xxx","ref":":1.1/node/0"}],"window":{"size":[800,600]}}' ] || false
  [ "$(cat "$WORK/fixtures/demo-1.json")" = '{"records":[{"label":"xx","ref":":1.1/node/0"}],"window":{"size":[10,10]}}' ] || false
  [[ "$output" == *"recorded $WORK/fixtures/demo-0.json"* ]] || false
  ! grep -rq 'Secret Name' "$WORK/fixtures" || false
  [ ! -s "$STUB_DIR/raw-on-disk" ] || { cat "$STUB_DIR/raw-on-disk"; return 1; }
  [ -z "$(ls -d "$WORK"/porthole-check.* 2>/dev/null)" ] || false
  # the check still ran, after off
  grep -q 'porthole_a11y_check.py --from-reader$' "$STUB_LOG" || false
}

@test "--record into a directory that isn't there is refused before anything is asked" {
  run "$PORTHOLE" check-a11y --record "$WORK/nowhere" demo
  [ "$status" -eq 2 ] || false
  [[ "$output" == *"no such directory: $WORK/nowhere"* ]] || false
  ! grep -q '^reader ' "$STUB_LOG" || false
}

@test "--record with a container that can't scramble says to rebuild, writes nothing, and sets off" {
  mkdir "$WORK/fixtures"
  : > "$STUB_DIR/old-scramble"
  run "$PORTHOLE" check-a11y --record "$WORK/fixtures" demo
  [ "$status" -eq 2 ] || false
  [[ "$output" == *"rebuild with: porthole up --rebuild"* ]] || false
  [ -z "$(ls "$WORK/fixtures")" ] || false
  [ "$(readerlog | tail -1)" = "reader mode off" ] || false
  [ -z "$(ls -d "$WORK"/porthole-check.* 2>/dev/null)" ] || false
}

@test "--record whose reader fails writes nothing, exits 2, and sets off" {
  mkdir "$WORK/fixtures"
  echo 2 > "$STUB_DIR/reader-exit.record"
  run "$PORTHOLE" check-a11y --record "$WORK/fixtures" demo
  [ "$status" -eq 2 ] || { echo "$output"; return 1; }
  [ -z "$(ls "$WORK/fixtures")" ] || false
  [ "$(readerlog | tail -1)" = "reader mode off" ] || false
  ! grep -q 'python3 .*--from-reader' "$STUB_LOG" || false
  [ -z "$(ls -d "$WORK"/porthole-check.* 2>/dev/null)" ] || false
}

@test "--record whose scrambler dies first says to rebuild, not that the reader failed" {
  mkdir "$WORK/fixtures"
  : > "$STUB_DIR/scramble-dies"
  echo 2 > "$STUB_DIR/reader-exit.record"   # as the real one does when nothing reads what it writes
  run "$PORTHOLE" check-a11y --record "$WORK/fixtures" demo
  [ "$status" -eq 2 ] || { echo "$output"; return 1; }
  [[ "$output" == *"rebuild with: porthole up --rebuild"* ]] || { echo "$output"; return 1; }
  [ -z "$(ls "$WORK/fixtures")" ] || false
  [ "$(readerlog | tail -1)" = "reader mode off" ] || false
}

@test "--record whose reader fails says what the reader said, not to rebuild" {
  mkdir "$WORK/fixtures"
  echo 3 > "$STUB_DIR/reader-exit.record"   # not allowed to use accessibility: it writes nothing
  run "$PORTHOLE" check-a11y --record "$WORK/fixtures" demo
  [ "$status" -eq 3 ] || { echo "$output"; return 1; }
  [[ "$output" == *"allow Terminal in System Preferences"* ]] || { echo "$output"; return 1; }
  [[ "$output" != *"rebuild"* ]] || { echo "$output"; return 1; }
  [ -z "$(ls "$WORK/fixtures")" ] || false
}

@test "--record sets off as soon as the reader is done, before the scrambler ends" {
  mkdir "$WORK/fixtures"
  : > "$STUB_DIR/scramble-slow"
  run "$PORTHOLE" check-a11y --record "$WORK/fixtures" demo
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(grep -nE '^reader mode .* off$|^scramble done' "$STUB_LOG" | head -1 | cut -d: -f2-)" = "reader mode --pid 4242 off" ] || { cat "$STUB_LOG"; return 1; }
  [ "$(readerlog | grep -c 'mode off')" -eq 1 ] || false
  [ -f "$WORK/fixtures/demo-0.json" ] || false
}

@test "--walk announces first, waits, walks after the dump's log is emptied, and passes on the walk and its cost" {
  # sleep, logged; the 5 s wait isn't waited here
  printf '#!/bin/sh\nprintf "sleep %%s\\n" "$*" >> "$STUB_LOG"\n[ "$1" = 5 ] && exit 0\nexec /bin/sleep "$@"\n' > "$WORK/bin/sleep"
  chmod 755 "$WORK/bin/sleep"
  run "$PORTHOLE" check-a11y --walk demo
  [ "$status" -eq 0 ] || false
  [ "$(readerlog)" = "reader mode observe
reader settle
reader settle
reader dump
reader mode observe
reader walk --check
reader log
reader walk --mode observe
reader log
reader mode off" ] || false
  _say="This takes over the screen and VoiceOver for a few minutes. Ctrl-C stops it and puts everything back."
  [ "$(printf '%s\n' "$output" | head -1)" = "$_say" ] || false
  [ "$(printf '%s\n' "$output" | sed -n 2p)" = "walking" ] || false
  # the 5 s wait comes between the stats and the walk
  _wait=$(grep -n '^sleep 5$' "$STUB_LOG" | cut -d: -f1)
  [ -n "$_wait" ] || false
  [ "$_wait" -gt "$(grep -n '^reader log' "$STUB_LOG" | head -1 | cut -d: -f1)" ] || false
  [ "$_wait" -gt "$(grep -n '^reader walk --pid 4242 --check' "$STUB_LOG" | cut -d: -f1)" ] || false
  [ "$_wait" -lt "$(grep -n '^reader walk --pid 4242 --mode' "$STUB_LOG" | cut -d: -f1)" ] || false
  [ "$(tr -d "\n" < "$STUB_DIR/merged")" = '{"meta":{},"dump":{"windows":[{"title_present":true,"outside":null,"inside":null,"linux":null,"partial":false}]},"log":{"log":[],"stats":{"refused":0}},"walk":{"steps":[],"restored":true},"cost":{"before":{"log":[],"stats":{"refused":0}}}}' ] || false
}

@test "--walk refuses a locked screen before it says it is taking it: says so, exits 4, and mode still goes off" {
  echo 4 > "$STUB_DIR/reader-exit.walk"
  run env PORTHOLE_CHECK_WALK_DELAY=0 "$PORTHOLE" check-a11y --walk demo
  [ "$status" -eq 4 ] || false
  [[ "$output" == *"The screen is locked; unlock it and run this again."* ]] || false
  [[ "$output" != *"This takes over the screen"* ]] || false
  ! grep -q '^reader walk --pid 4242 --mode' "$STUB_LOG" || false
  [ "$(readerlog | tail -1)" = "reader mode off" ] || false
  ! grep -q 'python3 .*--from-reader' "$STUB_LOG" || false
}

@test "a walk told to stop is waited for exactly as long as the walk may take to put VoiceOver back" {
  _stop=$(sed -n 's/^const NSTimeInterval PortholeWalkStopWithin = \([0-9][0-9]*\);.*/\1/p' "$REPO/viewer/src/PortholeAccessibilityWalk.m")
  _grace=$(sed -n 's/^ *_cgrace=\([0-9][0-9]*\)$/\1/p' "$REPO/bin/porthole")
  [ -n "$_stop" ] && [ -n "$_grace" ] || { echo "stop=$_stop grace=$_grace"; return 1; }
  [ "$_grace" -eq $(( _stop * 5 )) ] || { echo "stop=$_stop grace=$_grace"; return 1; }
}

@test "Ctrl-C mid-walk waits for VoiceOver to be put back, then sets off" {
  : > "$STUB_DIR/walk-hangs"
  PORTHOLE_CHECK_WALK_DELAY=0 perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV' "$PORTHOLE" check-a11y --walk demo >"$WORK/out" 2>&1 &
  _pid=$!
  for _i in $(seq 100); do [ -f "$STUB_DIR/walk-started" ] && break; sleep 0.1; done
  [ -f "$STUB_DIR/walk-started" ] || false
  kill -INT "$_pid"
  _rc=0; wait "$_pid" || _rc=$?
  [ "$_rc" -eq 130 ] || false
  [ -f "$STUB_DIR/walk-restored" ] || false
  grep -q 'Putting VoiceOver back' "$WORK/out" || false
  ! kill -0 "$(cat "$STUB_DIR/walk-started")" 2>/dev/null || false
  [ "$(readerlog | tail -1)" = "reader mode off" ] || false
  ! grep -q 'python3 .*--from-reader' "$STUB_LOG" || false
  [ -z "$(ls -d "$WORK"/porthole-check.* 2>/dev/null)" ] || false
}

@test "a second Ctrl-C while VoiceOver is being put back doesn't skip setting off" {
  : > "$STUB_DIR/walk-hangs"
  PORTHOLE_CHECK_WALK_DELAY=0 perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV' "$PORTHOLE" check-a11y --walk demo >"$WORK/out" 2>&1 &
  _pid=$!
  for _i in $(seq 100); do [ -f "$STUB_DIR/walk-started" ] && break; sleep 0.1; done
  [ -f "$STUB_DIR/walk-started" ] || false
  kill -INT "$_pid"
  for _i in $(seq 50); do grep -q 'Putting VoiceOver back' "$WORK/out" && break; sleep 0.1; done
  kill -INT "$_pid"
  _rc=0; wait "$_pid" || _rc=$?
  [ "$_rc" -eq 130 ] || false
  [ -f "$STUB_DIR/walk-restored" ] || false
  [ "$(readerlog | tail -1)" = "reader mode off" ] || false
}

@test "a TERM or HUP while VoiceOver is being put back doesn't skip setting off" {
  for _sig in TERM HUP; do
    rm -f "$STUB_DIR/walk-started" "$STUB_DIR/walk-restored"; : > "$STUB_LOG"
    : > "$STUB_DIR/walk-hangs"
    PORTHOLE_CHECK_WALK_DELAY=0 perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV' "$PORTHOLE" check-a11y --walk demo >"$WORK/out" 2>&1 &
    _pid=$!
    for _i in $(seq 100); do [ -f "$STUB_DIR/walk-started" ] && break; sleep 0.1; done
    [ -f "$STUB_DIR/walk-started" ] || false
    kill -INT "$_pid"
    for _i in $(seq 50); do grep -q 'Putting VoiceOver back' "$WORK/out" && break; sleep 0.1; done
    kill -"$_sig" "$_pid"
    _rc=0; wait "$_pid" || _rc=$?
    [ "$_rc" -eq 130 ] || { echo "$_sig: rc $_rc"; return 1; }
    [ -f "$STUB_DIR/walk-restored" ] || { echo "$_sig: not restored"; return 1; }
    [ "$(readerlog | tail -1)" = "reader mode off" ] || { echo "$_sig: $(readerlog)"; return 1; }
    [ -z "$(ls -d "$WORK"/porthole-check.* 2>/dev/null)" ] || { echo "$_sig: tmp left"; return 1; }
  done
}

@test "unknown --act mode is refused" {
  run "$PORTHOLE" check-a11y --act=bogus demo
  [ "$status" -eq 2 ] || false
  [[ "$output" == *"unknown --act mode"* ]] || false
}

@test "offline refuses while the app is open" {
  # Container running (even with no viewer) -> refused.
  : > "$STUB_DIR/no-viewer"
  run "$PORTHOLE" check-a11y --act=offline demo
  [ "$status" -eq 2 ] || false
  [[ "$output" == *"checking offline"* ]] || false
  ! grep -q '^launcher ' "$STUB_LOG" || false
  ! grep -q -- '--entrypoint cp' "$STUB_LOG" || false
  # Container stopped, viewer still open -> refused.
  : > "$STUB_DIR/stopped"
  rm -f "$STUB_DIR/no-viewer"
  run "$PORTHOLE" check-a11y --act=offline demo
  [ "$status" -eq 2 ] || false
  [[ "$output" == *"checking offline"* ]] || false
  ! grep -q '^launcher ' "$STUB_LOG" || false
  ! grep -q -- '--entrypoint cp' "$STUB_LOG" || false
}

@test "--act refuses a launcher that predates the container/volume pass-through, touching nothing" {
  : > "$STUB_DIR/stopped"
  : > "$STUB_DIR/no-viewer"
  printf '#!/bin/sh\nPORTHOLE_EXTRA_MOUNTS=x "$PORTHOLE" up "$SPEC"\n' > "$BUNDLE/Contents/Resources/bin/demo"
  run "$PORTHOLE" check-a11y --act=offline demo
  [ "$status" -eq 2 ] || false
  [[ "$output" == *"launcher predates throwaway checks; re-run porthole materialize."* ]] || false
  ! grep -qE '^docker (volume create|run|start)' "$STUB_LOG" || false
  ! grep -q '^launcher ' "$STUB_LOG" || false
}

@test "--act refuses a launcher that names the pass-through only in a comment" {
  : > "$STUB_DIR/stopped"
  : > "$STUB_DIR/no-viewer"
  printf '#!/bin/sh\n# PORTHOLE_CONTAINER= PORTHOLE_VOLUME= someday\nexit 0\n' > "$BUNDLE/Contents/Resources/bin/demo"
  run "$PORTHOLE" check-a11y --act=offline demo
  [ "$status" -eq 2 ] || false
  [[ "$output" == *"launcher predates throwaway checks"* ]] || false
  ! grep -q '^launcher ' "$STUB_LOG" || false
}

@test "offline copies, runs with no network, and removes the copy" {
  : > "$STUB_DIR/stopped"
  : > "$STUB_DIR/no-viewer"
  run "$PORTHOLE" check-a11y --act=offline demo
  [ "$status" -eq 0 ] || false
  [ "$output" = "the report" ] || false
  _copyvol=$(cat "$STUB_DIR/seen-volume")
  [ -n "$_copyvol" ] || false
  grep -qE "^docker run --rm --name demo-gui-check-copy --label porthole.check=1 --init -v demo-gui-data:/from:ro -v $_copyvol:/to --entrypoint cp mavericks-demo -a /from/\\. /to/\$" "$STUB_LOG" || false
  grep -qF "launcher DEMO_CONTAINER=demo-gui-check DEMO_VOLUME=$_copyvol DEMO_NETWORK=none PORTHOLE_A11Y_SOCK=$WORK/demo-check-a11y.sock PORTHOLE_CHECK_LABEL=porthole.check=1" "$STUB_LOG" || false
  _vpid=$(cat "$STUB_DIR/throwaway-viewer.pid")
  [ "$(grep '^reader ' "$STUB_LOG" | sed "s/ --pid $_vpid//")" = "reader mode act
reader settle
reader settle
reader dump
reader mode act
reader log
reader mode off" ] || false
  grep -q "^docker exec -i demo-gui-check python3 /usr/local/lib/porthole_a11y_check.py --from-reader\$" "$STUB_LOG" || false
  [ -f "$STUB_DIR/throwaway-viewer-quit" ] || false
  ! kill -0 "$_vpid" 2>/dev/null || false
  grep -q "^docker rm -f demo-gui-check\$" "$STUB_LOG" || false
  grep -q "^docker volume rm $_copyvol\$" "$STUB_LOG" || false
  [ ! -f "$STUB_DIR/vol.$_copyvol" ] || false
  ! grep -q 'demo-gui ' "$STUB_LOG" || false
  ! grep -q 'volume rm demo-gui-data' "$STUB_LOG" || false
  [ -z "$(ls -d "$WORK"/ph-* 2>/dev/null)" ] || false
}

@test "Ctrl-C during act removes container, volume and viewer" {
  : > "$STUB_DIR/stopped"
  : > "$STUB_DIR/no-viewer"
  : > "$STUB_DIR/walk-hangs"
  PORTHOLE_CHECK_WALK_DELAY=0 perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV' "$PORTHOLE" check-a11y --act=empty --walk demo >"$WORK/out" 2>&1 &
  _pid=$!
  for _i in $(seq 100); do [ -f "$STUB_DIR/walk-started" ] && break; /bin/sleep 0.1; done
  [ -f "$STUB_DIR/walk-started" ] || false
  kill -INT "$_pid"
  _rc=0; wait "$_pid" || _rc=$?
  [ "$_rc" -eq 130 ] || false
  [ -f "$STUB_DIR/walk-restored" ] || false
  _copyvol=$(cat "$STUB_DIR/seen-volume")
  _vpid=$(cat "$STUB_DIR/throwaway-viewer.pid")
  [ -f "$STUB_DIR/throwaway-viewer-quit" ] || false
  ! kill -0 "$_vpid" 2>/dev/null || false
  grep -q "^docker rm -f demo-gui-check\$" "$STUB_LOG" || false
  grep -q "^docker volume rm $_copyvol\$" "$STUB_LOG" || false
  [ ! -f "$STUB_DIR/vol.$_copyvol" ] || false
  [ -z "$(ls -d "$WORK"/porthole-check.* 2>/dev/null)" ] || false
}

@test "profile keeps its volume; forget --delete-data removes it" {
  run "$PORTHOLE" check-a11y --act=profile demo
  [ "$status" -eq 0 ] || false
  [ "$(cat "$STUB_DIR/seen-volume")" = "demo-check-profile" ] || false
  grep -qF "launcher DEMO_CONTAINER=demo-gui-check DEMO_VOLUME=demo-check-profile DEMO_NETWORK= PORTHOLE_A11Y_SOCK=$WORK/demo-check-a11y.sock PORTHOLE_CHECK_LABEL=porthole.check=1" "$STUB_LOG" || false
  grep -q "^docker rm -f demo-gui-check\$" "$STUB_LOG" || false
  ! grep -q "docker volume rm demo-check-profile" "$STUB_LOG" || false
  [ -f "$STUB_DIR/vol.demo-check-profile" ] || false
  run "$PORTHOLE" forget demo --delete-data
  [ "$status" -eq 0 ] || false
  grep -q "docker volume rm demo-check-profile" "$STUB_LOG" || false
  [ ! -f "$STUB_DIR/vol.demo-check-profile" ] || false
}

@test "empty runs with a fresh temporary volume and removes it" {
  run "$PORTHOLE" check-a11y --act=empty demo
  [ "$status" -eq 0 ] || false
  [ "$output" = "the report" ] || false
  _copyvol=$(cat "$STUB_DIR/seen-volume")
  [[ "$_copyvol" == demo-check-empty-* ]] || false
  grep -qF "launcher DEMO_CONTAINER=demo-gui-check DEMO_VOLUME=$_copyvol DEMO_NETWORK= PORTHOLE_A11Y_SOCK=$WORK/demo-check-a11y.sock PORTHOLE_CHECK_LABEL=porthole.check=1" "$STUB_LOG" || false
  grep -q "^docker rm -f demo-gui-check\$" "$STUB_LOG" || false
  grep -q "^docker volume rm $_copyvol\$" "$STUB_LOG" || false
  [ ! -f "$STUB_DIR/vol.$_copyvol" ] || false
}

@test "Ctrl-C during the offline copy removes the copy's container and the copy" {
  : > "$STUB_DIR/stopped"
  : > "$STUB_DIR/no-viewer"
  : > "$STUB_DIR/copy-hangs"
  perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV' "$PORTHOLE" check-a11y --act=offline demo >"$WORK/out" 2>&1 &
  _pid=$!
  for _i in $(seq 100); do [ -f "$STUB_DIR/copy-pid" ] && break; /bin/sleep 0.1; done
  [ -f "$STUB_DIR/copy-pid" ] || false
  kill -INT "$_pid"
  _rc=0; wait "$_pid" || _rc=$?
  [ "$_rc" -eq 130 ] || false
  ! kill -0 "$(cat "$STUB_DIR/copy-pid")" 2>/dev/null || false
  grep -q "^docker rm -f demo-gui-check-copy\$" "$STUB_LOG" || false
  [ ! -f "$STUB_DIR/running.demo-gui-check-copy" ] || false
  _copyvol=$(sed -n 's/^docker volume create .* \(demo-check-offline-[0-9]*\)$/\1/p' "$STUB_LOG")
  [ -n "$_copyvol" ] || false
  [ ! -f "$STUB_DIR/vol.$_copyvol" ] || false
  ! grep -q '^launcher ' "$STUB_LOG" || false
  [ -z "$(ls -d "$WORK"/porthole-check.* 2>/dev/null)" ] || false
}

@test "Ctrl-C while the launcher is mid-up ends up, and leaves no container or volume" {
  : > "$STUB_DIR/up-hangs"
  perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV' "$PORTHOLE" check-a11y --act=empty demo >"$WORK/out" 2>&1 &
  _pid=$!
  for _i in $(seq 100); do [ -f "$STUB_DIR/up-pid" ] && break; /bin/sleep 0.1; done
  [ -f "$STUB_DIR/up-pid" ] || false
  kill -INT "$_pid"
  _rc=0; wait "$_pid" || _rc=$?
  [ "$_rc" -eq 130 ] || false
  # up is over before the container is removed, so it can't make one after
  ! kill -0 "$(cat "$STUB_DIR/up-pid")" 2>/dev/null || false
  grep -q "^docker rm -f demo-gui-check\$" "$STUB_LOG" || false
  [ ! -f "$STUB_DIR/running.demo-gui-check" ] || false
  _copyvol=$(sed -n 's/^docker volume create .* \(demo-check-empty-[0-9]*\)$/\1/p' "$STUB_LOG")
  [ -n "$_copyvol" ] || false
  grep -q "^docker volume rm $_copyvol\$" "$STUB_LOG" || false
  [ ! -f "$STUB_DIR/vol.$_copyvol" ] || false
  [ -z "$(ls -d "$WORK"/ph-* 2>/dev/null)" ] || false
}

@test "waiting for the throwaway viewer says nothing while it opens, and what the reader said if it never does" {
  echo 3 > "$STUB_DIR/mode-not-ready"
  run "$PORTHOLE" check-a11y --act=empty demo
  [ "$status" -eq 0 ] || false
  [ "$output" = "the report" ] || false
  [ "$(grep -c '^reader mode --pid [0-9]* act$' "$STUB_LOG")" -ge 4 ] || false
  : > "$STUB_LOG"
  echo 1000 > "$STUB_DIR/mode-not-ready"
  run env PORTHOLE_CHECK_LAUNCH_TIMEOUT=1 "$PORTHOLE" check-a11y --act=empty demo
  [ "$status" -eq 2 ] || false
  [[ "$output" == *"has no Porthole window"* ]] || false
  [[ "$output" == *"Linux Demo's throwaway viewer didn't open in time."* ]] || false
  grep -q "^docker rm -f demo-gui-check\$" "$STUB_LOG" || false
}

@test "--act=empty --walk walks in act mode and passes the act walk on" {
  printf '#!/bin/sh\nprintf "sleep %%s\\n" "$*" >> "$STUB_LOG"\n[ "$1" = 5 ] && exit 0\nexec /bin/sleep "$@"\n' > "$WORK/bin/sleep"
  chmod 755 "$WORK/bin/sleep"
  run "$PORTHOLE" check-a11y --act=empty --walk demo
  [ "$status" -eq 0 ] || false
  _vpid=$(cat "$STUB_DIR/throwaway-viewer.pid")
  [ "$(grep '^reader ' "$STUB_LOG" | sed "s/ --pid $_vpid//")" = "reader mode act
reader settle
reader settle
reader dump
reader mode act
reader walk --check
reader log
reader walk --mode act
reader log
reader mode off" ] || false
  grep -q "^docker exec -i demo-gui-check python3 /usr/local/lib/porthole_a11y_check.py --from-reader\$" "$STUB_LOG" || false
  [ "$(tr -d "\n" < "$STUB_DIR/merged")" = '{"meta":{"mode":"act"},"dump":{"windows":[{"title_present":true,"outside":null,"inside":null,"linux":null,"partial":false}]},"log":{"log":[],"stats":{"refused":0}},"walk":{"steps":[],"restored":true},"cost":{"before":{"log":[],"stats":{"refused":0}}}}' ] || false
  grep -q "^docker rm -f demo-gui-check\$" "$STUB_LOG" || false
}

@test "the dump waits until the window has drawn, stopped changing, and has its Linux side" {
  printf '%s\n' '{"windows":1,"elements":0,"linux":"pending"}' '{"windows":1,"elements":1,"linux":"pending"}' \
    '{"windows":1,"elements":108,"linux":"pending"}' '{"windows":1,"elements":108,"linux":"pending"}' \
    '{"windows":1,"elements":108,"linux":"ready"}' > "$STUB_DIR/settle"
  run "$PORTHOLE" check-a11y demo
  [ "$status" -eq 0 ] || false
  [ "$(readerlog)" = "reader mode observe
reader settle
reader settle
reader settle
reader settle
reader settle
reader dump
reader mode observe
reader log
reader mode off" ] || false
  # settled: nothing said of it
  [ "$(tr -d "\n" < "$STUB_DIR/merged" | cut -c1-20)" = '{"meta":{},"dump":{"' ] || false
}

@test "the settle polls are 3 s apart" {
  printf '#!/bin/sh\nprintf "sleep %%s\\n" "$*" >> "$STUB_LOG"\nexit 0\n' > "$WORK/bin/sleep"
  chmod 755 "$WORK/bin/sleep"
  run env PORTHOLE_CHECK_SETTLE_EVERY= "$PORTHOLE" check-a11y demo
  [ "$status" -eq 0 ] || false
  [ "$(grep -c '^reader settle' "$STUB_LOG")" -eq 2 ] || false
  [ "$(grep -c '^sleep 3$' "$STUB_LOG")" -eq 1 ] || false
}

@test "a window that never settles is dumped at the limit, and the report says it hadn't settled" {
  : > "$STUB_DIR/settle-grows"
  run env PORTHOLE_CHECK_SETTLE_TIMEOUT=1 PORTHOLE_CHECK_SETTLE_EVERY=0.2 "$PORTHOLE" check-a11y demo
  [ "$status" -eq 0 ] || false
  grep -q '^reader dump' "$STUB_LOG" || false
  [ "$(tr -d "\n" < "$STUB_DIR/merged" | cut -c1-29)" = '{"meta":{"settled":false},"du' ] || false
  : > "$STUB_LOG"
  echo 0 > "$STUB_DIR/settle-grows"
  run env PORTHOLE_CHECK_SETTLE_TIMEOUT=1 PORTHOLE_CHECK_SETTLE_EVERY=0.2 "$PORTHOLE" check-a11y --act=empty demo
  [ "$status" -eq 0 ] || false
  [ "$(tr -d "\n" < "$STUB_DIR/merged" | cut -c1-40)" = '{"meta":{"mode":"act","settled":false},"' ] || false
}

@test "an app whose container runs no accessibility service is refused, and mode still goes off" {
  : > "$STUB_DIR/no-a11y-service"
  run "$PORTHOLE" check-a11y demo
  [ "$status" -eq 2 ] || false
  [ "$output" = "Linux Demo has no accessibility service: its preset needs ACCESSIBILITY=yes." ] || false
  grep -q '^docker exec demo-gui test -S /run/user/1000/porthole-a11y.sock$' "$STUB_LOG" || false
  ! grep -q '^reader dump' "$STUB_LOG" || false
  [ "$(readerlog | tail -1)" = "reader mode off" ] || false
  ! grep -q 'python3 /usr/local/lib/porthole_a11y_check.py --from-reader' "$STUB_LOG" || false
}

@test "a throwaway with no accessibility service is refused and removed" {
  : > "$STUB_DIR/no-a11y-service"
  run "$PORTHOLE" check-a11y --act=empty demo
  [ "$status" -eq 2 ] || false
  [[ "$output" == *"Linux Demo has no accessibility service: its preset needs ACCESSIBILITY=yes."* ]] || false
  grep -q '^docker exec demo-gui-check test -S /run/user/1000/porthole-a11y.sock$' "$STUB_LOG" || false
  ! grep -q '^reader dump' "$STUB_LOG" || false
  grep -q "^docker rm -f demo-gui-check\$" "$STUB_LOG" || false
  _copyvol=$(cat "$STUB_DIR/seen-volume")
  grep -q "^docker volume rm $_copyvol\$" "$STUB_LOG" || false
}

@test "a throwaway's check-mode extra volumes are removed by name; the app's own never are" {
  printf "EXTRA_VOLUMES='demo-a11y:/var/lib/porthole-a11y demo-cli:/home/user/.cli'\n" >> "$SPEC"
  run "$PORTHOLE" check-a11y --act=empty demo
  [ "$status" -eq 0 ] || false
  grep -q '^docker volume rm demo-a11y-check$' "$STUB_LOG" || false
  grep -q '^docker volume rm demo-cli-check$' "$STUB_LOG" || false
  ! grep -qE '^docker volume rm demo-(a11y|cli)$' "$STUB_LOG" || false
  # the container that held them is gone first
  [ "$(grep -n '^docker rm -f demo-gui-check$' "$STUB_LOG" | tail -1 | cut -d: -f1)" -lt \
    "$(grep -n '^docker volume rm demo-a11y-check$' "$STUB_LOG" | cut -d: -f1)" ] || false
  : > "$STUB_LOG"
  run "$PORTHOLE" check-a11y demo   # observing the app's own container: nothing of it removed
  [ "$status" -eq 0 ] || false
  ! grep -q '^docker volume rm' "$STUB_LOG" || false
}
