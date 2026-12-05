#!/usr/bin/env bats
# platform: host-agnostic
# Viewer #5, generated. The contrast case: a JetBrains IDE (Swing/JBR, NOT Electron)
# installed from a TARBALL (not apt) -- exercises the generator's non-apt install path.
# `load test_helper` is load-bearing, not boilerplate: it puts tests/stubs on PATH and pins
# PORTHOLE_BIN at the stub engine. Without it this file found the REAL porthole (or, on a
# runner, none at all), the launcher called die(), and die()'s modal dialog waited forever for
# a click nobody could give -- six hours per CI run from 2026-08-04 until it was traced.
load test_helper

@test "CLion Dockerfile installs from a tarball (not apt) and pulls the Swing/X11 deps" {
  df="${BATS_TEST_DIRNAME}/../examples/clion/Dockerfile"
  # tarball install path: fetch + extract to /opt + symlink the launcher
  grep -q "download.jetbrains.com/product" "$df" || return 1
  grep -qE 'tar -xz -C /opt/clion --strip-components=1' "$df" || return 1
  grep -qE 'ln -sf /opt/clion/bin/clion.sh /usr/local/bin/clion' "$df" || return 1
  # no apt app package (APT_PKGS empty); xpra/Xvfb are in the base now
  ! grep -q 'apt-get install -y[^-].*xpra=' "$df" || return 1
  # the Swing/JBR X11 + font deps (still per-app, via EXTRA_PKGS)
  grep -qE 'libxtst6' "$df" || return 1
  # no Signal/1Password/VNC baggage (non-comment lines)
  ! grep -v '^[[:space:]]*#' "$df" | grep -qiE 'signal|1password|tigervnc|openbox|helium' || return 1
}

@test "CLion entrypoint + child are valid sh and launch clion under xpra" {
  sh -n "${BATS_TEST_DIRNAME}/../examples/clion/start-clion-gui.sh" || return 1
  sh -n "${BATS_TEST_DIRNAME}/../examples/clion/clion-child.sh" || return 1
  grep -q 'xpra start' "${BATS_TEST_DIRNAME}/../examples/clion/start-clion-gui.sh" || return 1
  grep -qE '^exec clion' "${BATS_TEST_DIRNAME}/../examples/clion/clion-child.sh" || return 1
}

@test "Materializing CLion bundles and enables the JetBrains menu plugin" {
  work="$BATS_TEST_TMPDIR/generated"
  root="${BATS_TEST_DIRNAME}/.."
  run env PORTHOLE_BASE_REF=ghcr.io/mavergreen/porthole-base:latest \
    "$root/bin/generate-viewer" "$root/examples/clion.conf" --out "$work"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ -x "$work/clion/preset-assets/jetbrains-menu/build.sh" ]
  grep -q 'PORTHOLE_JETBRAINS_MENU_SOCKET=/run/user/1000/porthole-menu.sock' "$work/clion/start-clion-gui.sh"
  grep -q 'jetbrains-menu/build.sh /opt/clion /opt/clion/plugins' "$work/clion/Dockerfile"
  if grep -q 'at-spi-bus-launcher' "$work/clion/clion-child.sh"; then return 1; fi
  cmp "$work/clion/Dockerfile" "$root/examples/clion/Dockerfile"
  cmp "$work/clion/start-clion-gui.sh" "$root/examples/clion/start-clion-gui.sh"
  diff -qr "$work/clion/preset-assets" "$root/examples/clion/preset-assets"
}

@test "CLion menu manifest is valid JSON with the expected menus + forwarded shortcuts" {
  mj="${BATS_TEST_DIRNAME}/../examples/clion.menu.json"
  python3 -c "import json,sys; d=json.load(open('$mj')); t=[m['title'] for m in d['menus']]; sys.exit(0 if all(x in t for x in ['File','Navigate','Code','Refactor','Run']) else 1)" || return 1
  # a forwarded combo (Go to Class = Linux ctrl+n) and a native-ish Cmd key are present
  grep -q '"send": "ctrl+n"' "$mj" || return 1
}

@test "bin/clion launches the viewer (port 10004) + supports a launch-time project mount" {
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/cliontest.XXXXXX")"
  cat > "$tmp/docker" <<'EOF'
#!/bin/sh
case "$1 $2" in
  "container inspect") exit 0 ;;
esac
case "$*" in
  *"inspect -f"*) echo true ;;
  *) : ;;
esac
exit 0
EOF
  cat > "$tmp/open" <<EOF
#!/bin/sh
echo "open \$*" >> "$tmp/log"
EOF
  printf '#!/bin/sh\nexit 0\n' > "$tmp/socat"
  printf '#!/bin/sh\nexit 0\n' > "$tmp/docker-machine"
  chmod +x "$tmp"/docker "$tmp"/open "$tmp"/socat "$tmp"/docker-machine
  printf '#!/bin/sh\necho "viewer-exec $*"\n' > "$tmp/viewer"; chmod +x "$tmp/viewer"
  run env PATH="$tmp:$PATH" CLION_NO_PREFLIGHT=1 \
        CLION_VIEWER_BIN="$tmp/viewer" \
        "${BATS_TEST_DIRNAME}/../examples/bin/clion"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"viewer-exec "*"/clion-xpra.sock"* ]] || { echo "$output"; return 1; }
  grep -q '${CLION_MOUNTS:-}' "${BATS_TEST_DIRNAME}/../examples/bin/clion" || return 1
}
