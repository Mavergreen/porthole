#!/usr/bin/env bats
# platform: host-agnostic
# Viewer #3, generated. Proves the generator handles a Gecko/GTK, Debian-native app
# (no third-party apt repo, no Electron sandbox flag) -- not just the Signal mold.

@test "Thunderbird Dockerfile installs thunderbird from the base distro (no third-party apt repo)" {
  df="${BATS_TEST_DIRNAME}/../examples/thunderbird/Dockerfile"
  grep -qE 'apt-get install -y --no-install-recommends thunderbird' "$df" || return 1   # xpra/Xvfb are in the base
  grep -q 'FROM ghcr.io/mavergreen/porthole-base' "$df" || return 1
  # base-distro path: no per-app apt key fetch or sources.list.d entry
  ! grep -q 'sources.list.d/thunderbird' "$df" || return 1
  ! grep -qi 'keyrings/thunderbird-desktop' "$df" || return 1
  # no Signal/1Password/VNC baggage (non-comment lines only)
  ! grep -v '^[[:space:]]*#' "$df" | grep -qiE 'signal|1password|tigervnc|openbox|cups' || return 1
}

@test "Thunderbird entrypoint + child are valid sh and launch thunderbird under xpra" {
  sh -n "${BATS_TEST_DIRNAME}/../examples/thunderbird/start-thunderbird-gui.sh" || return 1
  sh -n "${BATS_TEST_DIRNAME}/../examples/thunderbird/thunderbird-child.sh" || return 1
  grep -q 'xpra start' "${BATS_TEST_DIRNAME}/../examples/thunderbird/start-thunderbird-gui.sh" || return 1
  grep -q 'exec /usr/local/bin/porthole-thunderbird' "${BATS_TEST_DIRNAME}/../examples/thunderbird/thunderbird-child.sh" || return 1
  # GTK app: no Electron --no-sandbox flag on the actual exec line (comments may mention it)
  ! grep '^[[:space:]]*exec ' "${BATS_TEST_DIRNAME}/../examples/thunderbird/thunderbird-child.sh" \
      | grep -q -- '--no-sandbox' || return 1
}

@test "bin/thunderbird launches the viewer pointed at the xpra tunnel (port 10002)" {
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/tbtest.XXXXXX")"
  cat > "$tmp/docker" <<'EOF'
#!/bin/sh
case "$1 $2" in
  "container inspect") exit 0 ;;
esac
case "$*" in
  *"inspect -f"*) echo true ;;
  *"ps -eo args"*) exit 0 ;;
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
  run env PATH="$tmp:$PATH" THUNDERBIRD_NO_PREFLIGHT=1 \
        PORTHOLE_BIN="${BATS_TEST_DIRNAME}/stubs/porthole" \
        THUNDERBIRD_VIEWER_BIN="$tmp/viewer" \
        "${BATS_TEST_DIRNAME}/../examples/bin/thunderbird"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  # the launcher execs its OWN viewer binary in place (distinct app), passing the xpra sock
  [[ "$output" == *"viewer-exec "*"/thunderbird-xpra.sock"* ]] || { echo "$output"; return 1; }
  [[ "$output" == *"launching -> "*"/thunderbird-xpra.sock"* ]] || return 1
}

@test "bin/thunderbird auto-recovers the viewer on a lost backend (marker)" {
  b="${BATS_TEST_DIRNAME}/../examples/bin/thunderbird"
  grep -q 'MARKER="${XPRA_SOCK%-xpra.sock}-viewer-lost"' "$b" || return 1
  grep -q 'RW_RELAUNCH="open ' "$b" || return 1     # recovery re-opens the .app (keeps its identity)
  grep -q 'porthole-recover-watch' "$b" || return 1
}

@test "the shared base bakes a11y + the menu daemon (per-app recipes just enable it)" {
  # a11y (AT-SPI) + the menu daemon are common + ours, so they live in the base image, not the per-app
  # recipe; a per-app child.sh starts the daemon when MENU_PRODUCER is set (tested separately).
  df="${BATS_TEST_DIRNAME}/../base/Dockerfile"
  grep -q 'python3-pyatspi' "$df" || return 1
  grep -q 'at-spi2-core' "$df" || return 1
  grep -q 'porthole-menu-daemon.py' "$df" || return 1
}

@test "thunderbird child.sh enables a11y and starts the menu daemon before exec" {
  ch="${BATS_TEST_DIRNAME}/../examples/thunderbird/thunderbird-child.sh"
  grep -q 'GTK_MODULES=atk-bridge' "$ch" || return 1
  grep -q 'at-spi-bus-launcher' "$ch" || return 1
  grep -q 'porthole-menu-daemon.py' "$ch" || return 1
}

@test "Thunderbird takes Command for its shortcuts and keeps Mac text editing in the viewer" {
  A="${BATS_TEST_DIRNAME}/../examples"
  grep -q 'pref("ui.key.accelKey", 224);' "$A/thunderbird.assets/porthole-window.js"
  python3 - "$A/thunderbird.menu.json" <<'PY'
import json, sys
k = json.load(open(sys.argv[1]))["keyboard"]
assert k["guestMacKeymap"] is True
# Ctrl no longer runs Thunderbird's shortcuts, so nothing maps Command onto it.
assert all("ctrl" not in v for v in k.get("shortcuts", {}).values()), k
assert "replaceShortcuts" not in k
PY
  grep -q 'porthole-mac-shortcut-labels.py /usr/lib/thunderbird/omni.ja' "$A/thunderbird.conf"
}

@test "Thunderbird's keystroke labels become the Mac ones, and nothing else does" {
  run python3 - "${BATS_TEST_DIRNAME}/../examples/thunderbird.assets/porthole-mac-shortcut-labels.py" "$BATS_TEST_TMPDIR/omni.ja" <<'PY'
import subprocess, sys, zipfile
script, ja = sys.argv[1], sys.argv[2]
keys = 'chrome/en-US/locale/en-US/global-platform/%s/platformKeys.properties'
toolbar = '''search-bar-placeholder-search-shortcut = {
  PLATFORM() ->
    [macos] <kbd>\u2318</kbd> <kbd>K</kbd>
   *[other] <kbd>Ctrl</kbd>+<kbd>K</kbd>
}
search-bar-placeholder-with-key = Search\u2026 {search-bar-placeholder-search-shortcut}
'''
finder = '''show-file = { PLATFORM() ->
    [macos] Show in Finder
   *[other] Open Containing Folder
  }
'''
calendar = '''filter =
    .keylabelnonmac = <Ctrl+Shift+K>
    .keylabelmac = <\u21e7\u2318K>
'''
utils = '''  metaKeyIsCommandKey() {
    return AppConstants.platform == "macosx";
  },
  getModifierString(elemMod) {
    if (elemMod.match("accel")) {
      if (Services.appinfo.OS == "Darwin") {
        haveCloverLeaf = true;
'''
dtd = '<!ENTITY search.keyLabel.nonmac "&lt;Ctrl+K&gt;">\n<!ENTITY search.keyLabel.mac "&lt;&#x2318;K&gt;">\n'
with zipfile.ZipFile(ja, 'w') as z:
    z.writestr(keys % 'mac', 'VK_COMMAND_OR_WIN=\\u2318\nMODIFIER_SEPARATOR=\n')
    z.writestr(keys % 'unix', 'VK_COMMAND_OR_WIN=Win\nMODIFIER_SEPARATOR=+\n')
    z.writestr('localization/en-US/messenger/unifiedToolbar.ftl', toolbar)
    z.writestr('localization/en-US/messenger/finder.ftl', finder)
    z.writestr('localization/en-US/calendar/calendar.ftl', calendar)
    z.writestr('chrome/en-US/locale/en-US/messenger/messenger.dtd', dtd)
    z.writestr('chrome/messenger/content/other.js', 'unchanged')
    z.writestr('modules/ShortcutUtils.sys.mjs', utils)
subprocess.run([sys.executable, script, ja], check=True)
z = zipfile.ZipFile(ja)
r = lambda n: z.read(n).decode()
assert r(keys % 'unix') == r(keys % 'mac')
assert '{ "macos" ->' in r('localization/en-US/messenger/unifiedToolbar.ftl').replace('\n  ', ' ')
assert r('localization/en-US/messenger/finder.ftl') == finder
assert '.keylabelnonmac = <\u21e7\u2318K>' in r('localization/en-US/calendar/calendar.ftl')
assert '<!ENTITY search.keyLabel.nonmac "&lt;&#x2318;K&gt;">' in r('chrome/en-US/locale/en-US/messenger/messenger.dtd')
assert r('chrome/messenger/content/other.js') == 'unchanged'
# Tooltips built by ShortcutUtils name the accelerator Command when Meta is the accelerator.
u = r('modules/ShortcutUtils.sys.mjs')
assert 'AppConstants.platform == "macosx" ||' in u and 'getIntPref("ui.key.accelKey", 0) == 224' in u
assert 'if (this.metaKeyIsCommandKey()) {\n        haveCloverLeaf' in u
# A Thunderbird whose ShortcutUtils changed fails the build rather than lying in a tooltip.
with zipfile.ZipFile(ja, 'a') as z:
    z.writestr('modules/ShortcutUtils.sys.mjs', 'changed upstream')
assert subprocess.run([sys.executable, script, ja], capture_output=True).returncode != 0
print('ok')
PY
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"5 Mac keystroke labels in 5 files"* ]] || false
}
