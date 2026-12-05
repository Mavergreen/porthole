# platform: host-agnostic -- runs in the Linux guest or its build
"""Host-only badge state tests; D-Bus integration is opt-in on Linux."""
import importlib.machinery
import importlib.util
from pathlib import Path
import unittest
import os
import json
import selectors
import subprocess
import sys
import tempfile
import time

HELPER = Path(os.environ['PORTHOLE_DESKTOP_STATE_HELPER']) if 'PORTHOLE_DESKTOP_STATE_HELPER' in os.environ else Path(__file__).resolve().parents[2] / 'base/porthole-desktop-state'


def load_helper():
    loader = importlib.machinery.SourceFileLoader('desktop_state', str(HELPER))
    spec = importlib.util.spec_from_loader(loader.name, loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


class BadgeStateTests(unittest.TestCase):
    def setUp(self):
        self.state = load_helper().BadgeState()

    def update(self, props, uri='application://test.desktop', sender=':1.2'):
        return self.state.update(uri, props, sender)

    def test_initial_state_is_unknown_and_progress_does_not_claim_source(self):
        self.assertEqual(self.state.snapshot(), {'known': False, 'count': 0, 'visible': False})
        self.assertFalse(self.update({'progress': 0.3}, sender=':1.1'))
        self.assertTrue(self.update({'count': 7, 'count-visible': True}))
        self.assertEqual(self.state.snapshot(), {'known': True, 'count': 7, 'visible': True})

    def test_partial_updates_and_hidden_count(self):
        self.update({'count': 12, 'count-visible': True})
        self.assertTrue(self.update({'count-visible': False}))
        self.assertEqual(self.state.snapshot(), {'known': True, 'count': 0, 'visible': False})
        self.assertFalse(self.update({'count': 15}))
        self.assertTrue(self.update({'count-visible': True}))
        self.assertEqual(self.state.snapshot(), {'known': True, 'count': 15, 'visible': True})
        self.assertTrue(self.update({'count': 0}))
        self.assertEqual(self.state.snapshot()['count'], 0)
        self.assertFalse(self.update({'count': 0}))

    def test_unrelated_source_cannot_overwrite_first_badge_source(self):
        self.update({'count': 3})
        self.assertFalse(self.update({'count': 99}, sender=':1.3'))
        self.assertFalse(self.update({'count': 99}, uri='application://helper.desktop'))
        self.assertEqual(self.state.snapshot(), {'known': True, 'count': 3, 'visible': True})

    def test_visibility_without_count_does_not_infer_unread_zero(self):
        self.assertFalse(self.update({'count-visible': True}))
        self.assertEqual(self.state.snapshot(), {'known': False, 'count': 0, 'visible': False})
        self.assertTrue(self.update({'count-visible': False}))
        self.assertEqual(self.state.snapshot(), {'known': True, 'count': 0, 'visible': False})

    def test_restarted_source_can_rebind_but_keeps_application_uri(self):
        self.update({'count': 3})
        self.state.release_sender(':1.2')
        self.assertFalse(self.update({'count': 99}, uri='application://helper.desktop', sender=':1.4'))
        self.assertTrue(self.update({'count': 4}, sender=':1.5'))
        self.assertEqual(self.state.snapshot()['count'], 4)

    def test_malformed_updates_do_not_claim_or_change_source(self):
        for uri in ['', 'file:///tmp/test.desktop', 'application://', 'application://x', 'application://a/b.desktop']:
            self.assertFalse(self.update({'count': 5}, uri=uri))
        for props in [{'count': True}, {'count': -1}, {'count': 2**63}, {'count': '5'},
                      {'count': 1.5}, {'count-visible': 1}, {'count-visible': 'true'},
                      {'count': 3, 'count-visible': 'bad'}, [], None]:
            self.assertFalse(self.update(props, sender=':1.1'))
        self.assertFalse(self.update({'count': 5}, sender=''))
        self.assertTrue(self.update({'count': 2**63-1}))
        self.assertEqual(self.state.snapshot()['count'], 2**63-1)


@unittest.skipUnless(os.environ.get('PORTHOLE_TEST_DBUS'), 'requires isolated dbus-run-session')
class DBusIntegration(unittest.TestCase):
    def test_initial_reply_does_not_replay_older_queued_signal_after_snapshot(self):
        # A service can emit a change just before answering the initial query.
        # Both messages must reach stdout in service order, never snapshot 2 -> 1.
        code = r"""
import dbus, dbus.service, json
from dbus.mainloop.glib import DBusGMainLoop
from gi.repository import GLib
DBusGMainLoop(set_as_default=True)
bus = dbus.SessionBus()
name = dbus.service.BusName('dev.mavergreen.Porthole.DesktopState', bus)
class State(dbus.service.Object):
    @dbus.service.signal('dev.mavergreen.Porthole.DesktopState', signature='s')
    def BadgeChanged(self, payload): pass
    @dbus.service.method('dev.mavergreen.Porthole.DesktopState', out_signature='s')
    def GetBadgeState(self):
        self.BadgeChanged(json.dumps({'known': True, 'count': 1, 'visible': True}))
        return json.dumps({'known': True, 'count': 2, 'visible': True})
state = State(name, '/dev/mavergreen/Porthole/DesktopState')
print('ready', flush=True)
GLib.MainLoop().run()
"""
        service = subprocess.Popen([sys.executable, '-c', code], stdout=subprocess.PIPE)
        watcher = None
        try:
            self.assertEqual(service.stdout.readline(), b'ready\n')
            watcher = subprocess.Popen([sys.executable, str(HELPER), 'watch'],
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            with selectors.DefaultSelector() as selector:
                selector.register(watcher.stdout, selectors.EVENT_READ)
                self.assertTrue(selector.select(5), 'watch startup timed out')
                self.assertEqual(json.loads(watcher.stdout.readline())['count'], 1)
            self.assertEqual(json.loads(watcher.stdout.readline())['count'], 2)
            watcher.stdin.close()
            self.assertEqual(watcher.wait(timeout=5), 0, watcher.stderr.read())
        finally:
            if watcher:
                if watcher.poll() is None:
                    watcher.kill()
                watcher.wait(timeout=5)
                for stream in (watcher.stdin, watcher.stdout, watcher.stderr):
                    stream.close()
            service.terminate()
            service.wait(timeout=5)
            service.stdout.close()

    def test_capture_late_viewer_reconnect_validation_and_shutdown(self):
        import dbus
        with tempfile.TemporaryDirectory() as runtime:
            env = dict(os.environ, XDG_RUNTIME_DIR=runtime)
            service = subprocess.Popen([sys.executable, str(HELPER), 'serve'], env=env,
                                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            watchers = []
            source = dbus.SessionBus(private=True)
            other = dbus.SessionBus(private=True)
            busfile = Path(runtime) / 'porthole-desktop-state.bus'

            def wait_for(predicate):
                deadline = time.monotonic() + 5
                while not predicate():
                    if time.monotonic() >= deadline:
                        self.fail('timed out waiting for desktop state')
                    time.sleep(.02)

            def emit(properties, connection=source, uri='application://test.desktop'):
                message = dbus.lowlevel.SignalMessage('/com/canonical/Unity/LauncherEntry',
                    'com.canonical.Unity.LauncherEntry', 'Update')
                message.append(uri, properties, signature='sa{sv}')
                connection.send_message(message)
                connection.flush()

            def new_watcher():
                # docker exec has no session address; use only the ready file.
                watch_env = dict(env)
                watch_env.pop('DBUS_SESSION_BUS_ADDRESS', None)
                proc = subprocess.Popen([sys.executable, str(HELPER), 'watch', '--timeout', '2'],
                    env=watch_env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE)
                watchers.append(proc)
                return proc

            def line(proc):
                with selectors.DefaultSelector() as selector:
                    selector.register(proc.stdout, selectors.EVENT_READ)
                    self.assertTrue(selector.select(5), 'watcher did not produce state')
                    result = proc.stdout.readline()
                self.assertTrue(result, proc.stderr.read().decode() if proc.poll() is not None else 'unexpected EOF')
                return json.loads(result)

            try:
                wait_for(busfile.exists)
                self.assertEqual(busfile.stat().st_mode & 0o777, 0o600)
                interface = dbus.Interface(source.get_object('dev.mavergreen.Porthole.DesktopState',
                    '/dev/mavergreen/Porthole/DesktopState'), 'dev.mavergreen.Porthole.DesktopState')
                self.assertEqual(json.loads(interface.GetBadgeState()),
                    {'known': False, 'count': 0, 'visible': False})
                duplicate = subprocess.run([sys.executable, str(HELPER), 'serve'], env=env,
                    capture_output=True, timeout=5)
                self.assertNotEqual(duplicate.returncode, 0)
                self.assertTrue(busfile.exists(), 'second service must not remove owner ready file')
                emit({'count': dbus.Int64(9), 'count-visible': dbus.Boolean(True)})
                wait_for(lambda: json.loads(interface.GetBadgeState())['count'] == 9)
                watcher = new_watcher()
                self.assertEqual(line(watcher), {'known': True, 'count': 9, 'visible': True})
                emit({'count': dbus.Int32(88)})
                emit({'count': dbus.Int64(77)}, connection=other)
                emit({'count': dbus.Int64(66)}, uri='application://helper.desktop')
                # A following valid event makes all preceding rejected events observable.
                emit({'count-visible': dbus.Boolean(False)})
                self.assertEqual(line(watcher), {'known': True, 'count': 0, 'visible': False})
                emit({'count-visible': dbus.Boolean(True)})
                self.assertEqual(line(watcher), {'known': True, 'count': 9, 'visible': True})
                watcher.stdin.close()
                self.assertEqual(watcher.wait(timeout=5), 0, watcher.stderr.read())
                source.close()
                time.sleep(.05)
                emit({'count': dbus.Int64(4)}, connection=other)
                wait_for(lambda: json.loads(dbus.Interface(other.get_object(
                    'dev.mavergreen.Porthole.DesktopState', '/dev/mavergreen/Porthole/DesktopState'),
                    'dev.mavergreen.Porthole.DesktopState').GetBadgeState())['count'] == 4)
                reconnected = new_watcher()
                self.assertEqual(line(reconnected), {'known': True, 'count': 4, 'visible': True})
                reconnected.stdin.close()
                self.assertEqual(reconnected.wait(timeout=5), 0)
            finally:
                for watcher in watchers:
                    if watcher.poll() is None:
                        watcher.kill()
                    watcher.wait(timeout=5)
                    for stream in (watcher.stdin, watcher.stdout, watcher.stderr):
                        stream.close()
                source.close()
                other.close()
                service.terminate()
                service.wait(timeout=5)
                self.assertEqual(service.returncode, 0, service.stderr.read())
                self.assertFalse(busfile.exists(), 'service shutdown must remove its ready file')
                service.stdout.close()
                service.stderr.close()


if __name__ == '__main__':
    unittest.main()
