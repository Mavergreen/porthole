# platform: host-agnostic -- runs in the Linux guest or its build
"""Real helper lifetime/provider tests on a disposable session bus."""
import json,os,subprocess,time,unittest
from pathlib import Path
import dbus,dbus.service
from dbus.mainloop.glib import DBusGMainLoop
from gi.repository import GLib
DBusGMainLoop(set_as_default=True)
CLIENT=Path(__file__).resolve().parents[2]/'base/porthole-file-dialog'
class ClientLifetime(unittest.TestCase):
    def run_client(self,direct):
        child=subprocess.Popen(['python3',str(CLIENT),'--direct-json' if direct else '--json'],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
        child.stdin.write(json.dumps(dict(operation='OpenFile',title='Synthetic',options={})));child.stdin.close()
        deadline=time.monotonic()+4
        while child.poll() is None and time.monotonic()<deadline:
            while GLib.MainContext.default().pending():GLib.MainContext.default().iteration(False)
            time.sleep(.005)
        timed_out=child.poll() is None
        if timed_out:child.kill();child.wait()
        output=child.stdout.read();error=child.stderr.read();child.stdout.close();child.stderr.close()
        self.assertFalse(timed_out,'helper waited after service disappearance: '+error)
        self.assertEqual(json.loads(output)['response'],2,output)
        self.assertEqual(json.loads(output)['files'],[],output)
    def test_direct_checks_provider_before_dispatch_and_acceptance(self):
        bus=dbus.SessionBus(private=True);bus.set_exit_on_disconnect(False);name=dbus.service.BusName('dev.mavergreen.Porthole.FileDialogs',bus=bus);seen=[]
        class Transport(dbus.service.Object):
            @dbus.service.method('dev.mavergreen.Porthole.FileDialogs',in_signature='s',out_signature='s')
            def Request(self,raw):
                seen.append(True);os.rename('/Mac/Users','/Mac/Users.unavailable')
                request=json.loads(str(raw));return json.dumps(dict(id=request['id'],response=0,results={'uris':['file:///Mac/tmp/fixture']}))
        transport=Transport(bus,'/dev/mavergreen/Porthole/FileDialogs')
        try:
            self.run_client(True);self.assertEqual(seen,[True])
            # Provider still missing: a second request must never be dispatched.
            seen.clear();self.run_client(True);self.assertEqual(seen,[])
        finally:
            if os.path.isdir('/Mac/Users.unavailable'):os.rename('/Mac/Users.unavailable','/Mac/Users')
            transport.remove_from_connection();bus.release_name('dev.mavergreen.Porthole.FileDialogs')
    def test_frontend_owner_loss_retires_request_without_human_timeout(self):
        bus=dbus.SessionBus(private=True);bus.set_exit_on_disconnect(False);name=dbus.service.BusName('org.freedesktop.portal.Desktop',bus=bus)
        class Frontend(dbus.service.Object):
            @dbus.service.method('org.freedesktop.portal.FileChooser',in_signature='ssa{sv}',out_signature='o',sender_keyword='sender')
            def OpenFile(self,parent,title,options,sender=None):
                handle='/org/freedesktop/portal/desktop/request/'+str(sender)[1:].replace('.','_')+'/'+str(options['handle_token'])
                GLib.timeout_add(50,lambda:(bus.release_name('org.freedesktop.portal.Desktop'),False)[1])
                return dbus.ObjectPath(handle)
        frontend=Frontend(bus,'/org/freedesktop/portal/desktop')
        try:self.run_client(False)
        finally:frontend.remove_from_connection()
if __name__=='__main__':unittest.main()
