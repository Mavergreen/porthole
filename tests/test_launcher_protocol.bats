#!/usr/bin/env bats
# platform: host-agnostic
# The generated launcher under the viewer (PORTHOLE_PROTOCOL=1): JSON on stdout, answers on stdin.
load test_helper
ENGINE="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"

app() {  # a materialized-style root around the generated thunderbird launcher
  R="$WORK/app/Contents/Resources"; mkdir -p "$R/bin" "$WORK/app/Contents/MacOS"
  cp "$ENGINE/examples/bin/thunderbird" "$R/bin/"; cp "$ENGINE/bin/porthole-say.sh" "$R/bin/"
  printf "SLUG='thunderbird'\nCONTAINER=thunderbird-gui\nIMAGE=mavericks-thunderbird\n" > "$R/thunderbird.container"
  printf '#!/bin/sh\necho "viewer-exec $*"\n' > "$WORK/app/Contents/MacOS/Porthole"; chmod +x "$WORK/app/Contents/MacOS/Porthole"
  export HOME="$WORK/home"
}
launch() {  # stdin = answers
  run env PORTHOLE_PROTOCOL=1 DOCKER_HOST=tcp://192.0.2.1:2376 THUNDERBIRD_NO_RECOVER=1 \
      PORTHOLE_READY_TRIES=1 "$R/bin/thunderbird"
}

@test "under the viewer the launcher ends with ready, not by exec'ing the viewer" {
  app; launch </dev/null
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *'{"t":"ready","socket":"'*'thunderbird-xpra.sock"'* ]] || return 1
  [[ "$output" != *"viewer-exec"* ]] || return 1
}

@test "a launch says what it's doing from its first line, so its window is never blank" {
  app; launch </dev/null
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  first=$(printf '%s\n' "$output" | grep '^{' | head -n 1)
  [[ "$first" == '{"t":"step","text":"Checking Container Tools","routine":true}' ]] || { echo "$output"; return 1; }
  [[ "$output" == *'{"t":"step","text":"Starting Linux Thunderbird","routine":true}'*'"t":"ready"'* ]] || { echo "$output"; return 1; }
}

@test "a healthy launch doesn't go looking for a full disk" {
  app; launch </dev/null
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  ! grep -q '^docker logs' "$STUB_LOG" || return 1
  [ "$(grep -c '^docker exec .*python3' "$STUB_LOG")" -eq 1 ] || return 1
}

@test "the viewer hears the launcher end even while its bridges keep running" {
  app; export S6_STUB_SLEEP=8
  t0=$(date +%s)
  out=$(env PORTHOLE_PROTOCOL=1 DOCKER_HOST=tcp://192.0.2.1:2376 THUNDERBIRD_NO_RECOVER=1 PORTHOLE_READY_TRIES=1 "$R/bin/thunderbird" 2>/dev/null </dev/null)
  [ $(( $(date +%s) - t0 )) -lt 5 ] || return 1
  [[ "$out" == *'"t":"ready"'* ]] || return 1
}

@test "every stdout line under the viewer is a protocol message" {
  app
  out=$(env PORTHOLE_PROTOCOL=1 DOCKER_HOST=tcp://192.0.2.1:2376 THUNDERBIRD_NO_RECOVER=1 PORTHOLE_READY_TRIES=1 "$R/bin/thunderbird" 2>/dev/null </dev/null)
  printf '%s\n' "$out" | while IFS= read -r l; do case "$l" in '{"t":'*) ;; *) echo "stray: $l"; exit 1 ;; esac; done
}

@test "a failure is an error message, not a dialog" {
  app; export PORTHOLE_BIN="$WORK/failing-porthole"
  printf '#!/bin/sh\necho "boom detail" >&2\nexit 1\n' > "$PORTHOLE_BIN"; chmod +x "$PORTHOLE_BIN"
  launch </dev/null
  [ "$status" -ne 0 ]
  [[ "$output" == *'"t":"error"'*'boom detail'* ]] || return 1
  ! grep -q osascript "$STUB_LOG" || return 1
}

@test "an error porthole up already reported (exit 3) is not reported twice" {
  app; export PORTHOLE_BIN="$WORK/short-porthole"
  printf '#!/bin/sh\necho %s\nexit 3\n' "'{\"t\":\"error\",\"text\":\"short\",\"detail\":\"\"}'" > "$PORTHOLE_BIN"; chmod +x "$PORTHOLE_BIN"
  launch </dev/null
  [ "$status" -ne 0 ]
  [ "$(printf '%s\n' "$output" | grep -c '"t":"error"')" -eq 1 ]
}

@test "launch leaves other apps and trial profiles alone even without installed presets" {
  app
  printf 'oldapp-gui-data oldapp\nclion-trial-gui-data clion-trial\nthunderbird-gui-data thunderbird\n' > "$STUB_DIR/docker-volumes"
  launch <<'EOF'
{"t":"answer","id":"orphan-oldapp-gui-data","choice":"Delete"}
EOF
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" != *'"t":"ask"'* ]] || { echo "$output"; return 1; }
  if grep -q '^docker volume ' "$STUB_LOG"; then return 1; fi
}

@test "a container crash-looping on a full disk is reported as such" {
  app; echo 'OSError: [Errno 28] No space left on device' > "$STUB_DIR/docker-logs"
  printf '1\n' > "$STUB_DIR/docker-exec-fails"
  launch </dev/null
  [[ "$output" == *'"t":"error"'*'out of disk space'* ]] || return 1
}

# An install prepares the app ahead of its launch: the VM, then the image, and nothing that needs the
# app's window or an answer -- no xpra, no viewer, no questions.
@test "--prepare checks the VM, builds the image only, and says prepared" {
  app
  printf 'oldapp-gui-data oldapp\n' > "$STUB_DIR/docker-volumes"
  export PORTHOLE_LOG="$WORK/porthole.log"
  run env PORTHOLE_PROTOCOL=1 DOCKER_HOST=tcp://192.0.2.1:2376 THUNDERBIRD_NO_RECOVER=1 \
      PORTHOLE_READY_TRIES=1 "$R/bin/thunderbird" --prepare </dev/null
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q '^porthole up --image-only .*/Contents/Resources/thunderbird.container$' "$PORTHOLE_LOG" || { cat "$PORTHOLE_LOG"; return 1; }
  [ "$(printf '%s\n' "$output" | grep '^{' | tail -n 1)" = '{"t":"prepared"}' ] || { echo "$output"; return 1; }
  [[ "$output" != *'"t":"ask"'* ]] || return 1
  [[ "$output" != *'"t":"ready"'* ]] || return 1
  ! grep -q 'xpra\|socat' "$STUB_LOG" || { cat "$STUB_LOG"; return 1; }
}

a11y_app() {  # a materialized-style root around a generated launcher for an accessible preset
  _g="$WORK/gen"; mkdir -p "$_g"
  printf 'APP=Demo\nAPT_PKGS=demo-pkg\nUPDATE=float\nLIFECYCLE=ondemand\nDATADIR=/home/demo/.config/Demo\nUSER=demo\nACCESSIBILITY=yes\n' > "$_g/demo.conf"
  "$ENGINE/bin/generate-viewer" "$_g/demo.conf" --out "$_g" >/dev/null
  # As the launcher finds its own root (cd && pwd): a TMPDIR ending in / would leave // in it.
  R="$WORK/app/Contents/Resources"; mkdir -p "$R/bin"; R=$(cd "$R" && pwd)
  cp "$_g/bin/demo" "$ENGINE/bin/porthole-say.sh" "$R/bin/"; cp "$_g/demo.container" "$R/"
  export HOME="$WORK/home" PORTHOLE_LOG="$WORK/porthole.log"
}

@test "--prepare primes an accessibility preset and says so" {
  a11y_app
  run env PORTHOLE_PROTOCOL=1 DEMO_NO_RECOVER=1 "$R/bin/demo" --prepare </dev/null
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(sed -n 1p "$PORTHOLE_LOG")" = "porthole up --image-only $R/demo.container" ] || { cat "$PORTHOLE_LOG"; return 1; }
  [ "$(sed -n 2p "$PORTHOLE_LOG")" = "porthole prime-a11y $R/demo.container" ] || { cat "$PORTHOLE_LOG"; return 1; }
  msgs=$(printf '%s\n' "$output" | grep '^{')
  [ "$(printf '%s\n' "$msgs" | tail -n 2)" = '{"t":"step","text":"Getting Linux Demo ready for VoiceOver…"}
{"t":"prepared"}' ] || { echo "$output"; return 1; }
}

@test "--prepare goes on when priming fails" {
  a11y_app; echo 4 > "$STUB_DIR/porthole-prime-exit"
  run env PORTHOLE_PROTOCOL=1 DEMO_NO_RECOVER=1 "$R/bin/demo" --prepare </dev/null
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(printf '%s\n' "$output" | grep '^{' | tail -n 1)" = '{"t":"prepared"}' ] || { echo "$output"; return 1; }
  [[ "$output" != *'"t":"error"'* ]] || { echo "$output"; return 1; }
}

@test "--prepare does not prime other presets" {
  app; export PORTHOLE_LOG="$WORK/porthole.log"
  run env PORTHOLE_PROTOCOL=1 THUNDERBIRD_NO_RECOVER=1 "$R/bin/thunderbird" --prepare </dev/null
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  ! grep -q prime-a11y "$PORTHOLE_LOG" || { cat "$PORTHOLE_LOG"; return 1; }
  [[ "$output" != *'VoiceOver'* ]] || { echo "$output"; return 1; }
}

@test "ready names the image the app is running" {
  app; echo sha256:running > "$STUB_DIR/docker-image-id"
  launch </dev/null
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *'"image":"sha256:running"}'* ]] || { echo "$output"; return 1; }
}

@test "a launch logs its stages, so a slow one can be timed afterwards" {
  app; launch </dev/null
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  marks=$(sed -n 's/^logger -t porthole thunderbird: //p' "$STUB_LOG")
  for m in 'launch: start' 'step: Checking Container Tools' 'docker: ready' 'up: start' 'up: done (0)' \
           'xpra: accepting' 'ready'; do
    printf '%s\n' "$marks" | grep -qx "$m" || { echo "missing: $m"; echo "$marks"; return 1; }
  done
  [ "$(printf '%s\n' "$marks" | head -n 1)" = 'launch: start' ] || { echo "$marks"; return 1; }
  [ "$(printf '%s\n' "$marks" | tail -n 1)" = 'ready' ] || { echo "$marks"; return 1; }
}

@test "only the launcher's own two steps are routine" {
  app; launch </dev/null
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  routine=$(printf '%s\n' "$output" | grep '"routine":true')
  [ "$(printf '%s\n' "$routine" | wc -l | tr -d ' ')" = 2 ] || { echo "$output"; return 1; }
  ! printf '%s\n' "$routine" | grep -v -e '"text":"Checking Container Tools"' -e '"text":"Starting Linux Thunderbird"' || false
}

@test "starting the Docker VM is real work, not a routine step" {
  app; mkdir -p "$WORK/vm"
  printf '#!/bin/sh\ncase "$1" in status) [ -f "%s/up" ] && echo running || echo stopped ;; start) touch "%s/up" ;; esac\n' \
    "$WORK/vm" "$WORK/vm" > "$WORK/vm/docker-machine-ctl"; chmod +x "$WORK/vm/docker-machine-ctl"
  run env DOCKER_HOST= PATH="$WORK/vm:$PATH" PORTHOLE_PROTOCOL=1 THUNDERBIRD_NO_RECOVER=1 \
      PORTHOLE_READY_TRIES=1 "$R/bin/thunderbird" </dev/null
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *'{"t":"step","text":"Starting the Docker VM"}'* ]] || { echo "$output"; return 1; }
}

@test "the network and socket overrides reach up and the viewer" {
  a11y_app
  cat > "$WORK/viewer" <<'SH'
#!/bin/sh
printf 'VIEWER args=%s a11y=%s menu=%s\n' "$*" "${PORTHOLE_A11Y_SOCK:-}" "${PORTHOLE_MENU_SOCK:-}" >> "$STUB_LOG"
SH
  cat > "$WORK/porthole-follow" <<'SH'
#!/bin/sh
printf 'FOLLOW %s\n' "$*" >> "$STUB_LOG"
SH
  cp "$PORTHOLE_BIN" "$WORK/porthole"; cp "$(command -v s6-ipcserver)" "$WORK/s6-ipcserver"
  chmod +x "$WORK/viewer" "$WORK/porthole-follow" "$WORK/porthole" "$WORK/s6-ipcserver"
  run env S6_STUB_SLEEP=1 DOCKER_HOST=tcp://192.0.2.1:2376 TMPDIR="$WORK" \
      DEMO_NO_RECOVER=1 PORTHOLE_READY_TRIES=1 PORTHOLE_BIN="$WORK/porthole" \
      DEMO_VIEWER_BIN="$WORK/viewer" DEMO_NETWORK=none DEMO_CONTAINER=demo-gui-check \
      DEMO_VOLUME=demo-check-profile PORTHOLE_A11Y_SOCK="$WORK/custom-a11y.sock" \
      "$R/bin/demo" </dev/null
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx "porthole up --network none $R/demo.container" "$PORTHOLE_LOG" || { cat "$PORTHOLE_LOG"; return 1; }
  grep -qF "s6-ipcserver -a 0600 $WORK/custom-a11y.sock docker exec -i demo-gui-check s6-ipcclient /run/user/1000/porthole-a11y.sock s6-ioconnect" "$STUB_LOG" || { cat "$STUB_LOG"; return 1; }
  _sd="$WORK/ph-$(printf '%s' demo-gui-check | cksum | cut -d' ' -f1)"
  grep -qF "VIEWER args=$_sd/demo-xpra.sock a11y=$WORK/custom-a11y.sock menu=$_sd/demo-menu.sock" "$STUB_LOG" || { cat "$STUB_LOG"; return 1; }
  ! grep -q '^FOLLOW ' "$STUB_LOG" || false
}

@test "a second instance's viewer dials its own accessibility bridge, never the app's" {
  a11y_app
  cat > "$WORK/viewer" <<'SH'
#!/bin/sh
printf 'VIEWER args=%s a11y=%s\n' "$*" "${PORTHOLE_A11Y_SOCK:-}" >> "$STUB_LOG"
SH
  cp "$PORTHOLE_BIN" "$WORK/porthole"; cp "$(command -v s6-ipcserver)" "$WORK/s6-ipcserver"
  chmod +x "$WORK/viewer" "$WORK/porthole" "$WORK/s6-ipcserver"
  run env -u PORTHOLE_A11Y_SOCK S6_STUB_SLEEP=1 DOCKER_HOST=tcp://192.0.2.1:2376 TMPDIR="$WORK" \
      DEMO_NO_RECOVER=1 PORTHOLE_READY_TRIES=1 PORTHOLE_BIN="$WORK/porthole" \
      DEMO_VIEWER_BIN="$WORK/viewer" DEMO_CONTAINER=demo-gui-check DEMO_VOLUME=demo-check-profile \
      "$R/bin/demo" </dev/null
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  _sd="$WORK/ph-$(printf '%s' demo-gui-check | cksum | cut -d' ' -f1)"
  grep -qF "s6-ipcserver -a 0600 $_sd/demo-a11y.sock docker exec -i demo-gui-check" "$STUB_LOG" || { cat "$STUB_LOG"; return 1; }
  grep -qF "VIEWER args=$_sd/demo-xpra.sock a11y=$_sd/demo-a11y.sock" "$STUB_LOG" || { cat "$STUB_LOG"; return 1; }
}

@test "a throwaway instance's sockets fit macOS's 104-byte socket path under a standard TMPDIR" {
  _g="$WORK/gen"; mkdir -p "$_g"
  printf 'APP="LibreOffice Writer"\nAPT_PKGS=demo-pkg\nUPDATE=float\nLIFECYCLE=ondemand\nDATADIR=/home/demo/.config/Demo\nUSER=demo\nACCESSIBILITY=yes\nAUDIO=yes\nCAMERA=yes\n' > "$_g/libreoffice-writer.conf"
  "$ENGINE/bin/generate-viewer" "$_g/libreoffice-writer.conf" --out "$_g" >/dev/null
  R="$WORK/app/Contents/Resources"; mkdir -p "$R/bin"
  cp "$_g/bin/libreoffice-writer" "$ENGINE/bin/porthole-say.sh" "$R/bin/"; cp "$_g/libreoffice-writer.container" "$R/"
  export HOME="$WORK/home" PORTHOLE_LOG="$WORK/porthole.log"
  printf '#!/bin/sh\nprintf "VIEWER %%s\\n" "$*" >> "$STUB_LOG"\nprintf "MENU %%s\\n" "${PORTHOLE_MENU_SOCK:-}" >> "$STUB_LOG"\n' > "$WORK/viewer"
  cp "$PORTHOLE_BIN" "$WORK/porthole"; cp "$(command -v s6-ipcserver)" "$WORK/s6-ipcserver"
  chmod +x "$WORK/viewer" "$WORK/porthole" "$WORK/s6-ipcserver"
  # A standard macOS TMPDIR is /var/folders/<2>/<30>/T: 48 characters.
  _base=$(mktemp -d /tmp/phs.XXXXXX)
  _t="$_base/"; while [ ${#_t} -lt 48 ]; do _t="${_t}x"; done
  mkdir -p "$_t"
  run env S6_STUB_SLEEP=1 DOCKER_HOST=tcp://192.0.2.1:2376 TMPDIR="$_t" \
      LIBREOFFICE_WRITER_NO_RECOVER=1 PORTHOLE_READY_TRIES=1 PORTHOLE_BIN="$WORK/porthole" \
      LIBREOFFICE_WRITER_VIEWER_BIN="$WORK/viewer" LIBREOFFICE_WRITER_CONTAINER=libreoffice-writer-gui-check \
      "$R/bin/libreoffice-writer" </dev/null
  rm -rf "$_base"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  _socks=$( { grep '^s6-ipcserver ' "$STUB_LOG" | sed -e 's/^s6-ipcserver //' -e 's/^-a 0600 //' | cut -d' ' -f1
              sed -n -e 's/^VIEWER //p' -e 's/^MENU //p' "$STUB_LOG"; } )
  [ "$(printf '%s\n' "$_socks" | grep -c .)" -ge 6 ] || { cat "$STUB_LOG"; return 1; }
  printf '%s\n' "$_socks" | while IFS= read -r _s; do
    case "$_s" in "$_t"/*) ;; *) echo "not under TMPDIR: $_s"; exit 1 ;; esac
    [ "${#_s}" -le 103 ] || { echo "too long (${#_s}): $_s"; exit 1; }
  done
}
