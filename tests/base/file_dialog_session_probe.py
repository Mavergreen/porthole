#!/usr/bin/env python3
# platform: host-agnostic -- runs in the Linux guest or its build
"""Full Xpra + portal frontend/backend test; synthetic peer, no user app/profile."""
import json
import os
import socket
import struct
import sys
import time
import traceback
import dbus
from dbus.mainloop.glib import DBusGMainLoop
from gi.repository import GLib
from xpra.net.rencodeplus.rencodeplus import dumps, loads

DBusGMainLoop(set_as_default=True)
bus=dbus.SessionBus(); loop=GLib.MainLoop(); peer=socket.socket(socket.AF_UNIX,socket.SOCK_STREAM)
peer.connect('/tmp/chooser-xpra'); peer.setblocking(False)
buffer=bytearray(); errors=[]; requests=[]; responses=[]; step=[None]; handle=[None]
toolkit=sys.argv[1] if len(sys.argv)>1 else None
fixture=os.environ['PORTHOLE_CHOOSER_FIXTURE']
# These Qt portal clients can subscribe to Response after the method reply.
# Observe its public D-Bus subscription before our synthetic Mac answers;
# let the toolkit finish portal setup before emulating acceptance of a panel.
portal_paths={};portal_matches={};portal_observer=None
if toolkit in ('modes-qml5','modes-qt5','modes-qt6'):
    portal_observer=dbus.SessionBus(private=True)
    def observe_portal(connection,message):
        interface=message.get_interface();member=message.get_member()
        if interface=='org.freedesktop.portal.FileChooser' and member in ('OpenFile','SaveFile'):
            body=message.get_args_list()
            token=str(body[2].get('handle_token',''))
            if token:portal_paths[str(body[1])]='/org/freedesktop/portal/desktop/request/'+str(message.get_sender())[1:].replace('.','_')+'/'+token
        elif interface=='org.freedesktop.DBus' and member=='AddMatch':
            rule=str(message.get_args_list()[0])
            if 'org.freedesktop.portal.Request' in rule and 'Response' in rule:
                portal_matches.setdefault(str(message.get_sender()),[]).append(rule)
    portal_observer.add_message_filter(observe_portal)
    portal_observer.add_match_string("type='method_call',interface='org.freedesktop.portal.FileChooser',eavesdrop='true'")
    portal_observer.add_match_string("type='method_call',interface='org.freedesktop.DBus',member='AddMatch',eavesdrop='true'")

def toolkit_result(request,result):
    packet=['porthole-file-dialog-result',json.dumps(result)]
    if portal_observer is None:send(packet);return
    def subscribed():
        path=portal_paths.get(request['title'])
        rules=[rule for values in portal_matches.values() for rule in values]
        if path and any("path='"+path+"'" in rule for rule in rules):send(packet);return False
        return True
    GLib.timeout_add(5,subscribed)

child=[None]
operations=['OpenFile','SaveFile','SaveFiles','cancel']; success=[False]

def fail(error):
    errors.append(str(error))
    if child[0] is not None:
        try:
            print(open('/tmp/toolkit-probe.log').read()[-6000:],flush=True)
            if child[0].poll() is None: child[0].terminate()
        except OSError: pass
    loop.quit()

def send(packet):
    raw=dumps(tuple(packet)); peer.sendall(struct.pack('!BBBBL',ord('P'),16,0,0,len(raw))+raw)

def close_request():
    if handle[0]:
        obj=bus.get_object('org.freedesktop.portal.Desktop',str(handle[0]),introspect=False)
        obj.get_dbus_method('Close','org.freedesktop.portal.Request')(reply_handler=lambda:None,error_handler=fail)
        return False
    return True

def next_request():
    if toolkit:
        import subprocess
        commands={'electron':['/opt/Signal/signal-desktop','--no-sandbox','--disable-gpu'],
                  'gtk3':['python3','/src/tests/base/toolkit-probes/gtk3.py'],
                  'gtk3-direct':['python3','/src/tests/base/toolkit-probes/gtk3-direct.py'],
                  'cli':['python3','/src/base/porthole-file-dialog','--json'],
                  'cli-direct':['python3','/src/base/porthole-file-dialog','--direct-json'],
                  'tk':['python3','/src/tests/base/toolkit-probes/tk.py'],
                  'gtk4':['python3','/src/tests/base/toolkit-probes/gtk4.py'],
                  'gtk4-direct':['python3','/src/tests/base/toolkit-probes/gtk4-direct.py'],
                  'qt5':['python3','/src/tests/base/toolkit-probes/qt.py','5','native'],
                  'qt6':['python3','/src/tests/base/toolkit-probes/qt.py','6','native'],
                  'qt5-direct':['python3','/src/tests/base/toolkit-probes/qt.py','5','direct'],
                  'qt6-direct':['python3','/src/tests/base/toolkit-probes/qt.py','6','direct'],
                  'java-swing':['java','-cp','/tmp/java-probes','JavaChoosers','swing'],
                  'modes-java-swing':['java','-cp','/tmp/java-probes','JavaModes','swing'],
                  'modes-java-awt':['java','-cp','/tmp/java-probes','JavaModes','awt'],
                  'java-awt':['java','-cp','/tmp/java-probes','JavaChoosers','awt'],
                  'wx':['python3','/src/tests/base/toolkit-probes/wx_probe.py'],
                  'idea':['java','-cp','/tmp/java-probes','IdeaProbe'],
                  'idea-save':['java','-cp','/tmp/java-probes','IdeaProbe','save'],
                  'mozilla':['python3','/src/tests/base/toolkit-probes/mozilla.py']}
        if os.environ.get('PORTHOLE_PROBE_COMMAND'):commands[toolkit]=json.loads(os.environ['PORTHOLE_PROBE_COMMAND'])
        elif toolkit.startswith('modes-') and not toolkit.startswith('modes-java-'):commands[toolkit]=['python3','/src/tests/base/toolkit-probes/modes.py',toolkit[6:]]
        child[0]=subprocess.Popen(commands[toolkit],stdin=subprocess.PIPE,stdout=open('/tmp/toolkit-probe.log','w'),stderr=subprocess.STDOUT)
        if toolkit in ('cli','cli-direct'): child[0].stdin.write(json.dumps(dict(operation='OpenFile',title='Synthetic CLI Open',options={})).encode())
        if not (toolkit.endswith('-lifetime') and toolkit.startswith(('modes-qt4','modes-kio'))):child[0].stdin.close()
        def check_child():
            if child[0].poll() is None: return True
            print(open('/tmp/toolkit-probe.log').read(),flush=True)
            if child[0].returncode!=0: fail('toolkit probe failed, exit '+str(child[0].returncode))
            else: success[0]=True; loop.quit()
            return False
        GLib.timeout_add(50,check_child)
        return False
    if not operations:
        success[0]=True; loop.quit(); return False
    operation=operations.pop(0); step[0]=operation; handle[0]=None
    options=dbus.Dictionary({'handle_token':dbus.String('probe_'+operation)},signature='sv')
    if operation=='SaveFiles': options['files']=dbus.Array([dbus.ByteArray(b'one.pdf\0')],signature='ay')
    proxy=bus.get_object('org.freedesktop.portal.Desktop','/org/freedesktop/portal/desktop',introspect=False)
    proxy.get_dbus_method('OpenFile' if operation=='cancel' else operation,'org.freedesktop.portal.FileChooser')('','Synthetic '+operation,options,reply_handler=lambda value:handle.__setitem__(0,value),error_handler=fail)
    return False

def response(code,results):
    try:
        assert step[0]!='cancel', 'canceled frontend requests should close silently'
        assert int(code)==0,(step[0],code)
        assert str(results['uris'][0]).startswith('file:///Mac/'),results
        responses.append(step[0]); GLib.idle_add(next_request)
    except Exception as error: fail(error)

if not toolkit:bus.add_signal_receiver(response,signal_name='Response',dbus_interface='org.freedesktop.portal.Request')
elif toolkit.startswith('modes-qt'):bus.add_signal_receiver(lambda code,result:print('Portal completed '+str(code),flush=True),signal_name='Response',dbus_interface='org.freedesktop.portal.Request')

def read_peer(fd,condition):
    try:
        data=peer.recv(1048576)
        if not data: raise RuntimeError('Xpra peer disconnected')
        buffer.extend(data)
        while len(buffer)>=8:
            magic,flags,level,index,size=struct.unpack('!BBBBL',buffer[:8])
            if len(buffer)<8+size: break
            raw=bytes(buffer[8:8+size]); del buffer[:8+size]
            assert magic==ord('P') and level==0 and index==0,(magic,level,index)
            packet=loads(raw); name=packet[0].decode() if isinstance(packet[0],bytes) else packet[0]
            if name=='hello':
                caps=packet[1]; assert caps.get('porthole.file-dialogs',caps.get(b'porthole.file-dialogs')) is True,caps
                GLib.idle_add(next_request)
            elif name=='porthole-file-dialog':
                request=json.loads(packet[1]); requests.append(request['operation'])
                if toolkit:
                    mode=request['title'].split(': ',1)[1] if toolkit.startswith('modes-') and request['title'].startswith('Porthole probe: ') else None
                    expected='SaveFile' if mode=='save' else 'OpenFile' if mode else ('SaveFile' if toolkit in ('electron','idea-save') else 'OpenFile')
                    assert request['operation']==expected,request['operation']
                    if toolkit=='idea':
                        assert request['options'].get('multiple') is True,request
                    if toolkit=='idea-save':
                        assert request['options'].get('current_folder')==fixture,request
                        assert request['options'].get('current_name')=='idea-result.txt',request
                    uri='file://'+fixture+'/'+('idea-result.txt' if toolkit=='idea-save' else 'electron-result.pdf' if toolkit=='electron' else 'host.txt')
                    if toolkit=='modes-gtk2':
                        assert request['options'].get('filters')==[['Text',[[0,'*.txt']]]],request
                        assert request['options'].get('current_folder')==fixture,request
                        if mode=='save':assert request['options'].get('current_name')=='draft.pdf',request
                    if mode:
                        if mode=='multiple':assert request['options'].get('multiple'),request
                        if mode=='directory':
                            if toolkit.endswith('-mixed'):assert request['options'].get('choose_files') and request['options'].get('choose_directories'),request
                            else:assert request['options'].get('directory'),request
                        if mode=='save' and toolkit=='modes-tk':assert request['options'].get('default_extension')=='.txt',request
                        uri='file://'+fixture+('/modes-'+toolkit[6:]+'.txt' if mode=='save' else '' if mode=='directory' else '/host.txt')
                    if toolkit.endswith('-suffix'):
                        uri='file://'+fixture+'/'+('report.' if request['options'].get('current_name','').endswith('.') else 'report')
                    if request['title']=='Porthole lifetime':
                        child[0].stdin.write(b'S');child[0].stdin.flush();continue
                    result={'uris':[uri]+(['file://'+fixture+'/relative-link'] if mode=='multiple' else [])}

                    if toolkit.startswith('modes-fltk') and request['options'].get('filters'): result['current_filter']=request['options']['filters'][-1]
                    if request['options'].get('choices'): result['choices']=[[choice[0],'true' if not choice[2] else choice[2][-1][0]] for choice in request['options']['choices']]
                    toolkit_result(request,dict(id=request['id'],response=1 if mode=='cancel' else 0,results={} if mode=='cancel' else result))
                elif step[0]=='cancel': GLib.timeout_add(10,close_request)
                else:
                    uri='file://'+fixture+('/host.txt' if step[0]=='OpenFile' else '/new.pdf')
                    send(['porthole-file-dialog-result',json.dumps(dict(id=request['id'],response=0,results={'uris':[uri]}))])
            elif name=='porthole-file-dialog-cancel':
                if toolkit and toolkit.endswith('-lifetime'):
                    assert 'OWNER_EXIT' not in open('/tmp/toolkit-probe.log').read(),'native request survived owner hide until app exit'
                    responses.append('owner-cancel');child[0].stdin.write(b'C');child[0].stdin.flush();continue
                assert step[0]=='cancel'; responses.append('cancel'); GLib.idle_add(next_request)
            elif name=='disconnect': raise RuntimeError(str(packet))
    except Exception as error:
        traceback.print_exc(); fail(error); return False
    return True

GLib.io_add_watch(peer,GLib.IO_IN|GLib.IO_HUP,read_peer)
GLib.timeout_add_seconds(int(os.environ.get("PORTHOLE_PROBE_TIMEOUT",20)),lambda:(fail('full chooser session timeout'),False)[1])
send(['hello',{'version':'6.5.6','client_type':'PortholeTest','username':'fixture','uuid':'chooser-test','rencodeplus':True,'compressors':[], 'encodings':['rgb'],'windows':False,'keyboard':False,'clipboard':False,'notifications':False,'porthole.file-dialogs':True}])
loop.run(); peer.close()
if errors or not success[0]: raise SystemExit('FAIL '+repr(errors))
if toolkit:
    if toolkit.endswith('-lifetime') and toolkit.startswith(('modes-qt4','modes-kio')):assert responses==['owner-cancel'],responses
    assert len(requests)==int(os.environ.get('PORTHOLE_PROBE_REQUESTS',3 if toolkit=='modes-java-awt' else 4 if toolkit.startswith('modes-') else 1)),requests
    print('PASS real toolkit '+toolkit+' through full native chooser transport',flush=True)
    raise SystemExit(0)
assert requests==['OpenFile','SaveFile','SaveFiles','OpenFile'],requests
assert responses==['OpenFile','SaveFile','SaveFiles','cancel'],responses
print('PASS full Xpra + portal frontend/backend Open/Save/SaveFiles/Close',flush=True)
