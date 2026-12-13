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
const settle = async () => { for (let i = 0; i < 6; i++) await Promise.resolve(); };

test('shortcut: returned cancel() handle detaches listeners, releases hotkey, and is strictly idempotent', () => {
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

  // First cancel runs synchronously and cleans everything up.
  stop();
  assert.equal(env.docCount('keydown'), 0);
  assert.equal(env.winCount('blur'), 0);
  assert.equal(env.winCount('pagehide'), 0);
  assert.equal(env.winCount('beforeunload'), 0);
  assert.deepEqual(completions, [[null, null]]);
  assert.equal(onCancelCalls, 1);
  assert.deepEqual(plain(env.calls), [
    { command: 'hold_hotkey', args: { held: true } },
    { command: 'hold_hotkey', args: { held: false } },
  ]);

  // Repeated cancels and late blur events are strict no-ops.
  stop();
  stop();
  env.fireWin('blur');
  assert.equal(completions.length, 1);
  assert.equal(onCancelCalls, 1);
  assert.equal(env.calls.length, 2);
});

test('shortcut: pagehide and beforeunload release held hotkey cleanly', () => {
  for (const eventName of ['pagehide', 'beforeunload', 'blur']) {
    const env = loadShortcut();
    const completions = [];
    env.recordShortcut(() => {}, (shown, problem) => completions.push([shown, problem]));
    env.fireWin(eventName);
    assert.equal(env.docCount('keydown'), 0, `${eventName} detached keydown`);
    assert.deepEqual(completions, [[null, null]], `${eventName} invoked done(null, null)`);
    assert.deepEqual(plain(env.calls.at(-1)), { command: 'hold_hotkey', args: { held: false } });
  }
});

test('shortcut: platform wording, repeat/IME guards, and valid shortcut capture', async () => {
  const linux = loadShortcut({ platform: 'Linux x86_64' });
  const linuxMsgs = [];
  const linuxDone = [];
  linux.recordShortcut((m) => linuxMsgs.push(m), (s, p) => linuxDone.push([s, p]));

  // IME composing key ignored
  let prevented = false;
  linux.fireDoc('keydown', { key: 'a', code: 'KeyA', isComposing: true, preventDefault() { prevented = true; }, stopPropagation() {} });
  assert.equal(prevented, false);
  assert.equal(linuxDone.length, 0);

  // Key repeat ignored without spamming message
  linux.fireDoc('keydown', { key: 'a', code: 'KeyA', repeat: true, preventDefault() { prevented = true; }, stopPropagation() {} });
  assert.equal(prevented, true);
  assert.equal(linuxMsgs.length, 1);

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

  // Windows wording check
  const win = loadShortcut({ platform: 'Win32' });
  const winMsgs = [];
  const stopWin = win.recordShortcut((m) => winMsgs.push(m), () => {});
  win.fireDoc('keydown', { key: 'k', code: 'KeyK', preventDefault() {}, stopPropagation() {} });
  assert.match(winMsgs.at(-1), /Windows key/);
  stopWin();
});
