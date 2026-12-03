'use strict';
const assert = require('node:assert/strict');
const {once} = require('node:events');
const electron = require('electron');
const {app, BrowserWindow, dialog, Menu} = electron;

app.whenReady().then(async () => {
  const fs = require('node:fs');
  const installed = '/usr/local/lib/porthole-native-ui/electron.cjs';
  const adapter = fs.existsSync(installed) ? installed : '/tmp/native-ui-fixture/base/native-ui/electron.cjs';
  assert(require(adapter).install(electron));
  const first = new BrowserWindow({show: false, width: 320, height: 200, x: 60, y: 60});
  const second = new BrowserWindow({show: false, width: 320, height: 200, x: 400, y: 60});
  first.show();
  second.show();
  await new Promise(resolve => setTimeout(resolve, 400));
  const options = {title: 'Synthetic Electron', message: 'Proceed?', buttons: ['Proceed', 'Cancel'], defaultId: 0, cancelId: 1};
  assert.deepEqual(await dialog.showMessageBox(second, {...options, checkboxLabel: 'Remember'}), {
    response: 0, checkboxChecked: true,
  });
  console.log('PASS Electron asynchronous message box');
  assert.equal(dialog.showMessageBoxSync(first, options), 0);
  console.log('PASS Electron synchronous message box');
  const selected = new (require('node:events').EventEmitter)();
  const menu = Menu.buildFromTemplate([
    {label: 'Disabled', enabled: false, click: () => assert.fail('disabled command')},
    {label: 'Choose', type: 'checkbox', click: item => selected.emit('chosen', item.checked)},
  ]);
  const click = once(selected, 'chosen');
  menu.popup({window: second, x: 35, y: 48});
  assert.deepEqual(await click, [true]);
  console.log('PASS real Electron', process.versions.electron, 'dialog.sync, dialog.async, and Menu.popup');
  app.exit(0);
}).catch(error => { console.error(error); app.exit(1); });
