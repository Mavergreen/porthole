#!/bin/sh
# platform: host-agnostic
# Build the shared Porthole BASE image (ghcr.io/mavergreen/porthole-base).
#
# The ONE place the base build context is assembled and the xpra pin is read, so the CI job that
# PROVES a pin bump (.github/workflows/base-image.yml, on any PR touching base/**) and the release
# job that also PUSHES it cannot drift apart. Pushing stays with the caller: this script only builds.
#
#   usage: build-base-image.sh TAG [TAG...]     e.g. build-base-image.sh ghcr.io/…/porthole-base:latest
#
# Linux + a working `docker build` (CI runs it on ubuntu-latest for the amd64 image). Never runs on
# a 10.9 box, but stays POSIX sh like the rest of build/.
set -eu
[ $# -ge 1 ] || { echo "usage: $0 TAG [TAG...]" >&2; exit 64; }
ROOT=$(cd "$(dirname "$0")/.." && pwd)

# The xpra pin. base/Dockerfile has no default for it and fails closed on an empty one, so a typo
# here cannot quietly produce an image with whatever xpra happened to be newest.
PIN="$ROOT/XPRA_VERSION"
[ -f "$PIN" ] || { echo "$0: no $PIN" >&2; exit 1; }
XPRA_VERSION=$(tr -d '[:space:]' < "$PIN")
[ -n "$XPRA_VERSION" ] || { echo "$0: $PIN is empty" >&2; exit 1; }

# The skalibs/s6 commits: the first field of line 1 of each REF file (the rest is the "# vA.B.C.D"
# tag Renovate tracks). The same pins the Mac transport is built from (build/fetch-s6.sh).
ref() {
  [ -f "$ROOT/$1" ] || { echo "$0: no $ROOT/$1" >&2; exit 1; }
  r=$(awk 'NR==1{print $1}' "$ROOT/$1")
  [ -n "$r" ] || { echo "$0: $ROOT/$1 is empty" >&2; exit 1; }
  printf '%s' "$r"
}
SKALIBS_REF=$(ref SKALIBS_REF)
S6_REF=$(ref S6_REF)

# A clean context of exactly what the image needs -- the Dockerfile plus the assets it COPYs.
CTX=$(mktemp -d "${TMPDIR:-/tmp}/porthole-basectx.XXXXXX")
trap 'rm -rf "$CTX"' EXIT
cp "$ROOT/base/Dockerfile"          "$CTX/Dockerfile"
cp "$ROOT/menu-daemon.py"           "$CTX/porthole-menu-daemon.py"
cp "$ROOT/templates/mac-fonts.conf" "$CTX/mac-fonts.conf"
cp "$ROOT/base/porthole-standin.c"  "$CTX/porthole-standin.c"
cp "$ROOT/base/porthole-standin-at.c" "$CTX/porthole-standin-at.c"
cp "$ROOT/base/porthole-standin-ctl" "$CTX/porthole-standin-ctl"
cp "$ROOT/base/porthole-x-screen-state" "$CTX/porthole-x-screen-state"
cp "$ROOT/base/porthole-desktop-state" "$CTX/porthole-desktop-state"
cp "$ROOT/base/porthole_camera_endpoint.py" "$ROOT/base/porthole_camera_session.py" \
   "$ROOT/base/porthole_camera_access.py" "$CTX/"
cp -R "$ROOT/base/camera" "$CTX/camera"
cp "$ROOT/base/porthole_a11y.py" "$ROOT/base/porthole_a11y_structure.py" "$CTX/"
cp "$ROOT/base/porthole_a11y_check.py" "$ROOT/base/porthole_a11y_vocabulary.json" "$ROOT/base/porthole_a11y_known.json" "$CTX/"
cp "$ROOT/base/porthole_device_endpoints.py" "$ROOT/base/porthole_device_session.py" "$CTX/"
cp "$ROOT/base/porthole-cli-session.py" "$CTX/"
cp "$ROOT/base/porthole-notification-replies.py" "$CTX/porthole-notification-replies.py"
cp "$ROOT/base/porthole-notification-broker" "$CTX/porthole-notification-broker"

cp "$ROOT/base/porthole-file-dialog-transport.py" "$CTX/porthole-file-dialog-transport.py"
cp "$ROOT/base/porthole-file-chooser" "$CTX/porthole-file-chooser"
cp "$ROOT/base/porthole-file-dialog" "$CTX/porthole-file-dialog"
cp "$ROOT/base/porthole-folder-open" "$CTX/porthole-folder-open"
cp -R "$ROOT/base/url-open" "$CTX/url-open"
cp -R "$ROOT/base/file-dialog-connectors" "$CTX/file-dialog-connectors"
cp -R "$ROOT/base/file-dialogs" "$CTX/file-dialogs"
cp -R "$ROOT/base/native-ui" "$CTX/native-ui"
cp -R "$ROOT/base/print" "$CTX/print"
cp "$ROOT/base/porthole-print-portal.py" "$CTX/porthole-print-portal.py"

TAGS=""
for t in "$@"; do TAGS="$TAGS -t $t"; done
echo "base image: xpra $XPRA_VERSION, tags:$TAGS"
# Word-splitting $TAGS is deliberate (one -t per tag); image refs contain no spaces.
# shellcheck disable=SC2086
build_image() {
  if [ -n "${PORTHOLE_FILE_DIALOG_BUILD_IMAGE:-}" ]; then set -- --build-arg "FILE_DIALOG_BUILD_IMAGE=$PORTHOLE_FILE_DIALOG_BUILD_IMAGE" "$@"; fi
  if [ -n "${PORTHOLE_RUNTIME_BASE:-}" ]; then set -- --build-arg "PORTHOLE_RUNTIME_BASE=$PORTHOLE_RUNTIME_BASE" "$@"; fi
  docker build "$@"
}
build_image --build-arg "XPRA_VERSION=$XPRA_VERSION" \
  --build-arg SKALIBS_REF="$SKALIBS_REF" --build-arg S6_REF="$S6_REF" $TAGS "$CTX"

# Prove the pin took. `docker build` succeeds as long as apt resolved SOMETHING, and the failure this
# guards against is precisely an install that silently resolved to a different version.
got=$(docker run --rm "$1" dpkg-query -W -f '${Version}' xpra)
[ "$got" = "$XPRA_VERSION" ] \
  || { echo "$0: built image has xpra $got, expected $XPRA_VERSION" >&2; exit 1; }
echo "base image OK: xpra $got"

# Exercise the installed helper against an isolated Xvfb, including idle remaining disabled.
tar -C "$ROOT" -cf - tests/base/test_screen_state.py tests/base/screen_state_xvfb_test.sh |
  docker run --rm -i -e PORTHOLE_SCREEN_STATE_HELPER=/usr/local/bin/porthole-x-screen-state "$1" sh -c '
    mkdir -p /tmp/porthole-screen-test
    tar -xf - -C /tmp/porthole-screen-test
    exec sh /tmp/porthole-screen-test/tests/base/screen_state_xvfb_test.sh'

# The badge service runs on an isolated session bus; prove startup snapshots,
# live updates and watcher EOF against the installed helper in the built image.
tar -C "$ROOT" -cf - tests/base/test_desktop_state.py |
  docker run --rm -i -e PORTHOLE_DESKTOP_STATE_HELPER=/usr/local/bin/porthole-desktop-state \
    -e PORTHOLE_TEST_DBUS=1 "$1" sh -c '
      mkdir -p /tmp/porthole-desktop-test
      tar -xf - -C /tmp/porthole-desktop-test
      exec dbus-run-session -- python3 /tmp/porthole-desktop-test/tests/base/test_desktop_state.py'

# Exercise the installed reply extension and app broker against real Xpra/D-Bus.
tar -C "$ROOT" -cf - tests/base/test_notification_replies.py tests/base/test_notification_broker.py |
  docker run --rm -i -e PORTHOLE_REPLY_MODULE=/usr/local/lib/porthole-notification-replies.py \
    -e PORTHOLE_REPLY_BROKER=/usr/local/bin/porthole-notification-broker \
    -e PORTHOLE_TEST_REPLY_DBUS=1 "$1" sh -c '
      mkdir -p /tmp/porthole-reply-test
      tar -xf - -C /tmp/porthole-reply-test
      cd /tmp/porthole-reply-test
      dbus-run-session -- python3 tests/base/test_notification_replies.py -v &&
      python3 tests/base/test_notification_broker.py -v'

# Exercise device routing over a private socket with an isolated PulseAudio server.
tar -C "$ROOT" -cf - tests/base/test_device_endpoints.py tests/base/test_device_session.py |
  docker run --rm -i --network none --entrypoint sh "$1" -ec '
    mkdir /tmp/porthole-audio-test
    tar -xf - -C /tmp/porthole-audio-test
    chmod -R a+rX /tmp/porthole-audio-test
    cd /tmp/porthole-audio-test
    runuser -u nobody -- env PYTHONPATH=/usr/local/lib python3 -m unittest discover -s tests/base -v'

# The installed accessibility service's D-Bus batches against a real peer that never answers:
# a late call must come back as a timeout, never as a cancelled call taken for an answer.
tar -C "$ROOT" -cf - tests/base/test_a11y_giobus.py |
  docker run --rm -i --network none --entrypoint sh "$1" -ec '
    mkdir /tmp/porthole-a11y-test
    tar -xf - -C /tmp/porthole-a11y-test
    cd /tmp/porthole-a11y-test
    PORTHOLE_A11Y_MODULE=/usr/local/lib/porthole_a11y.py \
      dbus-run-session -- python3 tests/base/test_a11y_giobus.py -v'

# Exercise the installed per-terminal CLI session helper, led by its named interpreter.
tar -C "$ROOT" -cf - tests/base/test_cli_session.py |
  docker run --rm -i --network none --entrypoint sh "$1" -ec '
    mkdir /tmp/porthole-cli-test
    tar -xf - -C /tmp/porthole-cli-test
    chmod -R a+rX /tmp/porthole-cli-test
    cd /tmp/porthole-cli-test
    "/usr/local/libexec/porthole/Mac Terminal" -c "import json, selectors, socket"
    runuser -u nobody -- env PORTHOLE_CLI_SESSION_HELPER=/usr/local/lib/porthole-cli-session.py \
      python3 -m unittest tests/base/test_cli_session.py -v'

# Exercise the installed chooser router and backend on a private bus. These
# empty directories are a fixture, not a host share or a permission grant.
tar -C "$ROOT" -cf - tests/base/test_file_dialog_transport.py tests/base/test_file_chooser.py tests/base/test_file_dialog_client.py tests/base/test_file_dialog_client_dbus.py tests/base/test_native_ui_transport.py |
  docker run --rm -i "$1" sh -ec '
    mkdir -p /tmp/porthole-chooser-test/base /Mac/Users /Mac/Volumes
    tar -xf - -C /tmp/porthole-chooser-test
    cp /usr/local/lib/porthole-file-dialog-transport.py /tmp/porthole-chooser-test/base/
    cp /usr/local/bin/porthole-file-chooser /usr/local/bin/porthole-file-dialog /tmp/porthole-chooser-test/base/
    cd /tmp/porthole-chooser-test
    dbus-run-session -- python3 tests/base/test_file_dialog_transport.py -v
    dbus-run-session -- python3 tests/base/test_file_chooser.py -v
    python3 tests/base/test_file_dialog_client.py -v
    dbus-run-session -- python3 tests/base/test_file_dialog_client_dbus.py -v
    python3 -m unittest discover -s tests/base -p test_native_ui_transport.py -v'

# Verify the real portal frontend, backend and generic Xpra wire together,
# independently of notification support and without any user application.
tar -C "$ROOT" -cf - tests/base/file_dialog_session_probe.py tests/base/file_dialog_xpra_test.sh |
  docker run --rm -i --security-opt seccomp=unconfined --security-opt apparmor=unconfined "$1" sh -ec '
    mkdir -p /tmp/porthole-chooser-test
    tar -xf - -C /tmp/porthole-chooser-test
    exec sh /tmp/porthole-chooser-test/tests/base/file_dialog_xpra_test.sh'

# Verify typed native controls through the same installed Xpra and private session bus.
sh "$ROOT/tests/base/native_ui_matrix.sh" "$1" transport
sh "$ROOT/tests/base/native_ui_matrix.sh" "$1" gtk-export
sh "$ROOT/tests/base/native_ui_matrix.sh" "$1" gtk-export-cancel
sh "$ROOT/tests/base/native_ui_matrix.sh" "$1" gtk3-alert
sh "$ROOT/tests/base/native_ui_matrix.sh" "$1" gtk3-alert-cancel
sh "$ROOT/tests/base/native_ui_matrix.sh" "$1" print-xpra
sh "$ROOT/tests/base/native_ui_matrix.sh" "$1" print-gtk

# Prove the bridges' relay, in the image: binary bytes (a NUL, a 0xff) through a real Unix socket and
# back, and the relay EXITING (status 0, not timeout's 124) once the far side closes -- the server
# echoes only after the client's EOF, then closes. A relay that compiled but mangles bytes or hangs
# would otherwise ship. The relay's status is checked on its own: in a pipeline it would be lost.
want='rc=0 p i n g \0 377 p o n g'
got=$(docker run --rm "$1" sh -c '
  python3 -c "
import socket
s = socket.socket(socket.AF_UNIX); s.bind(\"/tmp/echo.sock\"); s.listen(1)
c, _ = s.accept(); d = b\"\"
while True:
    b = c.recv(4096)
    if not b: break
    d += b
c.sendall(d); c.close()" &
  n=0; while [ ! -S /tmp/echo.sock ]; do
    n=$((n + 1)); [ "$n" -le 50 ] || { echo "echo server never listened"; exit 1; }; sleep 0.1
  done
  printf "ping\000\377pong" > /tmp/in
  timeout 5 s6-ipcclient /tmp/echo.sock s6-ioconnect < /tmp/in > /tmp/out
  echo "rc=$?"; od -An -c /tmp/out' | tr -s ' \n' '  ' | sed 's/^ //;s/ $//')
[ "$got" = "$want" ] \
  || { echo "$0: base image: s6 relay smoke failed (want: $want; got: $got)" >&2; exit 1; }
echo "base image OK: s6 relay"

# Prove the stand-in, in the image: three concurrent connections through a stand-in at a Mac
# application path WITH A SPACE all reach the agent FROM that one stand-in process -- the agent
# names its caller by the connecting peer's own executable, as 1Password does ("Allow <exe> to use
# SSH key") -- and that executable is the Mac path; then the control script's start/alive/list/stop
# (xpra stubbed: it only starts the command), and SIGTERM removing the socket. The container is
# started the way `porthole up` starts one, so ctl start's porthole-standin-at can make its namespace.
got=$(docker run --rm --init --security-opt seccomp=unconfined --security-opt apparmor=unconfined "$1" sh -c '
  fail() { echo "FAIL: $*"; exit 1; }
  python3 -c "
import socket, struct, threading
s = socket.socket(socket.AF_UNIX); s.bind(\"/tmp/agent.sock\"); s.listen(8)
out = open(\"/tmp/peers\", \"w\")
def serve(c):
    pid = struct.unpack(\"3i\", c.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))[0]
    out.write(\"%d\n\" % pid); out.flush()
    c.recv(16); c.sendall(b\"ok\"); c.close()
while True:
    c, _ = s.accept(); threading.Thread(target=serve, args=(c,)).start()" &
  n=0; while [ ! -S /tmp/agent.sock ]; do
    n=$((n + 1)); [ "$n" -le 50 ] || fail "agent never listened"; sleep 0.1
  done
  T="/Applications/Google Chrome.app"
  mkdir -p /Applications && ln /usr/local/bin/porthole-standin "$T" || fail "link the stand-in at $T"
  "$T" /tmp/x.sock /tmp/agent.sock &
  n=0; while [ ! -f /tmp/x.pid ]; do
    n=$((n + 1)); [ "$n" -le 50 ] || fail "stand-in never wrote its pid"; sleep 0.1
  done
  S=$(cat /tmp/x.pid)
  [ "$(stat -c %a /tmp/x.sock)" = 600 ] || fail "socket mode $(stat -c %a /tmp/x.sock)"
  [ "$(readlink /proc/$S/exe)" = "$T" ] || fail "stand-in exe is $(readlink /proc/$S/exe)"
  pids=
  for i in 1 2 3; do
    (printf hi | timeout 5 s6-ipcclient /tmp/x.sock sh -c "cat >&7; cat <&6" > /tmp/r$i) &
    pids="$pids $!"
  done
  for p in $pids; do wait "$p" || fail "a client exited $?"; done
  for i in 1 2 3; do [ "$(cat /tmp/r$i)" = ok ] || fail "connection $i got: $(cat /tmp/r$i)"; done
  [ "$(sort -u /tmp/peers)" = "$S" ] || fail "agent saw peers $(tr "\n" " " < /tmp/peers), not $S"
  [ "$(wc -l < /tmp/peers)" = 3 ] || fail "agent saw $(wc -l < /tmp/peers) connections"
  # --run: the stand-in runs one program as its own child (a browser helper checks the executable of
  # its parent), stdin/stdout passed straight through, and exits with the status of the child.
  got=$(printf ping | "$T" --run sh -c "readlink /proc/\$PPID/exe; cat; exit 7"); rc=$?
  [ "$rc" = 7 ] || fail "--run exited $rc, not the 7 of the child"
  [ "$got" = "$T
ping" ] || fail "--run: child saw parent/stdin as: $got"
  "$T" --run 2>/dev/null; [ $? = 100 ] || fail "--run with no program not refused"
  python3 -c "
import socket
s = socket.socket(socket.AF_UNIX); s.bind(\"/tmp/echo.sock\"); s.listen(1)
c, _ = s.accept(); d = b\"\"
while True:
    b = c.recv(65536)
    if not b: break
    d += b
c.sendall(d); c.close()" &
  n=0; while [ ! -S /tmp/echo.sock ]; do
    n=$((n + 1)); [ "$n" -le 50 ] || fail "echo server never listened"; sleep 0.1
  done
  "$T" /tmp/e.sock /tmp/echo.sock &
  n=0; while [ ! -f /tmp/e.pid ]; do
    n=$((n + 1)); [ "$n" -le 50 ] || fail "echo stand-in never wrote its pid"; sleep 0.1
  done
  { printf "\000\377"; head -c 300000 /dev/urandom; printf end; } > /tmp/big
  timeout 10 s6-ipcclient /tmp/e.sock s6-ioconnect < /tmp/big > /tmp/big.out \
    || fail "relay through the stand-in exited $?"
  cmp -s /tmp/big /tmp/big.out || fail "stand-in relay changed the bytes ($(wc -c < /tmp/big.out) of $(wc -c < /tmp/big))"
  kill -TERM "$(cat /tmp/e.pid)"
  # A far side that hangs up while the client stays open must not make the stand-in spin: its CPU
  # time stays flat while the half-open connection lingers.
  python3 -c "
import socket
s = socket.socket(socket.AF_UNIX); s.bind(\"/tmp/hup.sock\"); s.listen(8)
while True:
    c, _ = s.accept(); c.close()" &
  n=0; while [ ! -S /tmp/hup.sock ]; do
    n=$((n + 1)); [ "$n" -le 50 ] || fail "hangup server never listened"; sleep 0.1
  done
  "$T" /tmp/h.sock /tmp/hup.sock &
  n=0; while [ ! -f /tmp/h.pid ]; do
    n=$((n + 1)); [ "$n" -le 50 ] || fail "hangup stand-in never wrote its pid"; sleep 0.1
  done
  H=$(cat /tmp/h.pid)
  (sleep 3 | s6-ipcclient /tmp/h.sock sh -c "cat >&7" ) &
  sleep 0.5
  t0=$(awk "{print \$14 + \$15}" /proc/$H/stat); sleep 1.5; t1=$(awk "{print \$14 + \$15}" /proc/$H/stat)
  [ $((t1 - t0)) -le 10 ] || fail "stand-in spun with a half-open connection: $((t1 - t0)) ticks in 1.5 s"
  kill -TERM "$H"
  # alive trusts a pid only if it is that stand-in: a reused pid (here: sleep) is not alive.
  mkdir -p /run/user/1000/porthole-standin
  sleep 30 & Z=$!
  python3 -c "import socket; socket.socket(socket.AF_UNIX).bind(\"/run/user/1000/porthole-standin/9-9.x.sock\")"
  echo "$Z" > /run/user/1000/porthole-standin/9-9.x.pid
  ! porthole-standin-ctl alive 9-9.x || fail "alive trusted a reused pid"
  kill "$Z"; rm -f /run/user/1000/porthole-standin/9-9.x.*
  kill -TERM "$S"; sleep 0.3
  [ ! -e /tmp/x.sock ] && [ ! -e /tmp/x.pid ] || fail "SIGTERM left the socket or pid file"
  mkdir -p /tmp/stub && printf "#!/bin/sh\nshift 3\nsetsid \"\$@\" </dev/null >/dev/null 2>&1 &\n" \
    > /tmp/stub/xpra && chmod 755 /tmp/stub/xpra
  PATH=/tmp/stub:$PATH porthole-standin-ctl start 42-7.ssh-agent "$T" /tmp/agent.sock \
    || fail "ctl start"
  porthole-standin-ctl alive 42-7.ssh-agent || fail "ctl alive after start"
  [ "$(porthole-standin-ctl list)" = 42-7.ssh-agent ] || fail "ctl list: $(porthole-standin-ctl list)"
  porthole-standin-ctl stop 42-7.ssh-agent; sleep 0.3
  ! porthole-standin-ctl alive 42-7.ssh-agent || fail "alive after stop"
  [ -z "$(porthole-standin-ctl list)" ] || fail "list after stop"
  porthole-standin-ctl alive ../x 2>/dev/null; [ $? = 2 ] || fail "a SID with / not refused"
  echo standin-ok' 2>&1) || :
[ "$got" = standin-ok ] \
  || { echo "$0: base image: stand-in smoke failed: $got" >&2; exit 1; }
echo "base image OK: stand-in"

# Prove porthole-standin-at, in the image: each stand-in seen at its Mac path from outside its
# namespace, and a container that cannot make one says so.
sh "$ROOT/tests/base/standin_ns_test.sh" "$1"
echo "base image OK: stand-in at the Mac path"
