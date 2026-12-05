# platform: host-agnostic -- runs in the Linux guest or its build
"""Portal backend normalization and real D-Bus lifecycle tests (run in base)."""
import importlib.machinery
import importlib.util
from pathlib import Path
import unittest

path = Path(__file__).resolve().parents[2] / 'base/porthole-file-chooser'
loader = importlib.machinery.SourceFileLoader('porthole_file_chooser', str(path))
spec = importlib.util.spec_from_loader(loader.name, loader)
m = importlib.util.module_from_spec(spec)
loader.exec_module(m)

class Normalization(unittest.TestCase):
    def test_linux_byte_paths_become_utf8_without_trailing_nul(self):
        request = m.chooser_request('ab'*16,'SaveFile','x11:ff','Save',{'current_folder':list(b'/Mac/Users/demo\0'),'current_name':'naïve.pdf'})
        self.assertEqual(request['options']['current_folder'],'/Mac/Users/demo')
        self.assertEqual(request['options']['current_name'],'naïve.pdf')
    def test_invalid_utf8_or_embedded_nul_is_rejected(self):
        for folder in [[255,0],list(b'/Mac/a\0hidden\0')]:
            with self.assertRaises(ValueError): m.chooser_request('ab'*16,'OpenFile','','Open',{'current_folder':folder})
    def test_save_many_byte_arrays_preserve_names(self):
        request=m.chooser_request('ab'*16,'SaveFiles','','Save',{'files':[list(b'one.pdf\0'),list('naïve.pdf'.encode()+b'\0')]})
        self.assertEqual(request['options']['files'],['one.pdf','naïve.pdf'])
    def test_bad_titles_and_nested_options_are_bounded(self):
        for title in ['a'*4097,'a\0b']:
            with self.assertRaises(ValueError): m.chooser_request('ab'*16,'OpenFile','',title,{})

try:
    import dbus
    import dbus.service
    from dbus.mainloop.glib import DBusGMainLoop
    from gi.repository import GLib
except ImportError:
    dbus = None

@unittest.skipIf(dbus is None, 'real D-Bus tests run in the Linux base')
class DBusBackend(unittest.TestCase):
    def test_delayed_reply_cannot_complete_a_reused_handle(self):
        import json,time
        DBusGMainLoop(set_as_default=True)
        bus=dbus.SessionBus(private=True);bus.set_exit_on_disconnect(False); names=[]; calls=[]; results=[]
        names.append(dbus.service.BusName('org.freedesktop.portal.Desktop',bus=bus))
        names.append(dbus.service.BusName(m.TRANSPORT,bus=bus))
        class Transport(dbus.service.Object):
            @dbus.service.method(m.TRANSPORT,in_signature='s',out_signature='s',async_callbacks=('reply','error'))
            def Request(self,raw,reply,error): calls.append((json.loads(str(raw)),reply,error))
        transport=Transport(bus,m.TRANSPORT_PATH);backend=m.create_backend(bus)
        def pump_until(predicate):
            deadline=time.monotonic()+3
            while not predicate() and time.monotonic()<deadline:
                while GLib.MainContext.default().pending():GLib.MainContext.default().iteration(False)
                time.sleep(.005)
            self.assertTrue(predicate())
        handle='/org/freedesktop/portal/desktop/request/test/reuse'
        try:
            for stale in ('valid','malformed','error'):
                calls.clear(); results.clear()
                for title in ('A','B'):
                    backend.choose('OpenFile',handle,'','',title,{},bus.get_unique_name(),lambda status,data:results.append(int(status)),lambda error:None)
                    pump_until(lambda:len(calls)==(1 if title=='A' else 2))
                    if title=='A': backend.finish(handle,1,{})
                first,second=calls
                if stale=='error':first[2](dbus.exceptions.DBusException('lost'))
                else:first[1]('invalid-json' if stale=='malformed' else json.dumps(dict(id=first[0]['id'],response=1,results={})))
                # Drain D-Bus's reply before checking B still owns the handle.
                sentinel=[];bus.get_object('org.freedesktop.DBus','/org/freedesktop/DBus').get_dbus_method('ListNames','org.freedesktop.DBus')(reply_handler=lambda value:sentinel.append(True),error_handler=lambda e:None)
                pump_until(lambda:bool(sentinel))
                self.assertIn(handle,backend.pending,stale)
                self.assertEqual(results,[1],stale)
                second[1](json.dumps(dict(id=second[0]['id'],response=1,results={})))
                pump_until(lambda:handle not in backend.pending)
        finally:
            backend.watch.remove();backend.remove_from_connection();transport.remove_from_connection()
            for owned in (m.BUS_NAME,m.TRANSPORT,'org.freedesktop.portal.Desktop'):bus.release_name(owned)

    def test_async_methods_typed_results_and_request_close(self):
        DBusGMainLoop(set_as_default=True)
        bus=dbus.SessionBus(); names=[]; errors=[]; seen=[]
        names.append(dbus.service.BusName('org.freedesktop.portal.Desktop',bus=bus))
        names.append(dbus.service.BusName(m.TRANSPORT,bus=bus))
        loop=GLib.MainLoop()
        class Transport(dbus.service.Object):
            @dbus.service.method(m.TRANSPORT,in_signature='s',out_signature='s',async_callbacks=('reply','error'))
            def Request(self,raw,reply,error):
                import json
                request=json.loads(str(raw)); seen.append(request)
                if request['title']=='cancel':
                    close=bus.get_object(m.BUS_NAME,'/org/freedesktop/portal/desktop/request/test/cancel',introspect=False)
                    close.get_dbus_method('Close',m.REQUEST)(reply_handler=lambda:None,error_handler=failed)
                elif request['title']=='malformed':
                    reply(json.dumps(dict(id=request['id'],response=0,results=None)))
                else:
                    reply(json.dumps(dict(id=request['id'],response=0,results={'uris':['file:///Mac/private/tmp/new%20file.pdf'],'choices':[['flag','true']],'current_filter':['PDF',[[0,'*.pdf']]],'writable':True})))
            @dbus.service.method(m.TRANSPORT,in_signature='s',out_signature='')
            def Cancel(self,token): seen.append(('cancel',str(token)))
        transport=Transport(bus,m.TRANSPORT_PATH); backend=m.create_backend(bus)
        proxy=bus.get_object(m.BUS_NAME,m.PATH,introspect=False)
        steps=['OpenFile','SaveFile','SaveFiles','malformed','cancel']
        def failed(error): errors.append(str(error)); loop.quit()
        def next_step():
            if not steps: loop.quit(); return False
            operation=steps.pop(0); method='OpenFile' if operation in ('cancel','malformed') else operation
            options=dbus.Dictionary({},signature='sv')
            if operation=='SaveFiles': options['files']=dbus.Array([dbus.ByteArray(b'one.pdf\0')],signature='ay')
            handle='/org/freedesktop/portal/desktop/request/test/'+operation
            def received(response,result):
                try:
                    self.assertEqual(int(response),1 if operation=='cancel' else (2 if operation=='malformed' else 0))
                    if operation not in ('cancel','malformed'):
                        self.assertEqual(list(result['uris']),['file:///Mac/private/tmp/new%20file.pdf'])
                        self.assertEqual(str(result['uris'].signature),'s')
                        self.assertEqual(str(result['choices'].signature),'(ss)')
                        self.assertEqual(str(result['current_filter'][1].signature),'(us)')
                    GLib.idle_add(next_step)
                except Exception as error: failed(error)
            proxy.get_dbus_method(method,m.INTERFACE)(dbus.ObjectPath(handle),'','',operation,options,reply_handler=received,error_handler=failed)
            return False
        timeout=GLib.timeout_add_seconds(12,lambda:(failed('timeout'),False)[1])
        GLib.idle_add(next_step); loop.run();
        if not errors: GLib.source_remove(timeout)
        self.assertEqual(errors,[]); self.assertEqual(len([r for r in seen if isinstance(r,dict)]),5)
        self.assertEqual(backend.pending,{})
        backend.watch.remove();backend.remove_from_connection(); transport.remove_from_connection()
        for owned in (m.BUS_NAME,m.TRANSPORT,'org.freedesktop.portal.Desktop'):bus.release_name(owned)

if __name__ == '__main__': unittest.main()
