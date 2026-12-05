#!/usr/bin/env bats
# platform: host-agnostic -- synthetic Fusion and VM boundaries
setup() {
  W=$(mktemp -d "${TMPDIR:-/tmp}/pmfiles.XXXXXX")
  export TEST_MAC_FILES_STATE="$W" PATH="$W/bin:$PATH"
  mkdir -p "$W/bin" "$W/store with spaces/machines/demo"; touch "$W/store with spaces/machines/demo/demo.vmx"
  export PORTHOLE_VMRUN="$W/bin/vmrun"
  unset PORTHOLE_MACHINE DOCKER_HOST DOCKER_CONTEXT
  cat > "$W/bin/docker" <<'STUB'
#!/bin/sh
[ "$1" = context ] && echo tcp://192.0.2.8:2376
STUB
  cat > "$W/bin/docker-machine" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$TEST_MAC_FILES_STATE/machine.log"
case "$1" in
  ls) echo demo ;;
  url) echo tcp://192.0.2.8:2376 ;;
  inspect) case "$*" in *DriverName*) echo "${TEST_DRIVER:-vmwarefusion}" ;; *StorePath*) echo "$TEST_MAC_FILES_STATE/store with spaces" ;; *MachineName*) echo demo ;; esac ;;
  ssh)
    case "$3" in
      *'findmnt'*) [ -e "$TEST_MAC_FILES_STATE/mounted" ] ;;
      *'vmhgfs-fuse'*) [ -z "${TEST_MOUNT_FAIL:-}" ] && touch "$TEST_MAC_FILES_STATE/mounted" ;;
      *) exit 93 ;;
    esac ;;
  *) exit 92 ;;
esac
STUB
  cat > "$W/bin/vmrun" <<'STUB'
#!/bin/sh
printf '<%s>' "$@" >> "$TEST_MAC_FILES_STATE/vmrun.log"
printf '\n' >> "$TEST_MAC_FILES_STATE/vmrun.log"
[ "$2" = "$TEST_MAC_FILES_STATE/store with spaces/machines/demo/demo.vmx" ] || exit 91
STUB
  chmod +x "$W/bin/"*
  TOOL="$BATS_TEST_DIRNAME/../bin/porthole-mac-files"
}
teardown() { rm -rf "$W"; }
@test "ensure discovers endpoint and quotes the provider VMX path" {
  run sh "$TOOL" ensure
  [ "$status" -eq 0 ]; [ "$output" = /mnt/porthole-mac ]
  [ -e "$W/mounted" ]
  /usr/bin/grep -F '<addSharedFolder><' "$W/vmrun.log"
  /usr/bin/grep -F '<porthole-mac></>' "$W/vmrun.log"
}
@test "healthy mount is reused without changing any shares" {
  touch "$W/mounted"
  run sh "$TOOL" ensure
  [ "$status" -eq 0 ]; [ "$output" = /mnt/porthole-mac ]
  [ ! -e "$W/vmrun.log" ]
}
@test "status never creates shares or mounts" {
  run sh "$TOOL" status
  [ "$status" -ne 0 ]; [ ! -e "$W/vmrun.log" ]; [ ! -e "$W/mounted" ]
}
@test "failed mount never returns a successful path" {
  export TEST_MOUNT_FAIL=1
  run sh "$TOOL" ensure
  [ "$status" -ne 0 ]; [[ "$output" != /mnt/porthole-mac ]]
}
@test "unsupported provider fails explicitly before mutations" {
  export TEST_DRIVER=virtualbox
  run sh "$TOOL" ensure
  [ "$status" -ne 0 ]; [[ "$output" == *unsupported* ]]; [ ! -e "$W/vmrun.log" ]
}
@test "invalid operation and machine name rejected before SSH" {
  run sh "$TOOL" delete
  [ "$status" -eq 2 ]; [ ! -e "$W/machine.log" ]
  export PORTHOLE_MACHINE='demo; touch nope'
  run sh "$TOOL" ensure
  [ "$status" -eq 2 ]; [ ! -e "$W/machine.log" ]
}

@test "explicit VM override must match selected Docker endpoint before SSH" {
  touch "$W/mounted"
  export PORTHOLE_MACHINE=demo DOCKER_HOST=tcp://192.0.2.99:2376
  run sh "$TOOL" ensure
  [ "$status" -ne 0 ]; [[ "$output" == *endpoint* ]]
  [ ! -e "$W/vmrun.log" ]
  if /usr/bin/grep '^ssh ' "$W/machine.log"; then return 1; fi
}
