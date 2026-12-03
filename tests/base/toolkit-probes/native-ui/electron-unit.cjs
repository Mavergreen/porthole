'use strict';

const assert = require('node:assert/strict');
const {EventEmitter} = require('node:events');
const {install} = require('../../../../base/native-ui/electron.cjs');

class Window extends EventEmitter {
  constructor(id) { super(); this.id = id; }
  isDestroyed() { return false; }
  getNativeWindowHandle() {
    const handle = Buffer.alloc(8);
    handle.writeUInt32LE(this.id);
    return handle;
  }
}
class Menu extends EventEmitter {
  popup() { ++stock; }
  closePopup() { ++stock; }
  _executeCommand(event, id) { invoked.push([event, id]); }
}

const win = new Window(20);
const first = new Window(12);
let stock = 0;
let ready = true;
let current;
let release;
const invoked = [];
const electron = {app: {isReady: () => ready}, BaseWindow: Window, Menu, dialog: {
  showMessageBox() {
    if (!ready) throw new Error('App is not ready');
    ++stock;
    return Promise.resolve('stock');
  },
  showMessageBoxSync() { ++stock; return 'stock'; },
}};
const backend = {
  sync(request) { current = request; return {outcome: 'accepted', action_id: 'button-1', values: {}}; },
  start(request) {
    current = request;
    return {
      promise: new Promise(resolve => { release = resolve; }),
      cancel: () => release({outcome: 'cancelled'}),
    };
  },
};

(async () => {
  assert.equal(install({}, backend), false);
  assert.equal(install(electron, backend), true);
  ready = false;
  assert.throws(() => electron.dialog.showMessageBox({message: 'Too early'}), /not ready/);
  ready = true;
  assert.equal(electron.dialog.showMessageBoxSync(first, {message: 'Continue?', buttons: ['No', 'Yes']}), 1);
  assert.equal(current.owner, 'x11:c');
  assert(current.actions.every(action => !action.default));
  let danger = electron.dialog.showMessageBox(first, {
    message: 'Choose an action', buttons: ['Delete', 'Keep'], defaultId: 0,
  });
  assert.equal(current.escape_action, 'button-1');
  release({outcome: 'cancelled'});
  assert.deepEqual(await danger, {response: 1, checkboxChecked: false});

  const options = {message: 'Continue?', buttons: ['Yes', 'No'], checkboxLabel: 'Remember', checkboxChecked: true};
  let pending = electron.dialog.showMessageBox(win, options);
  assert.equal(current.kind, 'form');
  assert.equal(current.owner, 'x11:14');
  assert.equal(current.escape_action, 'button-1');
  release({outcome: 'accepted', action_id: 'button-1', values: {checkbox: false}});
  assert.deepEqual(await pending, {response: 1, checkboxChecked: false});

  pending = electron.dialog.showMessageBox(win, options);
  win.emit('closed');
  assert.deepEqual(await pending, {response: 1, checkboxChecked: true});
  assert.equal(await electron.dialog.showMessageBox({message: 'Styled', type: 'error'}), 'stock');
  pending = electron.dialog.showMessageBox({message: 'Unavailable'});
  release({outcome: 'unavailable'});
  assert.equal(await pending, 'stock');

  const menu = new Menu();
  menu.items = [
    {commandId: 2, type: 'normal', label: 'One', visible: true, enabled: false},
    {commandId: 4, type: 'checkbox', label: 'Two', visible: true, enabled: true, checked: true},
  ];
  let closed = 0;
  assert.deepEqual(menu.popup({window: win, x: 30, y: 40, callback: () => ++closed}),
    {browserWindow: win, x: 30, y: 40, position: -1});
  assert.deepEqual(current.anchor, {x: 30, y: 40});
  assert.equal(current.owner, 'x11:14');
  assert.equal(current.actions[0].enabled, false);
  assert.equal(current.actions[1].checked, true);
  release({outcome: 'accepted', action_id: 'command-4', values: {}});
  await new Promise(setImmediate);
  assert.equal(invoked[0][1], 4);
  assert.equal(closed, 1);
  menu.popup({window: win, callback: () => ++closed});
  menu.closePopup(win);
  await new Promise(setImmediate);
  assert.equal(invoked.length, 1);
  assert.equal(closed, 2);
  menu.items.push({type: 'submenu', visible: true});
  menu.popup({window: win, callback: () => ++closed});
  assert.equal(stock, 3);
  console.log('PASS Electron message box and flat menu adapter');
})().catch(error => { console.error(error); process.exitCode = 1; });
