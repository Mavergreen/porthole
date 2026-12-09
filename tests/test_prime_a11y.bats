#!/usr/bin/env bats
# platform: host-agnostic
# `porthole prime-a11y`: at install, an accessible app runs once in a throwaway container with an
# empty volume and nothing of the Mac's, so its first-run layout is saved for VoiceOver. The user's
# own container and data are never touched, and the throwaway one always goes.

load test_helper

REPO="$BATS_TEST_DIRNAME/.."

# A docker fake: logs every call; `exec ... test -f .../primed` succeeds from the Nth poll on when
# $FAKE/settles-at holds N, never without it, and hangs when $FAKE/exec-hangs exists; `inspect`
# says the priming container stopped from the Nth poll on when $FAKE/stops-at holds N; `cp` of the
# marker succeeds when $FAKE/marker-in-volume exists; `run` fails when $FAKE/run-fails exists, and
# the one-off `run --rm` that clears the last run's marker when $FAKE/clear-fails exists, and hangs,
# deaf to TERM as a CLI proxying it to a wedged daemon is, when $FAKE/clear-hangs exists; `inspect`
# hangs when $FAKE/inspect-hangs exists; from the Nth poll on with N in $FAKE/removed-at, the
# priming container is gone (inspect fails, ps is empty). A hung call writes its pid to $FAKE/hung-pid.
# A fake clock: `date +%s` reads $FAKE/clock, which `sleep` advances instead of waiting, by $FAKE/speed
# times what it was asked (`prime_docker real` leaves both alone).
prime_docker() {
  FAKE="$WORK/fake"; mkdir -p "$FAKE" "$WORK/bin"
  export FAKE
  cat > "$WORK/bin/docker" <<'EOF'
#!/bin/sh
printf 'docker %s\n' "$*" >> "$STUB_LOG"
case "$*" in
  "run --rm "*)
    [ -f "$FAKE/clear-hangs" ] && { echo $$ > "$FAKE/hung-pid"; trap '' TERM; exec /bin/sleep 600; }
    [ -f "$FAKE/clear-fails" ] && exit 1 ;;
  "run -d "*) cut -d. -f1 "$FAKE/clock" > "$FAKE/started-at" 2>/dev/null; [ -f "$FAKE/run-fails" ] && exit 1 ;;
  "exec "*"test -f /var/lib/porthole-a11y/primed")
    cut -d. -f1 "$FAKE/clock" > "$FAKE/polled-at" 2>/dev/null
    _n=$(( $(cat "$FAKE/polls" 2>/dev/null || echo 0) + 1 )); echo "$_n" > "$FAKE/polls"
    [ -f "$FAKE/exec-hangs" ] && { echo $$ > "$FAKE/hung-pid"; exec /bin/sleep 600; }   # a hang outlasts any wait under load
    [ -f "$FAKE/settles-at" ] && [ "$_n" -ge "$(cat "$FAKE/settles-at")" ] && exit 0
    exit 1 ;;
  "inspect -f {{.State.Running}} "*)
    [ -f "$FAKE/inspect-hangs" ] && { echo $$ > "$FAKE/hung-pid"; exec /bin/sleep 600; }
    if [ -f "$FAKE/removed-at" ] && [ "$(cat "$FAKE/polls" 2>/dev/null || echo 0)" -ge "$(cat "$FAKE/removed-at")" ]; then
      exit 1; fi
    if [ -f "$FAKE/stops-at" ] && [ "$(cat "$FAKE/polls" 2>/dev/null || echo 0)" -ge "$(cat "$FAKE/stops-at")" ]; then
      echo false; else echo true; fi ;;
  "cp "*) [ -f "$FAKE/marker-in-volume" ] || exit 1 ;;
  "ps -aq "*)
    [ -f "$FAKE/removed-at" ] && [ "$(cat "$FAKE/polls" 2>/dev/null || echo 0)" -ge "$(cat "$FAKE/removed-at")" ] \
      || echo 0123456789ab ;;
esac
exit 0
EOF
  if [ "${1:-}" != real ]; then
    echo 1000 > "$FAKE/clock"
    printf '#!/bin/sh\n[ "$1" = +%%s ] && { cut -d. -f1 "$FAKE/clock"; exit 0; }\nexec /bin/date "$@"\n' > "$WORK/bin/date"
    printf '#!/bin/sh\nawk -v d="$1" -v k="$(cat "$FAKE/speed" 2>/dev/null || echo 1)" '"'"'{ print $1 + d * k }'"'"' "$FAKE/clock" > "$FAKE/clock.$$" && mv "$FAKE/clock.$$" "$FAKE/clock"\n' > "$WORK/bin/sleep"
    chmod +x "$WORK/bin/date" "$WORK/bin/sleep"
  fi
  chmod +x "$WORK/bin/docker"
  PATH="$WORK/bin:$PATH"
  SPEC="$WORK/demo.container"
  cat > "$SPEC" <<'EOF'
NAME='Linux Demo'
SLUG='demo'
CONTAINER='demo-gui'
IMAGE='mavericks-demo'
HOSTNAME='mavericks-demo'
BUILD_CONTEXT='demo'
DATADIR='/home/demo/.config/Demo'
VOLUME='demo-gui-data'
CAPS='SYS_PTRACE'
EXTRA_VOLUMES='demo-cli:/cfg demo-a11y:/var/lib/porthole-a11y'
HOST_MOUNTS='$HOME/Downloads'
EOF
  export PORTHOLE_HOST_TZ=America/New_York
}

@test "prime runs a throwaway container with an empty volume and no Mac mounts" {
  prime_docker; echo 1 > "$FAKE/settles-at"
  run "$REPO/bin/porthole" prime-a11y "$SPEC"
  [ "$status" -eq 0 ] || { echo "$output"; cat "$STUB_LOG"; return 1; }
  r=$(grep '^docker run -d ' "$STUB_LOG")
  [ "$(printf '%s\n' "$r" | wc -l | tr -d ' ')" = 1 ] || { cat "$STUB_LOG"; return 1; }
  for want in '-d ' '--name demo-gui-prime ' '--label dev.mavergreen.porthole.slug=demo ' \
      '-e PORTHOLE_A11Y_PRIME=1 ' '-e PORTHOLE_TZ=America/New_York ' \
      '-v demo-gui-prime-data:/home/demo/.config/Demo ' '-v demo-a11y:/var/lib/porthole-a11y ' \
      '--init ' '--shm-size 512m ' '--security-opt seccomp=unconfined ' '--security-opt apparmor=unconfined '; do
    [[ "$r " == *" $want"* ]] || { echo "missing: $want"; echo "$r"; return 1; }
  done
  [[ "$r" == *' mavericks-demo' ]] || { echo "$r"; return 1; }
  for never in /Mac 'demo-gui-data' 'demo-cli' 'Downloads' '--cap-add' '--device' 'PORTHOLE_MAC_FILES' '--restart'; do
    [[ "$r" != *"$never"* ]] || { echo "has: $never"; echo "$r"; return 1; }
  done
  # Both volumes it uses carry the app's label, so forget and housekeeping find them.
  grep -q '^docker volume create --label dev.mavergreen.porthole.slug=demo .*demo-a11y$' "$STUB_LOG" || { cat "$STUB_LOG"; return 1; }
  grep -q '^docker volume create --label dev.mavergreen.porthole.slug=demo demo-gui-prime-data$' "$STUB_LOG" || { cat "$STUB_LOG"; return 1; }
  # A marker left in the structure volume by an earlier run is cleared before the app starts.
  [ "$(grep -n -m1 '^docker run --rm --sig-proxy=false -v demo-a11y:/var/lib/porthole-a11y --entrypoint rm mavericks-demo -f /var/lib/porthole-a11y/primed$' "$STUB_LOG" | cut -d: -f1)" -lt \
    "$(grep -n -m1 '^docker run -d ' "$STUB_LOG" | cut -d: -f1)" ] || { cat "$STUB_LOG"; return 1; }
  # Gone once primed.
  [ "$(tail -n 2 "$STUB_LOG")" = "docker rm -f demo-gui-prime
docker volume rm demo-gui-prime-data" ] || { cat "$STUB_LOG"; return 1; }
}

@test "prime clears a stale run's container and volume before it starts" {
  prime_docker; echo 1 > "$FAKE/settles-at"
  run "$REPO/bin/porthole" prime-a11y "$SPEC"
  [ "$status" -eq 0 ]
  [ "$(sed -n 1,2p "$STUB_LOG")" = "docker rm -f demo-gui-prime
docker volume rm demo-gui-prime-data" ] || { cat "$STUB_LOG"; return 1; }
}

@test "prime waits for the app to settle" {
  prime_docker; echo 3 > "$FAKE/settles-at"
  run "$REPO/bin/porthole" prime-a11y "$SPEC"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(cat "$FAKE/polls")" = 3 ]
}

@test "prime removes its container when the app never settles" {
  prime_docker
  run env PORTHOLE_PRIME_SECS=3 "$REPO/bin/porthole" prime-a11y "$SPEC"
  [ "$status" -eq 4 ] || { echo "$output"; return 1; }
  [ "$(cat "$FAKE/polls")" -ge 2 ]
  [[ "$output" == *"Linux Demo"*"3 seconds"* ]] || { echo "$output"; return 1; }
  [ "$(tail -n 2 "$STUB_LOG")" = "docker rm -f demo-gui-prime
docker volume rm demo-gui-prime-data" ] || { cat "$STUB_LOG"; return 1; }
}

@test "prime waits out the service's own 60 s bound, plus 30 s for the app to start" {
  prime_docker; echo 10 > "$FAKE/speed"   # a second's sleep passes ten: nine polls, not ninety
  run "$REPO/bin/porthole" prime-a11y "$SPEC"
  [ "$status" -eq 4 ] || { echo "$output"; return 1; }
  [[ "$output" == *"90 seconds"* ]] || { echo "$output"; return 1; }
  t=$(( $(cat "$FAKE/polled-at") - $(cat "$FAKE/started-at") ))   # the last poll: within a poll of the deadline, not after 90 of them
  [ "$t" -ge 75 ] && [ "$t" -lt 115 ] || { echo "last poll at +$t s"; return 1; }
  [ "$(cat "$FAKE/polls")" -ge 5 ] && [ "$(cat "$FAKE/polls")" -le 12 ] || { cat "$FAKE/polls"; return 1; }
}

@test "prime gives up at its clock deadline when docker exec hangs" {
  prime_docker; touch "$FAKE/exec-hangs"; echo 5 > "$FAKE/speed"
  t0=$(/bin/date +%s)
  run "$REPO/bin/porthole" prime-a11y "$SPEC"
  [ "$status" -eq 4 ] || { echo "$output"; return 1; }
  [ $(( $(/bin/date +%s) - t0 )) -lt 120 ] || return 1   # not 90 polls of a 30 s hang
  t=$(( $(cat "$FAKE/polled-at") - $(cat "$FAKE/started-at") ))   # the last poll: within a poll of the deadline, not after 90 of them
  [ "$t" -ge 75 ] && [ "$t" -lt 115 ] || { echo "last poll at +$t s"; return 1; }
  # Each hung poll is cut off after 5 s, so far fewer polls than seconds.
  [ "$(cat "$FAKE/polls")" -lt 15 ] || { cat "$FAKE/polls"; return 1; }
  [ "$(tail -n 2 "$STUB_LOG")" = "docker rm -f demo-gui-prime
docker volume rm demo-gui-prime-data" ] || { cat "$STUB_LOG"; return 1; }
}

@test "prime stops early when the container exits" {
  prime_docker; echo 2 > "$FAKE/stops-at"
  run "$REPO/bin/porthole" prime-a11y "$SPEC"
  [ "$status" -eq 4 ] || { echo "$output"; return 1; }
  [ "$(cat "$FAKE/polls")" = 2 ] || { cat "$FAKE/polls"; return 1; }
  [[ "$output" == *"stopped"* ]] || { echo "$output"; return 1; }
  [ "$(tail -n 2 "$STUB_LOG")" = "docker rm -f demo-gui-prime
docker volume rm demo-gui-prime-data" ] || { cat "$STUB_LOG"; return 1; }
}

@test "prime counts a layout saved just before its container stopped" {
  prime_docker; echo 2 > "$FAKE/stops-at"; touch "$FAKE/marker-in-volume"
  run "$REPO/bin/porthole" prime-a11y "$SPEC"
  [ "$status" -eq 0 ] || { echo "$output"; cat "$STUB_LOG"; return 1; }
  grep -q '^docker cp demo-gui-prime:/var/lib/porthole-a11y/primed ' "$STUB_LOG" || { cat "$STUB_LOG"; return 1; }
}

@test "prime never starts when it can't clear the last run's marker" {
  prime_docker; echo 1 > "$FAKE/settles-at"; touch "$FAKE/clear-fails"
  run "$REPO/bin/porthole" prime-a11y "$SPEC"
  [ "$status" -eq 4 ] || { echo "$output"; cat "$STUB_LOG"; return 1; }
  ! grep -q '^docker run -d ' "$STUB_LOG" || { cat "$STUB_LOG"; return 1; }
  ! grep -q '^docker exec ' "$STUB_LOG" || { cat "$STUB_LOG"; return 1; }
}

@test "prime gives up on a docker call that won't end when told to" {
  prime_docker; echo 1 > "$FAKE/settles-at"; touch "$FAKE/clear-hangs"
  "$REPO/bin/porthole" prime-a11y "$SPEC" > "$WORK/out" 2>&1 & pid=$!
  i=0; while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 300 ]; do /bin/sleep 0.1; i=$((i + 1)); done
  if kill -0 "$pid" 2>/dev/null; then
    kill -KILL "$pid" "$(cat "$FAKE/hung-pid")" 2>/dev/null; echo "the install hung on it"; return 1
  fi
  rc=0; wait "$pid" || rc=$?
  [ "$rc" -eq 4 ] || { echo "rc=$rc"; cat "$WORK/out"; return 1; }
  grep -q "the last run's marker couldn't be cleared" "$WORK/out" || { cat "$WORK/out"; return 1; }
  ! kill -0 "$(cat "$FAKE/hung-pid")" 2>/dev/null || { kill -KILL "$(cat "$FAKE/hung-pid")"; echo "left running"; return 1; }
}

@test "prime stops waiting when its container is removed" {
  prime_docker; echo 2 > "$FAKE/removed-at"
  run "$REPO/bin/porthole" prime-a11y "$SPEC"
  [ "$status" -eq 4 ] || { echo "$output"; return 1; }
  [ "$(cat "$FAKE/polls")" = 2 ] || { cat "$FAKE/polls"; return 1; }
  [[ "$output" == *"Linux Demo not primed: its priming container went"* ]] || { echo "$output"; return 1; }
}

@test "prime keeps waiting when docker can't say whether its container runs" {
  prime_docker; echo 3 > "$FAKE/settles-at"
  printf '#!/bin/sh\ncase "$*" in "inspect "*) exit 1 ;; "ps "*) exit 1 ;; esac\nexec %s/bin/docker.fake "$@"\n' "$WORK" > "$WORK/bin/docker.flaky"
  mv "$WORK/bin/docker" "$WORK/bin/docker.fake"; mv "$WORK/bin/docker.flaky" "$WORK/bin/docker"; chmod +x "$WORK/bin/docker"
  run "$REPO/bin/porthole" prime-a11y "$SPEC"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(cat "$FAKE/polls")" = 3 ]
}

@test "prime removes its volume when the container cannot start" {
  prime_docker; touch "$FAKE/run-fails"
  run "$REPO/bin/porthole" prime-a11y "$SPEC"
  [ "$status" -eq 4 ]
  ! grep -q '^docker exec ' "$STUB_LOG" || { cat "$STUB_LOG"; return 1; }
  [ "$(tail -n 2 "$STUB_LOG")" = "docker rm -f demo-gui-prime
docker volume rm demo-gui-prime-data" ] || { cat "$STUB_LOG"; return 1; }
}

@test "an interrupted prime still removes its container and volume" {
  prime_docker real
  "$REPO/bin/porthole" prime-a11y "$SPEC" 2>/dev/null & pid=$!
  i=0; while [ ! -f "$FAKE/polls" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
  kill -TERM "$pid"
  rc=0; wait "$pid" || rc=$?
  [ "$rc" -eq 4 ] || { echo "rc=$rc"; cat "$STUB_LOG"; return 1; }
  [ "$(tail -n 2 "$STUB_LOG")" = "docker rm -f demo-gui-prime
docker volume rm demo-gui-prime-data" ] || { cat "$STUB_LOG"; return 1; }
}

@test "an interrupted prime leaves no temporary file or docker call behind" {
  prime_docker real; touch "$FAKE/exec-hangs"
  mkdir -p "$WORK/tmp"
  TMPDIR="$WORK/tmp" "$REPO/bin/porthole" prime-a11y "$SPEC" 2>/dev/null & pid=$!
  i=0; while [ ! -f "$FAKE/polls" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
  sleep 0.5   # inside the bounded poll, which hangs
  kill -TERM "$pid"
  rc=0; wait "$pid" || rc=$?
  [ "$rc" -eq 4 ] || { echo "rc=$rc"; cat "$STUB_LOG"; return 1; }
  [ -z "$(ls -A "$WORK/tmp")" ] || { ls -l "$WORK/tmp"; return 1; }
  hung=$(cat "$FAKE/hung-pid")
  i=0; while kill -0 "$hung" 2>/dev/null && [ "$i" -lt 20 ]; do sleep 0.1; i=$((i + 1)); done   # ended, not yet gone
  ! kill -0 "$hung" 2>/dev/null || { kill "$hung"; echo "the hung docker call was left running"; return 1; }
}

@test "a prime interrupted at the terminal mid-poll leaves no temporary file or docker call behind" {
  # Ctrl-C reaches the whole process group, the poll's own command substitutions included.
  prime_docker real; touch "$FAKE/inspect-hangs"
  mkdir -p "$WORK/tmp"
  TMPDIR="$WORK/tmp" perl -e '$SIG{INT} = "DEFAULT"; setpgrp(0, 0); exec @ARGV' "$REPO/bin/porthole" prime-a11y "$SPEC" 2>/dev/null & pid=$!
  i=0; while [ ! -f "$FAKE/hung-pid" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
  [ -f "$FAKE/hung-pid" ] || { kill -KILL -- "-$pid"; echo "never polled"; return 1; }
  kill -INT -- "-$pid"
  rc=0; wait "$pid" || rc=$?
  hung=$(cat "$FAKE/hung-pid")
  i=0; while kill -0 "$hung" 2>/dev/null && [ "$i" -lt 20 ]; do sleep 0.1; i=$((i + 1)); done
  ! kill -0 "$hung" 2>/dev/null || { kill "$hung"; echo "the hung docker call was left running"; return 1; }
  [ -z "$(ls -A "$WORK/tmp")" ] || { ls -l "$WORK/tmp"; return 1; }
}

@test "prime never touches the user's container" {
  prime_docker; echo 1 > "$FAKE/settles-at"
  run "$REPO/bin/porthole" prime-a11y "$SPEC"
  [ "$status" -eq 0 ]
  ! grep -E ' demo-gui( |$)|demo-gui-data' "$STUB_LOG" || return 1
  ! grep -E '^docker (start|stop|restart|kill|pause|create) ' "$STUB_LOG" || return 1
  echo 1 > "$FAKE/stops-at"; run "$REPO/bin/porthole" prime-a11y "$SPEC"
  ! grep -E ' demo-gui( |$)|demo-gui-data' "$STUB_LOG" || return 1
}

@test "prime does nothing for an app without accessibility" {
  prime_docker
  sed -i.bak "s|^EXTRA_VOLUMES=.*|EXTRA_VOLUMES='demo-cli:/cfg'|" "$SPEC"
  run "$REPO/bin/porthole" prime-a11y "$SPEC"
  [ "$status" -eq 0 ]
  [ ! -s "$STUB_LOG" ] || { cat "$STUB_LOG"; return 1; }
}

# The guest's file-dialog setup, sourced by every app's child.sh, with its readiness check failing
# as it does without the Mac's files (a priming container never mounts them).
file_dialog_env() {
  mkdir -p "$WORK/guest"
  printf '#!/bin/sh\nexit 0\n' > "$WORK/guest/dbus-update-activation-environment"
  printf '#!/bin/sh\nexit 1\n' > "$WORK/guest/python3"
  chmod +x "$WORK/guest/"*
  env "$@" PATH="$WORK/guest:$PATH" sh -c '. "$1"; echo "app starts"' sh "$REPO/base/file-dialogs/environment.sh"
}

@test "an app whose file dialogs aren't ready still doesn't start" {
  run file_dialog_env -u PORTHOLE_A11Y_PRIME
  [ "$status" -eq 1 ]
  [[ "$output" == *"native file dialogs did not become ready"* ]] || false
  [[ "$output" != *"app starts"* ]] || false
}

@test "a priming run's app starts without file dialogs, so its layout can be saved" {
  run file_dialog_env PORTHOLE_A11Y_PRIME=1
  [ "$status" -eq 0 ]
  [[ "$output" == *"app starts"* ]] || false
}
