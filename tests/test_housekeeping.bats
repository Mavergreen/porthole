#!/usr/bin/env bats
# platform: macOS-only -- forget's prompt is driven through BSD script(1) for a terminal
# Housekeeping: only Porthole-labeled objects, only disposables, never data (except `forget --delete-data`).
load test_helper
REPO="$BATS_TEST_DIRNAME/.."

# State: $FAKE/containers "name slug status", $FAKE/images "id slug dangling", $FAKE/volumes "name slug";
# slug "-" = unlabeled. Filters understood: label=dev.mavergreen.porthole.slug[=S], status=S, dangling=true.
hk_docker() {
  FAKE="$WORK/fake"; mkdir -p "$FAKE" "$WORK/bin"; : > "$FAKE/containers"; : > "$FAKE/images"; : > "$FAKE/volumes"
  export FAKE
  cat > "$WORK/bin/docker" <<'EOF'
#!/bin/sh
printf 'docker %s\n' "$*" >> "$STUB_LOG"
[ -f "$FAKE/down" ] && exit 1
lab= stat= dang=
scan() { while [ $# -gt 0 ]; do
  case "$1" in --filter) case "$2" in
      label=dev.mavergreen.porthole.slug=*) lab=${2#*slug=} ;;
      label=dev.mavergreen.porthole.slug) lab='*' ;;
      status=*) stat="$stat ${2#status=} " ;;
      dangling=true) dang=1 ;;
    esac; shift 2 ;; *) shift ;; esac; done; }
m() { [ -n "$lab" ] && [ "$1" != - ] && { [ "$lab" = '*' ] || [ "$lab" = "$1" ]; }; }
del() { grep -v "^$2 " "$FAKE/$1" > "$FAKE/$1.t" || true; mv "$FAKE/$1.t" "$FAKE/$1"; }
scan "$@"
case "$1 $2" in
  "info "*) exit 0 ;;
  "ps -a"|"ps -aq")
    while read -r n s st; do m "$s" || continue
      [ -z "$stat" ] || case "$stat" in *" $st "*) ;; *) continue ;; esac
      case "$2" in -aq) echo "$n" ;; *) echo "$n $s" ;; esac
    done < "$FAKE/containers" ;;
  "images -q") if [ -z "$lab" ]; then head -1 "$FAKE/images" | cut -d' ' -f1; else while read -r i s d; do m "$s" && echo "$i"; done < "$FAKE/images"; fi ;;
  "volume inspect")
    eval "_v=\${$#}"
    case "$*" in
      *porthole.name*) awk -F '\t' -v v="$_v" '$1 == v { print $2 }' "$FAKE/volnames" 2>/dev/null ;;
      *porthole.slug*) awk -v v="$_v" '$1 == v { print $2 }' "$FAKE/volumes" ;;
    esac ;;
  "run --rm") case "$*" in *"--entrypoint du"*)
      [ -f "$FAKE/du-sleep" ] && exec sleep "$(cat "$FAKE/du-sleep")"   # a hung client: one process, never answers
      [ -f "$FAKE/du" ] || exit 1; printf '%s\t/v\n' "$(cat "$FAKE/du")"
      [ -f "$FAKE/du-partial" ] && exit 1; exit 0 ;; esac ;;
  "image prune") while read -r i s d; do m "$s" && [ "$d" = 1 ] && del images "$i"; done < "$FAKE/images"; exit 0 ;;
  "volume ls") while read -r n s; do m "$s" && echo "$n"; done < "$FAKE/volumes" ;;
  "volume rm") del volumes "$3" ;;
  "rm -f"|"rm "*) eval "_n=\${$#}"; del containers "$_n" ;;
  "rmi -f") del images "$3" ;;
esac
exit 0
EOF
  chmod +x "$WORK/bin/docker"; export PATH="$WORK/bin:$PATH"
}

@test "cleanup removes stopped leftovers and dangling images of Porthole's, and nothing else" {
  hk_docker
  printf 'demo-gui demo exited\nold_step demo exited\nlive demo running\nclodefd - exited\n' > "$FAKE/containers"
  printf 'aaa demo 1\nbbb demo 0\nccc - 1\n' > "$FAKE/images"
  printf 'demo-gui-data demo\n' > "$FAKE/volumes"
  run sh -c 'PORTHOLE_LIB=1 PORTHOLE_SELF="$1"; . "$1"; porthole_cleanup' _ "$REPO/bin/porthole"
  grep -q '^demo-gui ' "$FAKE/containers"      # the app's own container stays (up recreates or starts it)
  ! grep -q '^old_step ' "$FAKE/containers" || return 1   # a stopped labeled leftover goes
  grep -q '^live ' "$FAKE/containers"          # running: never
  grep -q '^clodefd ' "$FAKE/containers"       # unlabeled: never
  ! grep -q '^aaa ' "$FAKE/images" || return 1   # dangling labeled image goes
  grep -q '^bbb ' "$FAKE/images"; grep -q '^ccc ' "$FAKE/images"
  grep -q '^demo-gui-data ' "$FAKE/volumes"    # data: never
}

@test "an unlabeled container or volume with a Porthole-looking name is never touched" {
  hk_docker
  printf 'legacy-gui - exited\n' > "$FAKE/containers"; printf 'legacy-gui-data -\n' > "$FAKE/volumes"
  run sh -c 'PORTHOLE_LIB=1 PORTHOLE_SELF="$1"; . "$1"; porthole_cleanup' _ "$REPO/bin/porthole"
  grep -q '^legacy-gui ' "$FAKE/containers"; grep -q '^legacy-gui-data ' "$FAKE/volumes"
}

state_demo() {
  printf 'demo-gui demo running\nother-gui other running\n' > "$FAKE/containers"
  printf 'img1 demo 0\nimg2 other 0\n' > "$FAKE/images"
  printf 'demo-gui-data demo\nother-gui-data other\n' > "$FAKE/volumes"
}

@test "forget --keep-data removes the app's containers and images, keeps its data" {
  hk_docker; state_demo
  run "$REPO/bin/porthole" forget demo --keep-data
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  ! grep -q '^demo-gui ' "$FAKE/containers" || return 1; ! grep -q '^img1 ' "$FAKE/images" || return 1
  grep -q '^demo-gui-data ' "$FAKE/volumes"
  grep -q '^other-gui ' "$FAKE/containers"; grep -q '^other-gui-data ' "$FAKE/volumes"
}

@test "forget --delete-data also deletes the app's data volumes, and only its" {
  hk_docker; state_demo
  run "$REPO/bin/porthole" forget demo --delete-data
  [ "$status" -eq 0 ] || false
  ! grep -q '^demo-gui-data ' "$FAKE/volumes" || return 1; grep -q '^other-gui-data ' "$FAKE/volumes"
}

@test "forget --delete-data removes the structure volume" {
  hk_docker; state_demo
  printf 'demo-a11y demo\n' >> "$FAKE/volumes"
  run "$REPO/bin/porthole" forget demo --delete-data
  [ "$status" -eq 0 ] || false
  ! grep -q '^demo-a11y ' "$FAKE/volumes" || return 1; grep -q '^other-gui-data ' "$FAKE/volumes"
}

@test "forget --delete-data removes the check-profile volume" {
  hk_docker; state_demo
  printf 'demo-check-profile demo\n' >> "$FAKE/volumes"
  run "$REPO/bin/porthole" forget demo --delete-data
  [ "$status" -eq 0 ] || false
  ! grep -q '^demo-check-profile ' "$FAKE/volumes" || return 1; grep -q '^other-gui-data ' "$FAKE/volumes"
}

@test "cleanup removes stopped porthole.check=1 leftovers without removing check-profile" {
  hk_docker
  cat > "$WORK/bin/docker.wrap" <<'EOF'
#!/bin/sh
case "$*" in
  *"label=porthole.check=1"*)
    printf 'docker %s\n' "$*" >> "$STUB_LOG"
    # As docker answers: -q lists IDs, --format {{.Names}} names.
    case "$1 $2" in
      "ps -aq") [ -f "$FAKE/check-ctr" ] && sed 's/^/c0ffee-/' "$FAKE/check-ctr" ;;
      "ps -a") case "$*" in *"--format {{.Names}}"*) [ -f "$FAKE/check-ctr" ] && cat "$FAKE/check-ctr" ;; esac ;;
      "ps -q")  [ -f "$FAKE/check-running" ] && sed 's/^/c0ffee-/' "$FAKE/check-running" ;;
      "volume ls") [ -f "$FAKE/check-vol" ] && cat "$FAKE/check-vol" ;;
    esac
    exit 0 ;;
esac
exec "$(dirname "$0")/docker.orig" "$@"
EOF
  mv "$WORK/bin/docker" "$WORK/bin/docker.orig"
  mv "$WORK/bin/docker.wrap" "$WORK/bin/docker"
  chmod +x "$WORK/bin/docker"
  printf 'demo-gui-check\nother-gui-check\n' > "$FAKE/check-ctr"
  echo "demo-check-empty-123" > "$FAKE/check-vol"
  printf 'demo-check-empty-123 demo\ndemo-check-profile demo\n' > "$FAKE/volumes"
  run sh -c 'PORTHOLE_LIB=1 PORTHOLE_SELF="$1"; . "$1"; porthole_cleanup' _ "$REPO/bin/porthole"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'docker rm -f demo-gui-check' "$STUB_LOG" || { cat "$STUB_LOG"; return 1; }
  grep -qx 'docker rm -f other-gui-check' "$STUB_LOG" || { cat "$STUB_LOG"; return 1; }
  ! grep -q '^demo-check-empty-123 ' "$FAKE/volumes" || false
  grep -q '^demo-check-profile ' "$FAKE/volumes" || false
}

@test "cleanup never removes a labelled container or volume whose name is not a throwaway's" {
  hk_docker
  cat > "$WORK/bin/docker.wrap" <<'EOF'
#!/bin/sh
case "$*" in
  *"label=porthole.check=1"*)
    printf 'docker %s\n' "$*" >> "$STUB_LOG"
    case "$1 $2" in
      "ps -a") case "$*" in *"--format {{.Names}}"*) cat "$FAKE/check-ctr" ;; esac ;;
      "volume ls") cat "$FAKE/check-vol" ;;
    esac
    exit 0 ;;
esac
exec "$(dirname "$0")/docker.orig" "$@"
EOF
  mv "$WORK/bin/docker" "$WORK/bin/docker.orig"
  mv "$WORK/bin/docker.wrap" "$WORK/bin/docker"
  chmod +x "$WORK/bin/docker"
  printf 'demo-gui\ndemo-gui-check\ndemo-gui-check-copy\n' > "$FAKE/check-ctr"
  printf 'demo-gui-data\ndemo-check-offline-123\ndemo-check-empty-9\ndemo-cfg-check\n' > "$FAKE/check-vol"
  printf 'demo-gui-data demo\ndemo-check-offline-123 demo\ndemo-check-empty-9 demo\ndemo-cfg-check demo\n' > "$FAKE/volumes"
  run sh -c 'PORTHOLE_LIB=1 PORTHOLE_SELF="$1"; . "$1"; porthole_cleanup' _ "$REPO/bin/porthole"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  ! grep -q 'docker rm .* demo-gui$' "$STUB_LOG" || false
  grep -qx 'docker rm -f demo-gui-check' "$STUB_LOG" || { cat "$STUB_LOG"; return 1; }
  grep -qx 'docker rm -f demo-gui-check-copy' "$STUB_LOG" || { cat "$STUB_LOG"; return 1; }
  grep -q '^demo-gui-data ' "$FAKE/volumes" || false
  ! grep -q '^demo-check-offline-123 ' "$FAKE/volumes" || false
  ! grep -q '^demo-check-empty-9 ' "$FAKE/volumes" || false
  ! grep -q '^demo-cfg-check ' "$FAKE/volumes" || false
}

@test "cleanup spares the stopped check container it is told to keep" {
  hk_docker
  cat > "$WORK/bin/docker.wrap" <<'EOF'
#!/bin/sh
case "$*" in
  *"label=porthole.check=1"*)
    printf 'docker %s\n' "$*" >> "$STUB_LOG"
    # As docker answers: -q lists IDs, --format {{.Names}} names.
    case "$1 $2" in
      "ps -aq") sed 's/^/c0ffee-/' "$FAKE/check-ctr" ;;
      "ps -a") case "$*" in *"--format {{.Names}}"*) cat "$FAKE/check-ctr" ;; esac ;;
    esac
    exit 0 ;;
esac
exec "$(dirname "$0")/docker.orig" "$@"
EOF
  mv "$WORK/bin/docker" "$WORK/bin/docker.orig"
  mv "$WORK/bin/docker.wrap" "$WORK/bin/docker"
  chmod +x "$WORK/bin/docker"
  printf 'demo-gui-check\nother-gui-check\n' > "$FAKE/check-ctr"
  run sh -c 'PORTHOLE_LIB=1 PORTHOLE_SELF="$1"; . "$1"; porthole_cleanup demo-gui-check' _ "$REPO/bin/porthole"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -qx 'docker rm -f other-gui-check' "$STUB_LOG" || { cat "$STUB_LOG"; return 1; }
  ! grep -q 'docker rm -f demo-gui-check' "$STUB_LOG" || false
}

@test "forget with no flag and no terminal keeps the data" {
  hk_docker; state_demo
  run "$REPO/bin/porthole" forget demo </dev/null
  [ "$status" -eq 0 ] || false
  grep -q '^demo-gui-data ' "$FAKE/volumes"
}

@test "forget when Docker is unreachable removes nothing and still succeeds" {
  hk_docker; state_demo; : > "$FAKE/down"
  run "$REPO/bin/porthole" forget demo --delete-data
  [ "$status" -eq 0 ] || false
  [[ "$output" == *"Docker isn't reachable"* ]] || return 1
  grep -q '^demo-gui-data ' "$FAKE/volumes"
}

@test "forget without a slug is a usage error" {
  hk_docker
  run "$REPO/bin/porthole" forget
  [ "$status" -eq 2 ]
}

@test "describe-data names a volume by its app and measures it" {
  hk_docker; printf 'img1 demo 0\n' > "$FAKE/images"; printf 'demo-gui-data demo\n' > "$FAKE/volumes"
  printf 'demo-gui-data\tLinux Demo\n' > "$FAKE/volnames"; echo 1258291 > "$FAKE/du"
  run "$REPO/bin/porthole" describe-data demo-gui-data
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$output" = "$(printf 'Linux Demo\t1.2 GB')" ]
}

@test "describe-data: an unnamed volume falls back to its slug; an unmeasurable one has no size" {
  hk_docker; printf 'demo-gui-data demo\n' > "$FAKE/volumes"          # no volnames, no images, no du
  run "$REPO/bin/porthole" describe-data demo-gui-data
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$output" = "$(printf 'demo\t')" ]
}

@test "describe-data: small data is shown in MB" {
  hk_docker; printf 'img1 demo 0\n' > "$FAKE/images"; printf 'demo-gui-data demo\n' > "$FAKE/volumes"; echo 348160 > "$FAKE/du"
  run "$REPO/bin/porthole" describe-data demo-gui-data
  [ "$output" = "$(printf 'demo\t340 MB')" ]
}

@test "forget at a terminal asks about the app by name and size" {
  hk_docker; state_demo; printf 'demo-gui-data\tLinux Demo\n' > "$FAKE/volnames"; echo 1258291 > "$FAKE/du"
  out=$(printf 'n\n' | script -q /dev/null "$REPO/bin/porthole" forget demo 2>&1)
  [[ "$out" == *"Delete Linux Demo's data (1.2 GB)? [y/N]"* ]] || { echo "$out"; return 1; }
  grep -q '^demo-gui-data ' "$FAKE/volumes"
}

@test "describe-data gives up on a slow measurement instead of holding up a launch" {
  hk_docker; printf 'img1 demo 0\n' > "$FAKE/images"; printf 'demo-gui-data demo\n' > "$FAKE/volumes"
  echo 1258291 > "$FAKE/du"; echo 20 > "$FAKE/du-sleep"
  t0=$(date +%s)
  run env PORTHOLE_DU_TIMEOUT=1 "$REPO/bin/porthole" describe-data demo-gui-data
  [ $(( $(date +%s) - t0 )) -lt 5 ] || return 1
  [ "$output" = "$(printf 'demo\t')" ]
}

@test "describe-data measures as root and trusts only a du that finished cleanly" {
  hk_docker; printf 'img1 demo 0\n' > "$FAKE/images"; printf 'demo-gui-data demo\n' > "$FAKE/volumes"
  echo 1258291 > "$FAKE/du"; : > "$FAKE/du-partial"
  run "$REPO/bin/porthole" describe-data demo-gui-data
  [ "$output" = "$(printf 'demo\t')" ] || { echo "$output"; return 1; }
  grep -q '^docker run --rm --sig-proxy=false -u 0 ' "$STUB_LOG"
}

@test "forget measures the data only when it will ask about it" {
  hk_docker; state_demo; echo 1258291 > "$FAKE/du"
  run "$REPO/bin/porthole" forget demo --keep-data
  run "$REPO/bin/porthole" forget other --delete-data
  run "$REPO/bin/porthole" forget demo </dev/null
  ! grep -q '^docker run --rm' "$STUB_LOG" || return 1
}
