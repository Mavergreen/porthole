'use strict';

const {spawn, spawnSync} = require('node:child_process');

const helper = '/usr/local/bin/porthole-file-dialog';
const maxBytes = 262144;
const cancelled = {outcome: 'cancelled'};
const unavailable = {outcome: 'unavailable'};
const installed = new WeakSet();

function reply(output) {
  try {
    const value = JSON.parse(output);
    // Older helpers return response 2 when asked for an unknown mode.
    return value?.response === 2 ? unavailable : value;
  } catch {
    return cancelled;
  }
}

const localBackend = {
  sync(request) {
    const result = spawnSync(helper, ['--native-ui'], {
      input: JSON.stringify(request), maxBuffer: maxBytes, stdio: ['pipe', 'pipe', 'ignore'],
    });
    if (result.error?.code === 'ENOENT') return unavailable;
    return result.status === 0 ? reply(result.stdout) : cancelled;
  },

  start(request) {
    const child = spawn(helper, ['--native-ui'], {stdio: ['pipe', 'pipe', 'ignore']});
    const promise = new Promise(resolve => {
      const chunks = [];
      let size = 0, missing = false;
      child.stdin.on('error', () => {});
      child.stdout.on('data', chunk => {
        size += chunk.length;
        if (size > maxBytes) child.kill();
        else chunks.push(chunk);
      });
      child.once('error', error => { missing = error.code === 'ENOENT'; });
      child.once('close', status => {
        resolve(missing ? unavailable : status === 0 ? reply(Buffer.concat(chunks)) : cancelled);
      });
      child.stdin.end(JSON.stringify(request));
    });
    return {promise, cancel: () => child.kill()};
  },
};

function windowOwner(window) {
  if (window.isDestroyed() || window.isVisible?.() === false) return undefined;
  const handle = window.getNativeWindowHandle();
  const id = Buffer.isBuffer(handle) && handle.length >= 4 && handle.readUInt32LE(0);
  return id ? 'x11:' + id.toString(16) : undefined;
}

function string(value, empty = false) {
  return typeof value === 'string' && (empty || value.length > 0) &&
    !value.includes('\0') && Buffer.byteLength(value) <= 4096;
}

function messageBox(args, Window, sync) {
  const parent = args[0] instanceof Window ? args[0] : undefined;
  if (args.length !== (parent ? 2 : 1)) return undefined;
  const options = args[parent ? 1 : 0];
  if (!options || typeof options !== 'object' || Array.isArray(options)) return undefined;
  const known = ['message', 'title', 'detail', 'buttons', 'defaultId', 'cancelId', 'checkboxLabel',
    'checkboxChecked', 'type', 'noLink', 'normalizeAccessKeys', 'signal'];
  if (Object.keys(options).some(key => !known.includes(key)) || options.normalizeAccessKeys ||
      options.type && options.type !== 'none' || sync && (options.checkboxLabel || options.signal)) return undefined;
  const buttons = options.buttons ?? ['OK'];
  if (!Array.isArray(buttons) || !buttons.length || buttons.length > 16 ||
      !Array.from(buttons).every(button => string(button)) ||
      !string(options.message ?? '', true) || !string(options.title ?? '', true) ||
      !string(options.detail ?? '', true) || !string(options.checkboxLabel ?? '', true) ||
      options.checkboxChecked !== undefined && typeof options.checkboxChecked !== 'boolean') return undefined;
  const automaticCancel = buttons.findIndex(label => /^(cancel|no)$/i.test(label));
  const defaultId = options.defaultId ?? -1;
  const cancelId = options.cancelId ?? (automaticCancel >= 0 ? automaticCancel :
    defaultId === 0 && buttons.length > 1 ? 1 : 0);
  if (!Number.isInteger(defaultId) || defaultId < -1 || defaultId >= buttons.length ||
      !Number.isInteger(cancelId) || cancelId < 0 || cancelId >= buttons.length ||
      options.checkboxChecked && !options.checkboxLabel ||
      options.noLink !== undefined && typeof options.noLink !== 'boolean') return undefined;
  const owner = parent && windowOwner(parent);
  if (parent && !owner) return undefined;
  const title = options.title || options.message || options.detail;
  const message = [options.title && options.message, options.detail !== title && options.detail].filter(Boolean).join('\n\n');
  if (!title || !string(message, true)) return undefined;
  const checkbox = options.checkboxLabel;
  const initial = Boolean(checkbox && options.checkboxChecked);
  const signal = options.signal;
  if (signal && (typeof signal.addEventListener !== 'function' || typeof signal.removeEventListener !== 'function')) return undefined;
  return {parent, signal, cancelId, initial, request: {
    kind: checkbox ? 'form' : 'alert', scope: owner ? 'window' : 'application', ...(owner && {owner}),
    title, message, escape_action: 'button-' + cancelId,
    fields: checkbox ? [{id: 'checkbox', type: 'bool', label: checkbox, initial}] : [],
    actions: buttons.map((label, index) => ({id: 'button-' + index, label, default: index === defaultId})),
  }};
}

function messageResponse(box, result) {
  const selected = result?.outcome === 'accepted'
    ? box.request.actions.findIndex(action => action.id === result.action_id) : -1;
  return {
    response: selected >= 0 ? selected : box.cancelId,
    checkboxChecked: typeof result?.values?.checkbox === 'boolean' ? result.values.checkbox : box.initial,
  };
}

function installMenus(Menu, Window, backend) {
  const prototype = Menu?.prototype;
  const popup = prototype?.popup, close = prototype?.closePopup;
  const activate = typeof prototype?._activate === 'function'
    ? (menu, item) => menu._activate(item.commandId)
    : typeof prototype?._executeCommand === 'function'
      ? (menu, item) => menu._executeCommand({type: 'mouse', shiftKey: false, ctrlKey: false,
        altKey: false, metaKey: false}, item.commandId) : undefined;
  if (!activate || typeof popup !== 'function' || typeof close !== 'function') return;
  const pending = new WeakMap();

  prototype.popup = function(options) {
    const stock = () => popup.apply(this, arguments);
    if (!options || typeof options !== 'object' ||
        Object.keys(options).some(key => !['window', 'frame', 'x', 'y', 'positioningItem', 'sourceType', 'callback'].includes(key)))
      return stock();
    const {window, frame, x = -1, y = -1, positioningItem = -1, sourceType = 'mouse', callback = () => {}} = options;
    const useCursor = x === -1 && y === -1;
    if (frame || positioningItem !== -1 || !['none', 'mouse'].includes(sourceType) ||
        !useCursor && ![x, y].every(value => Number.isInteger(value) && value >= 0 && value <= 65536) ||
        !(window instanceof Window) || typeof callback !== 'function' || this.delegate ||
        typeof this.listenerCount !== 'function' || this.listenerCount('menu-will-show') ||
        this.listenerCount('menu-will-close')) return stock();
    const owner = windowOwner(window), items = this.items?.filter(item => item.visible);
    if (!owner || !items?.length || items.length > 16 || !items.some(item => item.enabled) ||
        items.some(item => !['normal', 'checkbox'].includes(item.type) || item.role || item.icon ||
          item.accelerator || item.sublabel || item.toolTip || !string(item.label) ||
          !Number.isSafeInteger(item.commandId))) return stock();
    const byWindow = pending.get(this) ?? new Map();
    pending.set(this, byWindow);
    const result = {browserWindow: window, x, y, position: positioningItem};
    if (byWindow.has(window.id)) {
      queueMicrotask(callback);
      return result;
    }
    const actions = items.map(item => ({
      id: 'command-' + item.commandId, label: item.label, enabled: Boolean(item.enabled),
      ...(item.type === 'checkbox' && {checked: Boolean(item.checked)}),
    }));
    const request = {
      kind: 'popup', scope: 'window', owner, title: '', fields: [], actions,
      ...(!useCursor && {anchor: {x, y}}),
    };
    const active = backend.start(request);
    let closed = false;
    const cancel = () => { closed = true; active.cancel(); };
    byWindow.set(window.id, cancel);
    window.once('closed', cancel);
    active.promise.then(response => {
      byWindow.delete(window.id);
      window.removeListener('closed', cancel);
      if (closed || window.isDestroyed()) return callback();
      if (response?.outcome === 'unavailable') return stock();
      const item = items.find(item => 'command-' + item.commandId === response?.action_id);
      if (response?.outcome === 'accepted' && item?.enabled && item.visible && this.items.includes(item))
        activate(this, item);
      callback();
    });
    return result;
  };

  prototype.closePopup = function(window) {
    const active = pending.get(this);
    if (!(window instanceof Window)) for (const cancel of active?.values() ?? []) cancel();
    else if (active?.has(window.id)) return active.get(window.id)();
    return close.apply(this, arguments);
  };
}

function install(electron, backend = localBackend) {
  const {app, dialog, BaseWindow: Window, Menu} = electron;
  if (process.platform !== 'linux' && backend === localBackend || process.env.PORTHOLE_NATIVE_UI === '0' ||
      typeof Window?.prototype?.getNativeWindowHandle !== 'function' ||
      typeof dialog?.showMessageBox !== 'function' || typeof dialog?.showMessageBoxSync !== 'function') return false;
  if (installed.has(dialog)) return true;
  const original = dialog.showMessageBox;
  const originalSync = dialog.showMessageBoxSync;
  dialog.showMessageBox = function(...args) {
    const box = app?.isReady?.() === false ? undefined : messageBox(args, Window, false);
    if (!box) return original.apply(this, args);
    if (box.signal?.aborted) return original.apply(this, args);
    const active = backend.start(box.request);
    box.parent?.once('closed', active.cancel);
    box.signal?.addEventListener('abort', active.cancel, {once: true});
    return active.promise.then(result => {
      if (box.parent?.isDestroyed() || box.signal?.aborted) result = cancelled;
      return result?.outcome === 'unavailable' ? original.apply(this, args) : messageResponse(box, result);
    }).finally(() => {
      box.parent?.removeListener('closed', active.cancel);
      box.signal?.removeEventListener('abort', active.cancel);
    });
  };
  dialog.showMessageBoxSync = function(...args) {
    const box = app?.isReady?.() === false ? undefined : messageBox(args, Window, true);
    if (!box) return originalSync.apply(this, args);
    const result = backend.sync(box.request);
    return result?.outcome === 'unavailable' ? originalSync.apply(this, args) : messageResponse(box, result).response;
  };
  installMenus(Menu, Window, backend);
  installed.add(dialog);
  return true;
}

module.exports = {install};
