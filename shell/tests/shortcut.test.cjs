// Run with node --test shell/tests/*.test.cjs. No browser or model needed.
const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const { test } = require('node:test');
const vm = require('node:vm');

function loadShortcut({ platform = 'Linux x86_64', invokeImpl } = {}) {
  const source = readFileSync(join(__dirname, '../ui/shortcut.js'), 'utf8');
  const calls = [];
  const docListeners = new Map();
  const winListeners = new Map();
  const addTo = (map, type, fn) => {
    if (!map.has(type)) map.set(type, new Set());
    map.get(type).add(fn);
  };
  const removeFrom = (map, type, fn) => map.get(type)?.delete(fn);
  const invoke = invokeImpl || (async (command, args) => {
    calls.push({ command, args });
    if (command === 'set_hotkey') return args.hotkey;
    return null;
  });
  const context = vm.createContext({
    navigator: { platform },
    document: {
      addEventListener: (type, fn) => addTo(docListeners, type, fn),
      removeEventListener: (type, fn) => removeFrom(docListeners, type, fn),
    },
    window: {
      __TAURI__: { core: { invoke } },
      addEventListener: (type, fn) => addTo(winListeners, type, fn),
      removeEventListener: (type, fn) => removeFrom(winListeners, type, fn),
    },
  });
  vm.runInContext(source, context);
  return {
    recordShortcut: context.recordShortcut,
    calls,
    docCount: (type) => docListeners.get(type)?.size || 0,
    winCount: (type) => winListeners.get(type)?.size || 0,
    fireDoc(type, event) { for (const fn of [...(docListeners.get(type) || [])]) fn(event); },
    fireWin(type, event = {}) { for (const fn of [...(winListeners.get(type) || [])]) fn(event); },
  };
}

const plain = (value) => JSON.parse(JSON.stringify(value));
const settle = async () => { for (let i = 0; i < 8; i++) await Promise.resolve(); };

test('shortcut: returned cancel() handle detaches listeners, releases hotkey in order, and is strictly idempotent', async () => {
  const env = loadShortcut();
  const messages = [];
  const completions = [];
  let onCancelCalls = 0;

  const stop = env.recordShortcut(
    (text) => messages.push(text),
    (shown, problem) => completions.push([shown, problem]),
    () => { onCancelCalls += 1; },
  );

  assert.equal(typeof stop, 'function');
  assert.equal(env.docCount('keydown'), 1);
  assert.equal(env.winCount('blur'), 1);
  assert.equal(env.winCount('pagehide'), 1);
  assert.equal(env.winCount('beforeunload'), 1);
  assert.deepEqual(plain(env.calls), [{ command: 'hold_hotkey', args: { held: true } }]);

  // First cancel detaches listeners & calls done/onCancel synchronously, and releases hotkey once hold settles.
  stop();
  assert.equal(env.docCount('keydown'), 0);
  assert.equal(env.winCount('blur'), 0);
  assert.equal(env.winCount('pagehide'), 0);
  assert.equal(env.winCount('beforeunload'), 0);
  assert.deepEqual(completions, [[null, null]]);
  assert.equal(onCancelCalls, 1);
  await settle();
  assert.deepEqual(plain(env.calls), [
    { command: 'hold_hotkey', args: { held: true } },
    { command: 'hold_hotkey', args: { held: false } },
  ]);

  // Repeated cancels and late blur events are strict no-ops.
  stop();
  stop();
  env.fireWin('blur');
  await settle();
  assert.equal(completions.length, 1);
  assert.equal(onCancelCalls, 1);
  assert.equal(env.calls.length, 2);
});

test('shortcut: hold_hotkey(false) sequences strictly after pending hold_hotkey(true) promise', async () => {
  let resolveHold;
  const calls = [];
  const env = loadShortcut({
    invokeImpl: (command, args) => {
      calls.push({ command, args });
      if (command === 'hold_hotkey' && args.held === true) {
        return new Promise((resolve) => { resolveHold = resolve; });
      }
      return Promise.resolve(command === 'set_hotkey' ? args.hotkey : null);
    },
  });

  const stop = env.recordShortcut(() => {}, () => {});
  assert.deepEqual(plain(calls), [{ command: 'hold_hotkey', args: { held: true } }]);

  // Cancel while hold_hotkey(true) is still in flight -> hold_hotkey(false) must wait!
  stop();
  await settle();
  assert.deepEqual(plain(calls), [{ command: 'hold_hotkey', args: { held: true } }]);

  // Once hold_hotkey(true) resolves, hold_hotkey(false) fires cleanly.
  resolveHold();
  await settle();
  assert.deepEqual(plain(calls), [
    { command: 'hold_hotkey', args: { held: true } },
    { command: 'hold_hotkey', args: { held: false } },
  ]);
});

test('shortcut: pagehide, beforeunload, and blur release held hotkey cleanly', async () => {
  for (const eventName of ['pagehide', 'beforeunload', 'blur']) {
    const env = loadShortcut();
    const completions = [];
    env.recordShortcut(() => {}, (shown, problem) => completions.push([shown, problem]));
    env.fireWin(eventName);
    await settle();
    assert.equal(env.docCount('keydown'), 0, `${eventName} detached keydown`);
    assert.deepEqual(completions, [[null, null]], `${eventName} invoked done(null, null)`);
    assert.deepEqual(plain(env.calls.at(-1)), { command: 'hold_hotkey', args: { held: false } });
  }
});

test('shortcut: platform wording, repeat/IME guards, AltGr, Ctrl+Escape, Numpad, and valid shortcut capture', async () => {
  const linux = loadShortcut({ platform: 'Linux x86_64' });
  const linuxMsgs = [];
  const linuxDone = [];
  linux.recordShortcut((m) => linuxMsgs.push(m), (s, p) => linuxDone.push([s, p]));

  // IME composing key ignored (both isComposing and keyCode 229)
  let prevented = false;
  linux.fireDoc('keydown', { key: 'a', code: 'KeyA', isComposing: true, preventDefault() { prevented = true; }, stopPropagation() {} });
  assert.equal(prevented, false);
  linux.fireDoc('keydown', { key: 'Process', code: 'KeyA', keyCode: 229, preventDefault() { prevented = true; }, stopPropagation() {} });
  assert.equal(prevented, false);
  assert.equal(linuxDone.length, 0);

  // Key repeat ignored without spamming message
  linux.fireDoc('keydown', { key: 'a', code: 'KeyA', repeat: true, preventDefault() { prevented = true; }, stopPropagation() {} });
  assert.equal(prevented, true);
  assert.equal(linuxMsgs.length, 1);

  // AltGr ignored (never captured as Ctrl+Alt+Q)
  linux.fireDoc('keydown', {
    key: '@', code: 'KeyQ', ctrlKey: true, altKey: true,
    getModifierState: (mod) => mod === 'AltGraph',
    preventDefault() {}, stopPropagation() {},
  });
  assert.equal(linuxDone.length, 0);
  assert.match(linuxMsgs.at(-1), /AltGr/);

  // Ctrl+Escape does NOT cancel recording
  linux.fireDoc('keydown', {
    key: 'Escape', code: 'Escape', ctrlKey: true,
    preventDefault() {}, stopPropagation() {},
  });
  assert.equal(linuxDone.length, 0);
  assert.equal(linux.docCount('keydown'), 1);
  assert.match(linuxMsgs.at(-1), /Escape/);

  // Unsupported non-modifier key gives feedback instead of acting silently like a modifier
  linux.fireDoc('keydown', {
    key: 'PrintScreen', code: 'PrintScreen', ctrlKey: true,
    preventDefault() {}, stopPropagation() {},
  });
  assert.equal(linuxDone.length, 0);
  assert.match(linuxMsgs.at(-1), /can't be used/);

  // Unmodified key uses "Super" on Linux (not "the Windows key")
  linux.fireDoc('keydown', { key: 'a', code: 'KeyA', preventDefault() {}, stopPropagation() {} });
  assert.match(linuxMsgs.at(-1), /Super/);
  assert.doesNotMatch(linuxMsgs.at(-1), /Windows key/);

  // Valid Ctrl+Shift+Space completes and releases hold_hotkey
  linux.fireDoc('keydown', {
    key: ' ', code: 'Space', ctrlKey: true, shiftKey: true, altKey: false, metaKey: false,
    preventDefault() {}, stopPropagation() {},
  });
  await settle();
  assert.equal(linux.docCount('keydown'), 0);
  assert.deepEqual(linuxDone, [['Ctrl+Shift+Space', null]]);
  assert.deepEqual(plain(linux.calls), [
    { command: 'hold_hotkey', args: { held: true } },
    { command: 'set_hotkey', args: { hotkey: 'Ctrl+Shift+Space' } },
    { command: 'hold_hotkey', args: { held: false } },
  ]);

  // Numpad0-9 capture works cleanly
  const numEnv = loadShortcut({ platform: 'Win32' });
  const numDone = [];
  numEnv.recordShortcut(() => {}, (s, p) => numDone.push([s, p]));
  numEnv.fireDoc('keydown', {
    key: '5', code: 'Numpad5', ctrlKey: true, altKey: true,
    preventDefault() {}, stopPropagation() {},
  });
  await settle();
  assert.deepEqual(numDone, [['Ctrl+Alt+Numpad5', null]]);

  // Windows wording check + unmodified Escape cancels
  const win = loadShortcut({ platform: 'Win32' });
  const winMsgs = [];
  const winDone = [];
  win.recordShortcut((m) => winMsgs.push(m), (s, p) => winDone.push([s, p]));
  win.fireDoc('keydown', { key: 'k', code: 'KeyK', preventDefault() {}, stopPropagation() {} });
  assert.match(winMsgs.at(-1), /Windows key/);
  win.fireDoc('keydown', { key: 'Escape', code: 'Escape', preventDefault() {}, stopPropagation() {} });
  await settle();
  assert.deepEqual(winDone, [[null, null]]);
});
