#!/usr/bin/env bats
# platform: host-agnostic -- runs in the Linux guest or its build
# platform: Linux container -- opt in with PORTHOLE_NOTIFICATION_TEST_IMAGE, an app image
# containing the normal Porthole base and its uid-1000 app user (default: signal).
# Runs the generated startup and keyring setup with a disposable home, never a real profile.
setup() {
  [ -n "${PORTHOLE_NOTIFICATION_TEST_IMAGE:-}" ] || skip 'set PORTHOLE_NOTIFICATION_TEST_IMAGE for the Linux startup integration check'
  WORK=$(mktemp -d "${TMPDIR:-/tmp}/pnotify.XXXXXX")
  chmod 755 "$WORK"
}
teardown() {
  [ -z "${PROBE_CONTAINER:-}" ] || docker rm -f -v "$PROBE_CONTAINER" >/dev/null
  [ -z "${WORK:-}" ] || rm -rf "$WORK"
}

@test "the generated app can notify through Xpra and unlock its keyring on the same bus" {
  cat > "$WORK/notification-probe.conf" <<CONF
APP=NotificationProbe
APT_PKGS=python3
UPDATE=float
LIFECYCLE=ondemand
USER=${PORTHOLE_NOTIFICATION_TEST_USER:-signal}
DATADIR=/home/${PORTHOLE_NOTIFICATION_TEST_USER:-signal}/.config/NotificationProbe
APP_BIN=python3
APP_FLAGS=/test/probe.py
NOTIFICATIONS=yes
BADGES=yes
CONF
  cat > "$WORK/probe.py" <<'PY'
import dbus, json, time
bus = dbus.SessionBus()
assert bus.name_has_owner('dev.mavergreen.Porthole.DesktopState'), 'badge service must start before the app'
state = dbus.Interface(bus.get_object('dev.mavergreen.Porthole.DesktopState',
    '/dev/mavergreen/Porthole/DesktopState'), 'dev.mavergreen.Porthole.DesktopState')
assert json.loads(state.GetBadgeState())['known'] is False
message = dbus.lowlevel.SignalMessage('/com/canonical/unity/launcherentry', 'com.canonical.Unity.LauncherEntry', 'Update')
message.append('application://probe.desktop', {'count': dbus.Int64(7), 'count-visible': dbus.Boolean(True)}, signature='sa{sv}')
bus.send_message(message)
for attempt in range(50):
    if json.loads(state.GetBadgeState())['count'] == 7: break
    time.sleep(.02)
else: raise AssertionError('app badge was not captured')
assert bus.name_has_owner('org.freedesktop.Notifications'), 'app session cannot reach Xpra notifications'
assert bus.name_has_owner('org.freedesktop.secrets'), 'app session cannot reach its keyring'
service = dbus.Interface(bus.get_object('org.freedesktop.secrets',
    '/org/freedesktop/secrets'), 'org.freedesktop.Secret.Service')
collection = service.ReadAlias('default')
assert collection != '/', 'default keyring is missing'
# Empty-password keyrings unlock on the first libsecret access, rather than on
# gnome-keyring-daemon's zero-byte stdin. Require that access to need no prompt.
unlocked, prompt = service.Unlock(dbus.Array([collection], signature='o'))
assert prompt == '/', 'default keyring needs an interactive unlock'
assert collection in unlocked, 'default keyring could not be unlocked'
properties = dbus.Interface(bus.get_object('org.freedesktop.secrets', collection),
    'org.freedesktop.DBus.Properties')
assert not properties.Get('org.freedesktop.Secret.Collection', 'Locked'), 'default keyring is locked'
notifications = dbus.Interface(bus.get_object('org.freedesktop.Notifications',
    '/org/freedesktop/Notifications'), 'org.freedesktop.Notifications')
nid = notifications.Notify('Porthole test', dbus.UInt32(0), '',
    'Notification regression test', 'Disposable container',
    dbus.Array([], signature='s'), dbus.Dictionary({}, signature='sv'), dbus.Int32(1000))
assert nid > 0, 'notification was not accepted'
print('shared notification and keyring session works', flush=True)
PY
  "$BATS_TEST_DIRNAME/../../bin/generate-viewer" "$WORK/notification-probe.conf" --out "$WORK" >/dev/null
  PROBE_CONTAINER=$(docker create --network none --tmpfs /Mac \
    --entrypoint sh "$PORTHOLE_NOTIFICATION_TEST_IMAGE" -ec '
      mkdir -p /Mac/Users /Mac/Volumes /Mac/private/tmp
      exec /test/notification-probe/start-notification-probe-gui.sh
    ')
  docker cp "$WORK/." "$PROBE_CONTAINER:/test"
  docker cp "$WORK/notification-probe/notification-probe-child.sh" \
    "$PROBE_CONTAINER:/usr/local/bin/notification-probe-child.sh"
  docker cp "$BATS_TEST_DIRNAME/../../base/porthole-desktop-state" "$PROBE_CONTAINER:/usr/local/bin/porthole-desktop-state"
  run docker start -a "$PROBE_CONTAINER"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *'shared notification and keyring session works'* ]] || { echo "$output"; return 1; }
}
