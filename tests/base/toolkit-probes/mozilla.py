# platform: host-agnostic -- runs in the Linux guest or its build
"""Ephemeral Firefox profile and loopback-only Marionette test, never user data."""
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import time

with tempfile.TemporaryDirectory(prefix='porthole-firefox-') as profile:
    prefs={'browser.startup.homepage':'about:blank','browser.shell.checkDefaultBrowser':False,'browser.startup.firstrunSkipsHomepage':True,'datareporting.policy.dataSubmissionEnabled':False,'toolkit.telemetry.enabled':False,'marionette.port':2828}
    Path(profile,'user.js').write_text(''.join('user_pref('+json.dumps(key)+','+json.dumps(value)+');\n' for key,value in prefs.items()))
    env=dict(os.environ,MOZ_DISABLE_CONTENT_SANDBOX='1')
    browser=subprocess.Popen([os.environ.get('PORTHOLE_FIREFOX', 'firefox-esr'),'--no-remote','--new-instance','--profile',profile,'--marionette','--remote-allow-system-access','about:blank'],env=env,stdout=subprocess.DEVNULL,stderr=None if os.environ.get('PORTHOLE_FIREFOX_UI') == '1' else subprocess.DEVNULL)
    try:
        deadline=time.monotonic()+12
        while True:
            try: connection=socket.create_connection(('127.0.0.1',2828),timeout=1);break
            except OSError:
                if time.monotonic()>deadline:raise
                time.sleep(.05)
        connection.settimeout(15)
        def read():
            length=b''
            while not length.endswith(b':'):
                part=connection.recv(1)
                if not part:raise RuntimeError('Marionette disconnected')
                length+=part
            size=int(length[:-1]);assert size<1048576
            data=bytearray()
            while len(data)<size:data.extend(connection.recv(size-len(data)))
            return json.loads(data)
        greeting=read();assert greeting['marionetteProtocol']==3
        sequence=0
        def call(command,parameters):
            global sequence
            sequence+=1;raw=json.dumps([0,sequence,command,parameters]).encode()
            connection.sendall(str(len(raw)).encode()+b':'+raw)
            response=read();assert response[0]==1 and response[1]==sequence,response
            assert response[2] is None,response[2]
            return response[3]
        call('WebDriver:NewSession',{'capabilities':{}})
        if os.environ.get('PORTHOLE_FIREFOX_UI') == '1':
            execute = {'args': [], 'newSandbox': True, 'sandbox': 'default',
                       'filename': 'porthole-firefox-ui-probe', 'line': 1}
            call('WebDriver:ExecuteScript', {**execute, 'script': """
                window.setTimeout(() => { document.title = window.prompt('Synthetic prompt', 'initial'); }, 500);
            """})
            deadline = time.monotonic() + 6
            while True:
                try:
                    prompt = call('WebDriver:GetAlertText', {})['value']
                    break
                except AssertionError:
                    if time.monotonic() > deadline:
                        raise
                    time.sleep(.05)
            assert prompt == 'Synthetic prompt'
            call('WebDriver:SendAlertText', {'text': 'from fixture'})
            call('WebDriver:AcceptAlert', {})
            assert call('WebDriver:GetTitle', {})['value'] == 'from fixture'
            call('WebDriver:PerformActions', {'actions': [{
                'type': 'pointer', 'id': 'mouse', 'parameters': {'pointerType': 'mouse'},
                'actions': [{'type': 'pointerMove', 'origin': 'viewport', 'x': 60, 'y': 60},
                            {'type': 'pointerDown', 'button': 2}, {'type': 'pointerUp', 'button': 2}],
            }]})
            call('Marionette:SetContext', {'value': 'chrome'})
            menu = call('WebDriver:ExecuteAsyncScript', {**execute, 'script': """
                const done = arguments[arguments.length - 1];
                const menu = document.getElementById('contentAreaContextMenu');
                function shown() {
                    const visible = Array.from(menu.children).some(item => !item.hidden && item.localName === 'menuitem');
                    menu.hidePopup();
                    done(visible);
                }
                if (menu.state === 'open') shown();
                else menu.addEventListener('popupshown', shown, {once: true});
            """})
            assert menu['value'] is True
            print('PASS Firefox stock prompt and contextual XUL menu', flush=True)
        else:
            call('Marionette:SetContext',{'value':'chrome'})
            result=call('WebDriver:ExecuteAsyncScript',{'script':'''const done=arguments[arguments.length-1];
    const picker=Cc['@mozilla.org/filepicker;1'].createInstance(Ci.nsIFilePicker);
    picker.init(window.browsingContext,'Synthetic Mozilla Open',Ci.nsIFilePicker.modeOpen);
    picker.open(code=>{if(code!==Ci.nsIFilePicker.returnOK){done({error:'canceled'});return;}
    const stream=Cc['@mozilla.org/network/file-input-stream;1'].createInstance(Ci.nsIFileInputStream);stream.init(picker.file,1,0,0);
    const input=Cc['@mozilla.org/scriptableinputstream;1'].createInstance(Ci.nsIScriptableInputStream);input.init(stream);const data=input.read(input.available());input.close();
    done({path:picker.file.path,data});});''','args':[],'newSandbox':True,'sandbox':'default','filename':'porthole-picker-probe','line':1})
            value=result.get('value',result)
            assert value.get('path','').startswith('/Mac/'),value
            assert value['data']=='host fixture\n'
            print('PASS Mozilla native file picker and live file I/O',flush=True)
        call('WebDriver:DeleteSession',{})
        connection.close()
    finally:
        browser.terminate()
        try:browser.wait(timeout=3)
        except subprocess.TimeoutExpired:browser.kill();browser.wait()
