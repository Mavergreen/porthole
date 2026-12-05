# platform: host-agnostic -- runs in the Linux guest or its build
"""Behavioral tests for source-bound, asynchronous native chooser routing."""
import importlib.util
from pathlib import Path
import unittest

path = Path(__file__).resolve().parents[2] / 'base/porthole-file-dialog-transport.py'
spec = importlib.util.spec_from_file_location('chooser_transport', path)
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)

class Peer:
    def __init__(self): self.packets = []
    def send(self, *packet): self.packets.append(packet)

class RouterTests(unittest.TestCase):
    def setUp(self): self.a, self.b, self.results = Peer(), Peer(), []
    def request(self): return dict(operation='SaveFile', parent='x11:42', title='Save', options={'current_name':'a.pdf'})
    def test_x11_parent_maps_to_xpra_window_identity(self):
        class Window:
            def get_property(self,name):
                assert name=='xid'
                return 0x400123
        self.assertEqual(m.parent_window_id('x11:400123',{7:Window()}),7)
        self.assertEqual(m.parent_window_id('x11:400124',{7:Window()}),0)
        self.assertEqual(m.parent_window_id('wayland:token',{7:Window()}),0)
    def test_result_is_bound_to_selected_source_and_consumed_once(self):
        router = m.ChooserRouter()
        token = router.request(self.a, ':1.2', self.request(), self.results.append)
        self.assertRegex(token, r'^[a-f0-9]{32}$')
        response = dict(id=token, response=0, results={'uris':['file:///Mac/private/tmp/new%20file.pdf']})
        router.result(self.b, response); self.assertEqual(self.results, [])
        router.result(self.a, response); router.result(self.a, response)
        self.assertEqual(self.results, [response])
    def test_backend_can_cancel_its_known_request_id_without_colliding_with_another(self):
        router=m.ChooserRouter(); token='ab'*16
        request=dict(self.request(),id=token)
        self.assertEqual(router.request(self.a, ':1.2', request, self.results.append), token)
        other=[]; router.request(self.b, ':1.3', request, other.append)
        self.assertEqual(other[0]['response'],2)
        router.cancel(token, ':1.3'); self.assertEqual(self.results,[])
        router.cancel(token, ':1.2'); self.assertEqual(self.results[0]['response'],1)
    def test_owner_disappearance_closes_only_its_panels(self):
        router = m.ChooserRouter()
        a = router.request(self.a, ':1.2', self.request(), self.results.append)
        b = router.request(self.a, ':1.3', self.request(), self.results.append)
        router.owner_lost(':1.2')
        self.assertEqual([r['id'] for r in self.results], [a])
        self.assertEqual(self.a.packets[-1], ('porthole-file-dialog-cancel', a))
        self.assertIn(b, router.pending)
    def test_disconnected_source_cancels_without_accepting_late_response(self):
        router = m.ChooserRouter()
        a = router.request(self.a, ':1.2', self.request(), self.results.append)
        router.disconnected(self.a)
        router.result(self.a, dict(id=a,response=0,results={'uris':['file:///Mac/tmp/a']}))
        self.assertEqual(len(self.results),1); self.assertEqual(self.results[0]['response'],1)
    def test_success_cannot_return_remote_or_unmapped_file_uri(self):
        for uri in ['https://example.org/a','file://other/Mac/tmp/a','file:///tmp/a','file:///Mac/../etc/passwd']:
            router = m.ChooserRouter(); results=[]
            a = router.request(self.a, ':1.2', self.request(), results.append)
            router.result(self.a, dict(id=a,response=0,results={'uris':[uri]}))
            self.assertEqual(results[0]['response'],2,uri)
    def test_choice_sheet_validates_selection_against_the_request(self):
        options = dict(groups=[['min', 'Minutes', [['1', '1']]], ['hr', 'Hours', [['2', '2']]]],
                       selected=['min', '1'])
        for selected, expected in [(['hr', '2'], 0), (['hr', '1'], 2), (['min'], 2)]:
            router = m.ChooserRouter()
            self.results.clear()
            token = router.request(self.a, ':1.2',
                                   dict(self.request(), operation='SelectPair', options=options),
                                   self.results.append)
            router.result(self.a, dict(id=token, response=0, results={'selected': selected}))
            self.assertEqual(self.results[0]['response'], expected)

    def test_pending_bound_rejects_without_abandoning_an_existing_request(self):
        router = m.ChooserRouter(limit=1)
        a = router.request(self.a, ':1.2', self.request(), self.results.append)
        b = router.request(self.a, ':1.3', self.request(), self.results.append)
        self.assertEqual(len(router.pending),1); self.assertIn(a,router.pending)
        self.assertEqual(self.results[0]['id'],b); self.assertEqual(self.results[0]['response'],2)

try:
    import dbus
    from dbus.mainloop.glib import DBusGMainLoop
    from gi.repository import GLib
    from xpra.server.base import ServerBase
except ImportError:
    dbus=None

@unittest.skipIf(dbus is None, 'real Xpra/D-Bus test runs in Linux base')
class XpraDBus(unittest.TestCase):
    def test_actual_server_extension_routes_and_cancels_without_notifications(self):
        import json
        DBusGMainLoop(set_as_default=True)
        self.assertTrue(ServerBase._porthole_file_dialogs_installed)
        class FixtureServer(ServerBase):
            def connect(self,*args): pass  # graphical GObject signal boundary
        server=FixtureServer(); a,b=Peer(),Peer(); a.porthole_file_dialogs=True
        proto=object(); server._server_sources={proto:a}
        server.porthole_chooser_service=m.create_service(server)
        self.assertFalse(server.notifications)
        bus=dbus.SessionBus(private=True); bus.set_exit_on_disconnect(False)
        loop=GLib.MainLoop(); errors=[]; results=[]
        remote=bus.get_object(m.BUS_NAME,m.OBJECT_PATH,introspect=False)
        def failed(error): errors.append(str(error)); loop.quit()
        token='ab'*16
        request=dict(id=token,operation='SaveFile',parent='',title='Save',options={})
        def inspect_request():
            if not a.packets: return True
            self.assertEqual(a.packets[0][0],'porthole-file-dialog')
            payload=dict(id=token,response=0,results={'uris':['file:///Mac/private/tmp/chosen']})
            server._process_porthole_file_dialog_result(object(),['porthole-file-dialog-result',json.dumps(payload)])
            self.assertEqual(results,[])
            server._process_porthole_file_dialog_result(proto,['porthole-file-dialog-result',json.dumps(payload)])
            return False
        remote.get_dbus_method('Request',m.BUS_NAME)(json.dumps(request),reply_handler=lambda raw:(results.append(json.loads(str(raw))),loop.quit()),error_handler=failed)
        poll=GLib.timeout_add(10,inspect_request)
        timeout=GLib.timeout_add_seconds(8,lambda:(failed('timeout'),False)[1]); loop.run(); GLib.source_remove(timeout)
        self.assertEqual(errors,[]); self.assertEqual(results[0]['response'],0)
        # Unique caller connection disappearance must close its outstanding panel.
        remote.get_dbus_method('Request',m.BUS_NAME)(json.dumps(dict(request,id='cd'*16)),reply_handler=lambda raw:None,error_handler=lambda error:None)
        context=GLib.MainContext.default()
        import time
        deadline=time.monotonic()+3
        while 'cd'*16 not in server.porthole_choosers.pending and time.monotonic()<deadline: context.iteration(False)
        self.assertIn('cd'*16,server.porthole_choosers.pending); bus.close()
        while server.porthole_choosers.pending and time.monotonic()<deadline: context.iteration(False)
        self.assertEqual(server.porthole_choosers.pending,{})
        self.assertEqual(a.packets[-1],('porthole-file-dialog-cancel','cd'*16))
        server.porthole_chooser_service.remove_from_connection()

class FileRevealTests(unittest.TestCase):
    def test_delivers_only_to_a_single_capable_viewer(self):
        viewer, older = Peer(), Peer()
        viewer.porthole_file_reveal = True
        m.forward_reveal([older, viewer], False, ['file:///Mac/Users/test/A%20B.pdf'])
        m.forward_reveal([older, viewer], True, ['file:///Mac/Users/test'])
        self.assertEqual(viewer.packets, [
            ('porthole-file-reveal', 0, ['/Mac/Users/test/A B.pdf']),
            ('porthole-file-reveal', 1, ['/Mac/Users/test']),
        ])

    def test_rejects_unmapped_paths_and_ambiguous_viewers(self):
        viewer, other = Peer(), Peer()
        viewer.porthole_file_reveal = other.porthole_file_reveal = True
        for value in ['file:///tmp/container-only', 'file://server/Mac/Users/test',
                      'file:///Mac/Users/%2e%2e/test', 'file:///Mac/Users/%00test',
                      'https://example.org/Mac/Users/test']:
            with self.assertRaises(ValueError, msg=value):
                m.forward_reveal([viewer], False, [value])
        with self.assertRaises(ValueError):
            m.forward_reveal([viewer, other], True, ['file:///Mac/Users/test'])
        self.assertEqual(viewer.packets, [])


if __name__ == '__main__': unittest.main()
