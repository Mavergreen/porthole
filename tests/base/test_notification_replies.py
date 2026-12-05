# platform: host-agnostic -- runs in the Linux guest or its build
"""Porthole quick-reply validation and Xpra adapter contract tests."""
import importlib.util
from pathlib import Path
import types
import unittest
import os
import json
import select
import subprocess
import sys
import time
import gc
import weakref

PATH = Path(os.environ['PORTHOLE_REPLY_MODULE']) if 'PORTHOLE_REPLY_MODULE' in os.environ else Path(__file__).resolve().parents[2] / 'base/porthole-notification-replies.py'


def module():
    spec = importlib.util.spec_from_file_location('porthole_replies', PATH)
    result = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(result)
    return result


class Peer:
    pass


class Replies(unittest.TestCase):
    def setUp(self):
        self.m = module()

    def test_image_hint_rejects_types_and_sizes_before_conversion(self):
        class AllocationTrap:
            def __bytes__(self):
                raise AssertionError('untrusted conversion allocated before type validation')
        self.assertIsNone(self.m.valid_image(AllocationTrap()))
        self.assertIsNone(self.m.valid_image(2**63))
        self.assertIsNone(self.m.valid_image(memoryview(bytearray(262145))))
        import base64
        png = base64.b64decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aX1sAAAAASUVORK5CYII=')
        self.assertEqual(self.m.valid_image(list(png)), png, 'D-Bus ay may arrive as a bounded Byte array')
        self.assertIsNone(self.m.valid_image([999]*33))

    def test_reply_requires_exact_token_and_nonblank_bounded_utf8_text(self):
        self.assertTrue(self.m.valid_token('ab' * 16))
        for token in ['', 'A' * 32, 'a' * 31, b'a' * 32, 'a' * 32 + '\n']:
            self.assertFalse(self.m.valid_token(token))
        for text in ['', ' \n\t', 'a\0b', 'é' * 32769, 3, b'text', '\ud800']:
            self.assertFalse(self.m.valid_text(text))
        self.assertTrue(self.m.valid_text('é' * 32768))
        self.assertTrue(self.m.valid_text(' exact text \n'))

    def test_eligibility_requires_action_key_and_valid_token(self):
        token = 'ab' * 16
        self.assertEqual(self.m.reply_token(['default', 'Open', 'inline-reply', 'Reply'], {'x-porthole-reply-token': token}), token)
        self.assertIsNone(self.m.reply_token(['default', 'inline-reply'], {'x-porthole-reply-token': token}))
        self.assertIsNone(self.m.reply_token(['inline-reply', 'Reply'], {}))

    def test_active_token_bound_to_notification_owner_and_viewer_and_consumed_once(self):
        state = self.m.ReplyRegistry()
        a, b = Peer(), Peer()
        token = 'ab' * 16
        state.show(7, token, ':1.2')
        state.bind_viewers(7, [a])
        self.assertIsNone(state.consume(7, token, b))
        self.assertIsNone(state.consume(8, token, a))
        self.assertEqual(state.consume(7, token, a), ':1.2')
        self.assertIsNone(state.consume(7, token, a))

    def test_replacement_close_and_owner_disconnect_revoke_old_tokens(self):
        state = self.m.ReplyRegistry()
        a = Peer()
        state.show(7, 'ab' * 16, ':1.2'); state.bind_viewers(7, [a])
        state.show(7, 'cd' * 16, ':1.3'); state.bind_viewers(7, [a])
        self.assertIsNone(state.consume(7, 'ab' * 16, a))
        state.owner_lost(':1.3')
        self.assertIsNone(state.consume(7, 'cd' * 16, a))
        state.show(8, 'ef' * 16, ':1.4'); state.bind_viewers(8, [a]); state.close(8)
        self.assertIsNone(state.consume(8, 'ef' * 16, a))

    def test_registry_does_not_keep_disconnected_viewer_alive(self):
        class Viewer: pass
        viewer = Viewer()
        reference = weakref.ref(viewer)
        state = self.m.ReplyRegistry()
        state.show(7, 'ab' * 16, ':1.2')
        state.bind_viewers(7, [viewer])
        del viewer
        gc.collect()
        self.assertIsNone(reference(), 'retained alerts must not retain disconnected Xpra viewers')

    def test_navigation_target_is_opaque_bounded_utf8(self):
        self.assertTrue(self.m.valid_target(' any opaque string '))
        self.assertTrue(self.m.valid_target('é' * 2048))
        for value in ['', 'a\0b', 'é' * 2049, '\ud800', None, {}]:
            self.assertFalse(self.m.valid_target(value))

    def test_navigation_retries_transient_then_latest_request_suppresses_late_results(self):
        now = [0.0]
        callbacks, timers, results = [], {}, []
        counter = [0]
        def schedule(milliseconds, callback):
            counter[0] += 1; key = counter[0]
            timers[key] = (milliseconds, lambda: (timers.pop(key, None), callback())[1]); return key
        def call(request, target, deadline_ms, callback):
            callbacks.append((request, target, callback, deadline_ms))
            return lambda: None
        router = self.m.NavigationRouter(call, schedule, lambda key: timers.pop(key, None), lambda: now[0])
        viewer = Peer()
        a, b = 'ab' * 16, 'cd' * 16
        router.navigate(viewer, a, 'opaque-one', lambda status: results.append((a, status)))
        callbacks[-1][2]('not-ready')
        retry = next(item for item in timers.values() if item[0] == 250)
        retry[1]()
        self.assertEqual(callbacks[0][3], callbacks[1][3], 'retry retains original absolute deadline')
        self.assertEqual([c[:2] for c in callbacks], [(a, 'opaque-one'), (a, 'opaque-one')])
        router.navigate(viewer, b, 'opaque-two', lambda status: results.append((b, status)))
        callbacks[1][2]('opened')
        self.assertNotIn((a, 'opened'), results)
        callbacks[-1][2]('opened')
        self.assertEqual(results[-1], (b, 'opened'))
        self.assertFalse(timers)
        router.navigate(viewer, b, 'opaque-two', lambda status: results.append((b, status)))
        self.assertEqual(len(callbacks), 3, 'completed duplicate must not reopen app')
        router.navigate(viewer, b, 'changed-target', lambda status: results.append((b, status)))
        self.assertEqual(results[-1], (b, 'unsupported'))
        router.close()

    def test_navigation_stops_retrying_after_viewer_session_changes(self):
        timers, calls = {}, []
        available = [True]
        def schedule(milliseconds, callback):
            key = len(timers) + 1
            timers[key] = (milliseconds, lambda: (timers.pop(key, None), callback())[1]); return key
        def call(request, target, deadline_ms, callback):
            calls.append(callback)
            return lambda: None
        router = self.m.NavigationRouter(call, schedule, lambda key: timers.pop(key, None))
        viewer = Peer()
        router.navigate(viewer, 'ab' * 16, 'opaque', lambda status: None, lambda: available[0])
        calls[0]('not-ready')
        available[0] = False
        next(item[1] for item in timers.values() if item[0] == 250)()
        self.assertEqual(len(calls), 1)
        self.assertFalse(timers, 'old sessions must not retain retry/deadline timers')
        self.assertNotIn(viewer, router.viewers, 'abandoned session must not block a resumed source')

    def test_navigation_deadline_is_bounded_and_cleanup_cancels_calls(self):
        timers, canceled, results = {}, [], []
        def schedule(milliseconds, callback):
            key = len(timers) + 1
            timers[key] = (milliseconds, lambda: (timers.pop(key, None), callback())[1]); return key
        router = self.m.NavigationRouter(lambda request, target, deadline_ms, callback: lambda: canceled.append(True),
            schedule, lambda key: timers.pop(key, None), lambda: 0)
        viewer = Peer()
        router.navigate(viewer, 'ab' * 16, 'opaque', results.append)
        self.assertEqual(next(iter(timers.values()))[0], 30000)
        next(iter(timers.values()))[1]()
        self.assertEqual(results, ['unavailable'])
        self.assertEqual(canceled, [True])
        router.close()

    def test_incompatible_modules_are_unchanged(self):
        namespace = {'sentinel': object()}
        before = dict(namespace)
        self.assertFalse(self.m.install_forwarder(namespace))
        self.assertFalse(self.m.install_server(namespace))
        self.assertEqual(namespace, before)


@unittest.skipUnless(os.environ.get('PORTHOLE_TEST_REPLY_DBUS'), 'requires isolated current-Xpra D-Bus session')
class CurrentXpraDBus(unittest.TestCase):
    def test_installer_is_idempotent_and_bootstrap_enables_supported_modules(self):
        import importlib.util
        names = ('xpra.dbus.notifications', 'xpra.server.subsystem.notification')
        paths = [Path(importlib.util.find_spec(name).origin) for name in names]
        for unused in range(2):
            result = subprocess.run([sys.executable, str(PATH), '--install'], capture_output=True, timeout=5)
            self.assertEqual(result.returncode, 0, result.stderr)
            if unused == 0:
                first = [path.read_bytes() for path in paths]
        self.assertEqual([path.read_bytes() for path in paths], first)
        for source in first:
            self.assertEqual(source.count(b'# Porthole notification reply extension (feature-checked)'), 1)
        code = "import xpra.dbus.notifications as f; import xpra.server.subsystem.notification as s; assert f.DBUSNotificationsForwarder._porthole_reply_installed; assert s.NotificationForwarder._porthole_reply_installed; assert 'porthole.notification-replies' in f.get_capabilities()"
        result = subprocess.run([sys.executable, '-c', code], capture_output=True, timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)
        probe = subprocess.run([sys.executable, os.environ['PORTHOLE_REPLY_BROKER'], '--probe'], capture_output=True, timeout=5)
        self.assertNotEqual(probe.returncode, 0, 'an unavailable notification service must fail the probe')
        self.assertEqual(probe.stdout, b'')

    def test_real_notify_async_broker_reply_duplicate_and_lifecycle(self):
        import dbus
        from dbus.mainloop.glib import DBusGMainLoop
        from gi.repository import GLib
        DBusGMainLoop(set_as_default=True)
        import xpra.dbus.notifications as forwarders
        import xpra.server.subsystem.notification as servers
        from xpra.server.source.notification import NotificationConnection
        extension = module()
        self.assertTrue(extension.install_forwarder(forwarders))
        self.assertTrue(extension.install_server(servers))
        self.assertTrue(extension.install_forwarder(forwarders))
        self.assertTrue(extension.install_server(servers))

        class Source(NotificationConnection):
            def __init__(self):
                self.init_state()
                self.send_notifications = True
                self.hello_sent = 1
                self.suspended = False
                self.packets = []
            def emit(self, *event): pass
            def send_async(self, *packet): self.packets.append(packet)
            def send_more(self, *packet): self.packets.append(packet)
            def send(self, *packet): self.packets.append(packet)

        class Server(servers.NotificationForwarder):
            def __init__(self):
                super().__init__()
                self.notifications = True
                self.source = Source()
                self.proto = object()
                self.handlers = []
            def get_server_source(self, proto): return self.source if proto is self.proto else None
            def get_sources_by_type(self, cls, exclude):
                return [self.source] if isinstance(self.source, cls) and self.source is not exclude else []
            def add_packets(self, *names, **kwargs): self.handlers.extend(names)
            def add_legacy_alias(self, *args): pass

        server = Server()
        nf = forwarders.register(server.notify_callback, server.notify_close_callback)
        server.notifications_forwarder = nf
        server.init_packet_handlers()
        self.assertIn('notification-reply', server.handlers)
        self.assertIn('notification-navigate', server.handlers)
        self.assertTrue(server.get_server_features()['porthole.notification-replies'])
        self.assertTrue(server.get_server_features()['porthole.notification-navigation'])
        broker_path = os.environ['PORTHOLE_REPLY_BROKER']
        broker = subprocess.Popen([sys.executable, broker_path], stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0)
        token = 'ab' * 16
        context = GLib.MainContext.default()

        def wait_for(predicate):
            deadline = time.monotonic() + 6
            while not predicate():
                while context.pending(): context.iteration(False)
                if time.monotonic() >= deadline:
                    self.fail('timed out waiting for D-Bus/broker event')
                time.sleep(.005)

        def event():
            wait_for(lambda: bool(select.select([broker.stdout], [], [], 0)[0]))
            line = broker.stdout.readline()
            self.assertTrue(line, broker.stderr.read().decode() if broker.poll() is not None else 'unexpected EOF')
            return json.loads(line)

        def command(**values):
            broker.stdin.write((json.dumps(values) + '\n').encode())
            broker.stdin.flush()

        def reply_results():
            return [p for p in server.source.packets if p[0] == 'notification-reply-result']

        try:
            self.assertEqual(event(), {'op': 'ready', 'capabilities': ['porthole.notification-replies', 'porthole.notification-navigation', 'porthole.notification-actions', 'porthole.notification-images']})
            probe = subprocess.Popen([sys.executable, broker_path, '--probe'], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            wait_for(lambda: probe.poll() is not None)
            output, error = probe.communicate()
            self.assertEqual(probe.returncode, 0, error)
            self.assertEqual(json.loads(output)['op'], 'ready')
            navigation_owner = nf.bus.get_name_owner(extension.NAVIGATION_INTERFACE)
            competing = subprocess.Popen([sys.executable, broker_path], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            wait_for(lambda: competing.poll() is not None)
            competitor_output, competitor_error = competing.communicate()
            self.assertNotEqual(competing.returncode, 0, 'another broker must not steal navigation owner')
            self.assertEqual(competitor_output, b'')
            self.assertEqual(nf.bus.get_name_owner(extension.NAVIGATION_INTERFACE), navigation_owner)

            command(op='show', token=token, title='Fixture title', body='Fixture processed preview', reply=True, navigationTarget='opaque saved target')
            shown = event()
            self.assertEqual((shown['op'], shown['token']), ('shown', token))
            nid = shown['id']
            wait_for(lambda: any(p[0] in ('notification-show', 'notify_show') for p in server.source.packets))
            notification = next(p for p in server.source.packets if p[0] in ('notification-show', 'notify_show'))
            self.assertEqual(notification[-1]['x-porthole-reply-token'], token)
            self.assertEqual(notification[-1]['x-porthole-navigation-target'], 'opaque saved target')
            self.assertEqual(notification[-2], ('default', 'Open', 'inline-reply', 'Reply'))
            owner = nf.porthole_replies.active[nid]['owner']
            self.assertTrue(owner.startswith(':'))
            self.assertNotEqual(owner, nf.bus.get_unique_name())
            navigation_results = lambda: [p for p in server.source.packets if p[0] == 'notification-navigation-result']
            nav_request = '34' * 16
            server._process_notification_navigate(server.proto, ['notification-navigate', nav_request, 'opaque saved target'])
            nav_event = event()
            self.assertEqual({key: nav_event[key] for key in ('op', 'request', 'target')}, {'op': 'navigate', 'request': nav_request, 'target': 'opaque saved target'})
            if 'first_nav_deadline' in locals():
                self.assertEqual(nav_event['deadline'], first_nav_deadline, 'real retry must preserve original deadline')
            else:
                first_nav_deadline = nav_event['deadline']
                self.assertGreater(first_nav_deadline, int(time.time() * 1000))
                self.assertLessEqual(first_nav_deadline, int(time.time() * 1000) + 30000)
            self.assertFalse(navigation_results())
            command(op='navigation-result', request=nav_request, status='not-ready')
            nav_event = event()
            self.assertEqual({key: nav_event[key] for key in ('op', 'request', 'target')}, {'op': 'navigate', 'request': nav_request, 'target': 'opaque saved target'})
            if 'first_nav_deadline' in locals():
                self.assertEqual(nav_event['deadline'], first_nav_deadline, 'real retry must preserve original deadline')
            else:
                first_nav_deadline = nav_event['deadline']
                self.assertGreater(first_nav_deadline, int(time.time() * 1000))
                self.assertLessEqual(first_nav_deadline, int(time.time() * 1000) + 30000)
            self.assertFalse(navigation_results(), 'not-ready must remain transient')
            command(op='navigation-result', request=nav_request, status='opened')
            wait_for(lambda: bool(navigation_results()))
            self.assertEqual(navigation_results()[-1], ('notification-navigation-result', nav_request, 'opened'))
            server._process_notification_navigate(server.proto, ['notification-navigate', nav_request, 'opaque saved target'])
            self.assertEqual(navigation_results()[-1][-1], 'opened')
            server._process_notification_navigate(server.proto, ['notification-navigate', nav_request, 'changed target'])
            self.assertEqual(navigation_results()[-1][-1], 'unsupported')

            # Only the genuine Notifications owner can invoke the broker endpoint.
            stranger = dbus.SessionBus(private=True)
            stranger.set_exit_on_disconnect(False)
            rejected = []
            stranger.call_async(extension.NAVIGATION_INTERFACE, extension.NAVIGATION_PATH,
                extension.NAVIGATION_INTERFACE, 'OpenTarget', 'ssx', ('56' * 16, 'opaque', int(time.time() * 1000) + 30000),
                rejected.append, lambda error: rejected.append('error'), timeout=3)
            wait_for(lambda: bool(rejected))
            self.assertEqual(rejected, ['unsupported'])
            stranger.close()

            old_request, new_request = '78' * 16, '90' * 16
            server._process_notification_navigate(server.proto, ['notification-navigate', old_request, 'older target'])
            self.assertEqual(event()['request'], old_request)
            server._process_notification_navigate(server.proto, ['notification-navigate', new_request, 'latest target'])
            self.assertEqual(event()['request'], new_request)
            command(op='navigation-result', request=old_request, status='opened')
            command(op='navigation-result', request=new_request, status='opened')
            wait_for(lambda: navigation_results()[-1] == ('notification-navigation-result', new_request, 'opened'))
            self.assertNotIn(('notification-navigation-result', old_request, 'opened'), navigation_results())

            server._process_notification_reply(server.proto, ['notification-reply', nid, token, ' exact fixture reply '])
            self.assertEqual(reply_results(), [], 'no ack before app enqueue result')
            request = event()
            self.assertEqual((request['op'], request['token'], request['text']), ('reply', token, ' exact fixture reply '))
            command(op='result', request=request['request'], status='accepted')
            wait_for(lambda: bool(reply_results()))
            self.assertEqual(reply_results()[-1], ('notification-reply-result', nid, token, 'accepted'))
            server._process_notification_reply(server.proto, ['notification-reply', nid, token, 'duplicate'])
            self.assertEqual(reply_results()[-1][-1], 'rejected')
            command(op='close', token=token)
            self.assertEqual(event(), {'op': 'closed', 'token': token})

            # Real D-Bus variants and Xpra packet packing preserve bounded media/actions.
            import base64
            png = base64.b64decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aX1sAAAAASUVORK5CYII=')
            action_token = '11' * 16
            command(op='show', token=action_token, title='Synthetic action', body='Filtered', reply=False,
                    actions=['mark-read', 'Mark as Read'], image=base64.b64encode(png).decode())
            action_nid = event()['id']
            wait_for(lambda: any(p[0] in ('notify_show', 'notification-show') and p[2] == action_nid for p in server.source.packets))
            action_packet = next(p for p in server.source.packets if p[0] in ('notify_show', 'notification-show') and p[2] == action_nid)
            self.assertEqual(bytes(action_packet[-1]['x-porthole-image']), png)
            self.assertEqual(action_packet[-2], ('default', 'Open', 'mark-read', 'Mark as Read'))
            from xpra.net.common import Packet
            server._process_notification_action(server.proto, Packet('notification-action', action_nid, 'mark-read'))
            self.assertEqual(event(), dict(op='action', token=action_token, action='mark-read'))
            command(op='action-result', token=action_token, status='accepted')
            self.assertEqual(event(), dict(op='closed', token=action_token))

            token4 = '12' * 16
            server.source.suspended = True
            command(op='show', token=token4, title='Suspended', body='Preview', reply=True)
            nid4 = event()['id']
            wait_for(lambda: nid4 in nf.porthole_replies.active)
            # Run the scheduled forwarding callback even though this viewer is suspended.
            while context.pending(): context.iteration(False)
            self.assertFalse(nf.porthole_replies.active[nid4]['viewers'], 'unforwarded notifications cannot authorize a suspended viewer')
            server.source.suspended = False
            server._process_notification_reply(server.proto, ['notification-reply', nid4, token4, 'unseen'])
            self.assertEqual(reply_results()[-1][-1], 'rejected')

            # The D-Bus owner may disappear with both an active note and an
            # outstanding async request. Neither survives its unique connection.
            token3 = 'ef' * 16
            command(op='show', token=token3, title='Active', body='Preview', reply=True)
            nid3 = event()['id']
            wait_for(lambda: nid3 in nf.porthole_replies.active)
            token2 = 'cd' * 16
            command(op='show', token=token2, title='Next', body='Preview', reply=True)
            nid2 = event()['id']
            wait_for(lambda: nid2 in nf.porthole_replies.active and bool(nf.porthole_replies.active[nid2]['viewers']))
            server._process_notification_reply(server.proto, ['notification-reply', nid2, token2, 'pending'])
            self.assertEqual(event()['op'], 'reply')
            broker.stdin.close()
            wait_for(lambda: broker.poll() is not None)
            error = broker.stderr.read()
            self.assertEqual(broker.returncode, 0, error)
            self.assertEqual(error, b'', 'normal broker operation has no content logs')
            wait_for(lambda: reply_results()[-1][-1] == 'unknown')
            self.assertEqual(reply_results()[-1], ('notification-reply-result', nid2, token2, 'unknown'))
            self.assertFalse(nf._porthole_pending)
            wait_for(lambda: nid3 not in nf.porthole_replies.active)
            # A durable target can wait for a replacement app/broker after restart.
            restart_request = 'fe' * 16
            server._process_notification_navigate(server.proto, ['notification-navigate', restart_request, 'restart target'])
            wait_for(lambda: bool(nf.porthole_navigation.viewers[server.source].get('retry_timer')))
            for stream in (broker.stdin, broker.stdout, broker.stderr): stream.close()
            broker = subprocess.Popen([sys.executable, broker_path], stdin=subprocess.PIPE,
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0)
            self.assertEqual(event()['op'], 'ready')
            restart_event = event()
            self.assertEqual({key: restart_event[key] for key in ('op', 'request', 'target')}, {'op': 'navigate', 'request': restart_request, 'target': 'restart target'})
            self.assertLessEqual(restart_event['deadline'], int(time.time() * 1000) + 30000)
            command(op='navigation-result', request=restart_request, status='opened')
            wait_for(lambda: navigation_results()[-1] == ('notification-navigation-result', restart_request, 'opened'))
            abandoned = 'dc' * 16
            previous_source = server.source
            server._process_notification_navigate(server.proto, ['notification-navigate', abandoned, 'old session target'])
            self.assertEqual(event()['request'], abandoned)
            server.source = Source()
            command(op='navigation-result', request=abandoned, status='opened')
            deadline = time.monotonic() + .1
            while time.monotonic() < deadline:
                while context.pending(): context.iteration(False)
                time.sleep(.005)
            self.assertNotIn(('notification-navigation-result', abandoned, 'opened'), previous_source.packets)
            self.assertFalse(server.source.packets, 'new viewer must not receive old-session navigation results')
            self.assertNotIn(previous_source, nf.porthole_navigation.viewers, 'session change removes retry/deadline state')
            broker.stdin.close()
            wait_for(lambda: broker.poll() is not None)
            self.assertEqual(broker.returncode, 0, broker.stderr.read())

        finally:
            if broker.poll() is None: broker.kill()
            broker.wait(timeout=5)
            for stream in (broker.stdin, broker.stdout, broker.stderr): stream.close()
            nf.release()
            nf.remove_from_connection()


if __name__ == '__main__':
    unittest.main()
