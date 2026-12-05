# platform: host-agnostic -- runs in the Linux guest or its build
"""Stdio/D-Bus broker state tests; actual Xpra integration is opt-in."""
import importlib.machinery
import importlib.util
from pathlib import Path
import unittest
import os
import time

PATH = Path(os.environ['PORTHOLE_REPLY_BROKER']) if 'PORTHOLE_REPLY_BROKER' in os.environ else Path(__file__).resolve().parents[2] / 'base/porthole-notification-broker'


def module():
    loader = importlib.machinery.SourceFileLoader('notification_broker', str(PATH))
    spec = importlib.util.spec_from_loader(loader.name, loader)
    result = importlib.util.module_from_spec(spec)
    loader.exec_module(result)
    return result


class BrokerTests(unittest.TestCase):
    def setUp(self):
        self.m = module()
        self.events = []
        self.notify_requests = []
        self.closed = []
        self.timers = {}
        def notify(title, body, actions, hints, shown, failed):
            self.notify_requests.append((title, body, actions, hints))
            shown(7)
        def schedule(callback):
            self.timers[1] = callback
            return 1
        self.broker = self.m.Broker(self.events.append, notify, self.closed.append,
                                    schedule, lambda timer: self.timers.pop(timer, None))
        self.token = 'ab' * 16

    def show(self, **changes):
        command = dict(op='show', token=self.token, title='Title', body='Processed preview', reply=True)
        command.update(changes)
        self.broker.command(command)

    def test_custom_actions_are_offered_and_consumed_once(self):
        self.show(actions=['read', 'Mark as Read', 'mute-1h', 'Mute for 1 Hour'])
        self.assertEqual(self.notify_requests[-1][2][-4:], ['read', 'Mark as Read', 'mute-1h', 'Mute for 1 Hour'])
        self.broker.action(7, 'forged')
        self.assertFalse(any(e['op'] == 'action' for e in self.events))
        self.broker.action(7, 'read')
        self.assertEqual(self.events[-1], dict(op='action', token=self.token, action='read'))
        self.broker.action(7, 'read')
        self.assertEqual(sum(e['op'] == 'action' for e in self.events), 1)
        self.broker.command(dict(op='action-result', token=self.token, status='rejected'))
        self.assertIn('could not', self.notify_requests[-1][1])
        self.assertEqual(self.closed, [7])

    def test_untrusted_actions_rejected_without_losing_text(self):
        for index, bad in enumerate([['read'], ['read','Read','read','Again'], ['default','Pretend'], ['read','bad\0label'], ['x'*129,'Read']]):
            self.show(token=('%032x' % index), actions=bad)
            self.assertEqual(self.notify_requests[-1][2], ['default','Open','inline-reply','Reply'])

    def test_only_bounded_png_images_are_forwarded(self):
        import base64, struct
        png = b'\x89PNG\r\n\x1a\n' + struct.pack('>I',13) + b'IHDR' + struct.pack('>II',32,32) + b'\x08\x06\0\0\0' + b'\0'*4
        self.show(image=base64.b64encode(png).decode())
        self.assertEqual(bytes(self.notify_requests[-1][3]['x-porthole-image']), png)
        for index, bad in enumerate(['garbage', base64.b64encode(png[:16]+struct.pack('>II',100000,32)+png[24:]).decode(), 'A'*400000]):
            self.show(token=('%032x' % index), image=bad)
            self.assertNotIn('x-porthole-image', self.notify_requests[-1][3])

    def test_show_and_submit_uses_exact_delivery_then_waits_for_enqueue_result(self):
        self.show()
        self.assertEqual(self.events, [{'op': 'shown', 'token': self.token, 'id': 7}])
        self.assertEqual(self.notify_requests, [('Title', 'Processed preview', ['default', 'Open', 'inline-reply', 'Reply'], {'x-porthole-reply-token': self.token})])
        statuses = []
        self.broker.submit(self.token, ' typed reply \n', statuses.append)
        self.assertEqual(statuses, [])
        event = self.events[-1]
        self.assertEqual((event['op'], event['token'], event['text']), ('reply', self.token, ' typed reply \n'))
        duplicate = []
        self.broker.submit(self.token, 'again', duplicate.append)
        self.assertEqual(duplicate, ['rejected'])
        self.broker.command(dict(op='result', request=event['request'], status='accepted'))
        self.assertEqual(statuses, ['accepted'])
        self.assertFalse(self.timers)
        self.broker.command(dict(op='result', request=event['request'], status='rejected'))
        self.assertEqual(statuses, ['accepted'])

    def test_nonreply_and_default_action_cannot_be_submitted(self):
        self.show(reply=False)
        self.assertEqual(self.notify_requests[0][2:], (['default', 'Open'], {}))
        result = []
        self.broker.submit(self.token, 'text', result.append)
        self.assertEqual(result, ['rejected'])
        self.broker.action(7, 'default')
        self.assertEqual(self.events[-1], {'op': 'action', 'token': self.token})

    def test_close_invalidates_and_emits_lifecycle(self):
        self.show()
        self.broker.command(dict(op='close', token=self.token))
        self.assertEqual(self.closed, [7])
        result = []
        self.broker.submit(self.token, 'text', result.append)
        self.assertEqual(result, ['rejected'])
        self.broker.notification_closed(7)
        self.assertEqual(self.events[-1], {'op': 'closed', 'token': self.token})
        self.broker.notification_closed(7)
        self.assertEqual(sum(e['op'] == 'closed' for e in self.events), 1)

    def test_timeout_or_shutdown_is_unknown_and_late_result_cannot_change_it(self):
        self.show()
        statuses = []
        self.broker.submit(self.token, 'text', statuses.append)
        request = self.events[-1]['request']
        self.timers[1]()
        self.assertEqual(statuses, ['unknown'])
        self.broker.command(dict(op='result', request=request, status='accepted'))
        self.assertEqual(statuses, ['unknown'])
        self.broker.shutdown()
        self.assertEqual(self.closed, [7])

    def test_optional_navigation_target_is_retained_without_reply_authority(self):
        self.show(reply=False, navigationTarget='opaque target')
        self.assertEqual(self.notify_requests[0][2:], (['default', 'Open'], {'x-porthole-navigation-target': 'opaque target'}))
        for invalid in ['', 'a\0b', 'é' * 2049, {}]:
            self.show(token='cd' * 16, navigationTarget=invalid)
        self.assertEqual(len(self.notify_requests), 1)

    def test_navigation_is_async_deduplicated_and_bound_to_exact_target(self):
        statuses, duplicate = [], []
        request = 'ab' * 16
        self.broker.navigate(request, 'opaque target', int(time.time() * 1000) + 30000, statuses.append)
        self.assertEqual({key: self.events[-1][key] for key in ('op', 'request', 'target')}, {'op': 'navigate', 'request': request, 'target': 'opaque target'})
        self.assertEqual(statuses, [])
        self.broker.navigate(request, 'opaque target', int(time.time() * 1000) + 30000, duplicate.append)
        self.assertEqual(len(self.events), 1, 'in-flight duplicate joins existing request')
        changed = []
        self.broker.navigate(request, 'other target', int(time.time() * 1000) + 30000, changed.append)
        self.assertEqual(changed, ['unsupported'])
        self.broker.command(dict(op='navigation-result', request=request, status='opened'))
        self.assertEqual(statuses, ['opened'])
        self.assertEqual(duplicate, ['opened'])
        self.broker.navigate(request, 'opaque target', int(time.time() * 1000) + 30000, statuses.append)
        self.assertEqual(statuses, ['opened', 'opened'])
        self.assertEqual(len(self.events), 1, 'final duplicates must replay the status')

    def test_navigation_not_ready_is_transient_and_shutdown_finishes_pending(self):
        request = 'ab' * 16
        statuses = []
        self.broker.navigate(request, 'opaque', int(time.time() * 1000) + 30000, statuses.append)
        self.broker.command(dict(op='navigation-result', request=request, status='not-ready'))
        self.assertEqual(statuses, ['not-ready'])
        self.broker.navigate(request, 'opaque', int(time.time() * 1000) + 30000, statuses.append)
        self.assertEqual(len(self.events), 2)
        self.broker.shutdown()
        self.assertEqual(statuses, ['not-ready', 'unavailable'])
        self.assertFalse(self.timers)

    def test_navigation_deadline_is_absolute_clamped_and_never_extended_on_retry(self):
        now, scheduled, events = [100.0], [], []
        broker = self.m.Broker(events.append, lambda *args: None, lambda nid: None,
            lambda callback: 1, lambda timer: None,
            lambda milliseconds, callback: (scheduled.append(milliseconds), 1)[1],
            clock=lambda: now[0])
        statuses = []
        request = 'ab' * 16
        broker.navigate(request, 'opaque', 200000, statuses.append)
        self.assertEqual(events[-1]['deadline'], 130000)
        self.assertEqual(scheduled, [30000])
        broker.command(dict(op='navigation-result', request=request, status='not-ready'))
        now[0] = 105.0
        broker.navigate(request, 'opaque', 200000, statuses.append)
        self.assertEqual(events[-1]['deadline'], 130000)
        self.assertEqual(scheduled, [30000, 25000])
        now[0] = 131.0
        broker.command(dict(op='navigation-result', request=request, status='opened'))
        self.assertEqual(statuses[-1], 'unavailable')
        expired = []
        broker.navigate('cd' * 16, 'opaque', 130000, expired.append)
        self.assertEqual(expired, ['unavailable'])
        self.assertEqual(len(events), 2, 'expired work must never reach app lookup')

    def test_navigation_deadline_does_not_accept_late_app_result(self):
        statuses = []
        request = 'ab' * 16
        self.broker.navigate(request, 'opaque', int(time.time() * 1000) + 30000, statuses.append)
        self.timers[1]()
        self.assertEqual(statuses, ['unavailable'])
        self.broker.command(dict(op='navigation-result', request=request, status='opened'))
        self.assertEqual(statuses, ['unavailable'])
        self.broker.navigate(request, 'opaque', int(time.time() * 1000) + 30000, statuses.append)
        self.assertEqual(statuses, ['unavailable', 'unavailable'])

    def test_malformed_and_reused_tokens_never_publish(self):
        for command in [None, [], {}, dict(op='show', token='bad', title='t', body='b', reply=True),
                        dict(op='show', token=self.token, title=7, body='b', reply=True),
                        dict(op='show', token=self.token, title='t', body='b', reply=1)]:
            self.broker.command(command)
        self.assertEqual(self.notify_requests, [])
        self.show(); self.show()
        self.assertEqual(len(self.notify_requests), 1)
        for text in ['', ' ', 'x\0y', 'é' * 32769]:
            statuses = []
            self.broker.submit(self.token, text, statuses.append)
            self.assertEqual(statuses, ['rejected'])
        statuses = []
        self.broker.submit(self.token, 'still valid', statuses.append)
        self.assertEqual(statuses, [])


if __name__ == '__main__':
    unittest.main()
