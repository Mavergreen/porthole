import importlib.util
from pathlib import Path
import unittest

module = Path(__file__).resolve().parents[2] / 'base/porthole-file-dialog-transport.py'
spec = importlib.util.spec_from_file_location('transport', module)
transport = importlib.util.module_from_spec(spec)
spec.loader.exec_module(transport)


class Peer:
    def __init__(self, capabilities=('form',)):
        self.porthole_native_ui = capabilities
        self.packets = []

    def send(self, *packet):
        self.packets.append(packet)


class NativeUIRouterTests(unittest.TestCase):
    def setUp(self):
        self.router = transport.NativeUIRouter()
        self.viewer = Peer()
        self.token = 'ab' * 16
        self.responses = []
        self.request = {
            'request_id': self.token, 'kind': 'form', 'scope': 'window',
            'owner': 'x11:aa', 'title': 'Export',
            'fields': [
                {'id': 'format', 'type': 'choice', 'initial': 'pdf',
                 'options': [{'id': 'pdf', 'label': 'PDF'}, {'id': 'text', 'label': 'Plain text'}]},
                {'id': 'metadata', 'type': 'bool', 'initial': True},
            ],
            'actions': [{'id': 'save'}, {'id': 'cancel', 'cancel': True}],
        }
        self.answer = {'request_id': self.token, 'outcome': 'accepted',
                       'action_id': 'save', 'values': {'format': 'text', 'metadata': False}}

    def start(self, peer=None, still_current=lambda: True):
        self.router.request(self.viewer if peer is None else peer, ':1.23', self.request, 42,
                            still_current, self.responses.append)

    def test_unavailable_before_dispatch_on_old_viewer(self):
        old = Peer(())
        self.start(old)
        self.assertEqual(self.responses[0]['outcome'], 'unavailable')
        self.assertFalse(old.packets)

    def test_acceptance_is_bound_to_viewer_and_consumed_once(self):
        self.start()
        self.assertEqual(self.viewer.packets[0][0], 'porthole-native-ui-request')
        self.router.presented(Peer(), self.token)
        self.router.result(Peer(), self.answer)
        self.assertEqual(self.responses, [])
        self.router.presented(self.viewer, self.token)
        self.router.result(self.viewer, self.answer)
        self.router.result(self.viewer, self.answer)
        self.assertEqual(self.responses, [self.answer])

    def test_out_of_contract_values_cancel(self):
        self.start()
        self.router.presented(self.viewer, self.token)
        self.answer['values']['format'] = 'Plain text'
        self.router.result(self.viewer, self.answer)
        self.assertEqual(self.responses[0]['outcome'], 'cancelled')

    def test_accepted_result_without_acknowledgement_cancels(self):
        self.start()
        self.router.result(self.viewer, self.answer)
        self.assertEqual(self.responses[0]['outcome'], 'cancelled')

    def test_lost_acknowledgement_cancels(self):
        self.start()
        self.router.disconnected(self.viewer)
        self.router.presented(self.viewer, self.token)
        self.router.result(self.viewer, self.answer)
        self.assertEqual([response['outcome'] for response in self.responses], ['cancelled'])

    def test_viewer_cannot_return_unavailable_after_show(self):
        self.start()
        self.router.presented(self.viewer, self.token)
        self.router.result(self.viewer, {'request_id': self.token, 'outcome': 'unavailable'})
        self.assertEqual(self.responses[0]['outcome'], 'cancelled')

    def test_remapped_owner_cancels_result(self):
        self.start(still_current=lambda: False)
        self.router.presented(self.viewer, self.token)
        self.router.result(self.viewer, self.answer)
        self.assertEqual(self.responses[0]['outcome'], 'cancelled')

    def test_remapped_owner_cannot_fall_back_to_stock(self):
        self.start(still_current=lambda: False)
        self.router.result(self.viewer, {'request_id': self.token, 'outcome': 'unavailable'})
        self.assertEqual(self.responses[0]['outcome'], 'cancelled')

    def test_requester_loss_cancels_only_owned_request(self):
        self.start()
        self.router.cancel(self.token, ':1.other')
        self.assertFalse(self.responses)
        self.router.owner_lost(':1.23')
        self.assertEqual(self.viewer.packets[-1], ('porthole-native-ui-cancel', self.token))
        self.assertEqual(self.responses[0]['outcome'], 'cancelled')
