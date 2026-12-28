// Run with node --test shell/tests/*.test.cjs. No browser or model needed.
// Boots the real results.js + panel.js / window.js inside a lightweight fake DOM (zero brittle source slicing)
// to verify IME composition flows, WebKitGTK commit-Enter guard, keyCode 229 / Process, and stuck-composing recovery.
const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const { test } = require('node:test');
const vm = require('node:vm');

function bootField(view) {
  const byId = new Map();
  const docListeners = new Map();
  const winListeners = new Map();
  const tauriListeners = new Map();
  const timers = new Map();
  let nextTimer = 0;

  const addL = (map, type, fn) => {
    if (!map.has(type)) map.set(type, new Set());
    map.get(type).add(fn);
  };
  const remL = (map, type, fn) => map.get(type)?.delete(fn);

  class FakeEl {
    constructor(tag) {
      this.tagName = tag.toUpperCase();
      this._id = '';
      this._classes = new Set();
      this._attrs = new Map();
      this.dataset = {};
      this.style = {};
      this.children = [];
      this.parentNode = null;
      this.hidden = false;
      this.disabled = false;
      this.value = '';
      this.textContent = '';
      this.innerHTML = '';
      this.listeners = new Map();
      this.classList = {
        add: (...n) => n.filter(Boolean).forEach((c) => this._classes.add(c)),
        remove: (...n) => n.forEach((c) => this._classes.delete(c)),
        toggle: (c, f) => (f === undefined ? (this._classes.has(c) ? (this._classes.delete(c), false) : (this._classes.add(c), true)) : (f ? this._classes.add(c) : this._classes.delete(c), Boolean(f))),
        contains: (c) => this._classes.has(c),
      };
    }
    get id() { return this._id; }
    set id(v) {
      if (this._id && byId.get(this._id) === this) byId.delete(this._id);
      this._id = String(v || '');
      if (this._id) byId.set(this._id, this);
    }
    get className() { return [...this._classes].join(' '); }
    set className(v) { this._classes = new Set(String(v || '').split(/\s+/).filter(Boolean)); }
    get parentElement() { return this.parentNode; }
    get childElementCount() { return this.children.length; }
    get isConnected() { let c = this; while (c) { if (c === doc.body || c === doc.documentElement) return true; c = c.parentNode; } return false; }
    setAttribute(k, v) { this._attrs.set(k, String(v)); if (k === 'id') this.id = v; }
    getAttribute(k) { return this._attrs.has(k) ? this._attrs.get(k) : null; }
    removeAttribute(k) { this._attrs.delete(k); }
    insertAdjacentHTML(_p, h) { this.innerHTML += String(h); }
    append(...nodes) {
      for (const n of nodes) {
        if (typeof n === 'string') { this.textContent += n; continue; }
        if (n.parentNode) n.remove();
        n.parentNode = this;
        this.children.push(n);
      }
    }
    prepend(...nodes) { for (const n of [...nodes].reverse()) { if (typeof n === 'object') { if (n.parentNode) n.remove(); n.parentNode = this; this.children.unshift(n); } } }
    replaceChildren(...nodes) { for (const c of this.children) c.parentNode = null; this.children = []; this.textContent = ''; this.innerHTML = ''; this.append(...nodes); }
    remove() { if (!this.parentNode) return; const i = this.parentNode.children.indexOf(this); if (i >= 0) this.parentNode.children.splice(i, 1); this.parentNode = null; }
    replaceWith(...nodes) { if (!this.parentNode) return; const p = this.parentNode; const i = p.children.indexOf(this); this.parentNode = null; const ins = nodes.filter((n) => typeof n === 'object'); for (const n of ins) { if (n.parentNode) n.remove(); n.parentNode = p; } p.children.splice(i, 1, ...ins); }
    contains(t) { let c = t; while (c) { if (c === this) return true; c = c.parentNode; } return false; }
    addEventListener(t, fn) { addL(this.listeners, t, fn); }
    removeEventListener(t, fn) { remL(this.listeners, t, fn); }
    dispatch(type, ev = {}) {
      const e = { type, target: this, preventDefault() { this.defaultPrevented = true; }, stopPropagation() {}, ...ev };
      if (typeof this[`on${type}`] === 'function') this[`on${type}`](e);
      for (const fn of [...(this.listeners.get(type) || [])]) fn(e);
      return e;
    }
    click() { this.dispatch('click'); }
    focus() { doc.activeElement = this; }
    select() { this.selectionStart = 0; this.selectionEnd = this.value.length; }
    scrollIntoView() {}
    pause() {}
    load() {}
    getBoundingClientRect() { return { left: 0, top: 0, right: 300, bottom: 40, width: 300, height: 40 }; }
    closest() { return null; }
    querySelectorAll(sel) {
      const found = [];
      const walk = (node) => {
        for (const ch of node.children) {
          if (sel === '[data-id]' && ch.dataset.id !== undefined) found.push(ch);
          else if (sel === '[data-path]' && ch.dataset.path !== undefined) found.push(ch);
          else if (sel === '.chip' && ch._classes.has('chip')) found.push(ch);
          else if (sel === 'video, audio' && (ch.tagName === 'VIDEO' || ch.tagName === 'AUDIO')) found.push(ch);
          else if (sel === '.selected' && ch._classes.has('selected')) found.push(ch);
          else if (sel === '.selected[data-path]' && ch._classes.has('selected') && ch.dataset.path !== undefined) found.push(ch);
          walk(ch);
        }
      };
      walk(this);
      return found;
    }
    querySelector(sel) { return this.querySelectorAll(sel)[0] || null; }
  }

  const doc = {
    documentElement: new FakeEl('html'),
    body: new FakeEl('body'),
    activeElement: null,
    hidden: false,
    createElement: (tag) => new FakeEl(tag),
    getElementById: (id) => byId.get(id) || null,
    addEventListener: (t, fn) => addL(docListeners, t, fn),
    removeEventListener: (t, fn) => remL(docListeners, t, fn),
  };
  doc.documentElement.append(doc.body);

  const ids = view === 'panel'
    ? [['panel', 'main'], ['query', 'input'], ['body', 'section'], ['list', 'div'],
       ['preview', 'div'], ['footer', 'footer'], ['summary', 'span'], ['keys', 'span'], ['activity', 'span']]
    : [['query', 'input'], ['clear', 'button'], ['glass', 'span'], ['kinds', 'nav'],
       ['content', 'main'], ['side', 'aside'], ['menu', 'div'], ['more', 'button'],
       ['toggle-preview', 'button'], ['settings', 'button'], ['status-line', 'button'],
       ['ring', 'span'], ['count', 'span'], ['update', 'button']];
  for (const [id, tag] of ids) {
    const el = new FakeEl(tag);
    el.id = id;
    doc.body.append(el);
  }

  const requests = [];
  const invokes = [];
  const context = vm.createContext({
    window: {
      innerWidth: 1024,
      innerHeight: 768,
      devicePixelRatio: 1,
      addEventListener: (t, fn) => addL(winListeners, t, fn),
      removeEventListener: (t, fn) => remL(winListeners, t, fn),
      dispatchEvent: () => {},
      getSelection: () => ({ toString: () => '' }),
      __TAURI__: {
        core: {
          invoke: (command, args) => {
            invokes.push({ command, args });
            if (command === 'window_info') {
              return Promise.resolve({
                folders: ['/home/user/Docs'], hotkey: null, copilotKey: false, hasCode: true,
                state: { line: '10 files indexed', activity: 'idle', files: 10, searchable: 10 },
              });
            }
            if (command === 'debug_query') return Promise.resolve(null);
            if (command === 'get_history') return Promise.resolve({ recent: [], pinned: [] });
            if (command === 'ask') {
              const req = args.request;
              if (req.op === 'search') {
                let resolve, reject;
                const promise = new Promise((yes, no) => { resolve = yes; reject = no; });
                requests.push({ ...req, resolve, reject });
                return promise;
              }
              requests.push({ ...req, resolve: () => {}, reject: () => {} });
              return Promise.resolve({});
            }
            return Promise.resolve({});
          },
          convertFileSrc: (p) => `asset://${p}`,
        },
        path: { homeDir: async () => '/home/user' },
        event: { listen: (name, fn) => { addL(tauriListeners, name, fn); return Promise.resolve(() => remL(tauriListeners, name, fn)); } },
      },
    },
    document: doc,
    navigator: { platform: 'Linux x86_64', clipboard: { writeText: async () => {} } },
    location: { search: '' },
    innerWidth: 1024,
    innerHeight: 768,
    URLSearchParams,
    CustomEvent: function CustomEvent(t) { this.type = t; },
    IntersectionObserver: class { observe() {} unobserve() {} disconnect() {} },
    getComputedStyle: () => ({ gridTemplateColumns: '180px 180px' }),
    setTimeout: (fn) => { const id = ++nextTimer; timers.set(id, fn); return id; },
    clearTimeout: (id) => timers.delete(id),
    console,
  });

  vm.runInContext(readFileSync(join(__dirname, '../ui/format.js'), 'utf8'), context);
  vm.runInContext(readFileSync(join(__dirname, '../ui/results.js'), 'utf8'), context);
  vm.runInContext(readFileSync(join(__dirname, `../ui/${view}.js`), 'utf8'), context);

  const query = byId.get('query');
  return {
    ctx: context,
    byId,
    query,
    requests,
    invokes,
    state: () => vm.runInContext('state', context),
    event(type, options = {}) { query.dispatch(type, options); },
    input(text, options) { query.value = text; this.event('input', options); },
    flush() { const pending = [...timers.values()]; timers.clear(); for (const fn of pending) fn(); },
    programmatic(text) { query.value = text; vm.runInContext('queryChanged()', context); },
    handedOver(text) { query.value = text; context.initialQuery = text; vm.runInContext('state.query = initialQuery; run()', context); },
    submitted() { return vm.runInContext('state.query', context); },
    fireDocKey(key, opts = {}) {
      const ev = {
        key, target: opts.target || query,
        ctrlKey: false, metaKey: false, altKey: false, shiftKey: false, isComposing: false,
        defaultPrevented: false,
        preventDefault() { this.defaultPrevented = true; },
        stopPropagation() {},
        ...opts,
      };
      for (const fn of [...(docListeners.get('keydown') || [])]) fn(ev);
      return ev;
    },
    fireWin(type, ev = {}) { for (const fn of [...(winListeners.get(type) || [])]) fn(ev); },
    emitTauri(name, payload) { for (const fn of [...(tauriListeners.get(name) || [])]) fn({ payload }); },
  };
}

const settle = async () => { for (let i = 0; i < 8; i++) await Promise.resolve(); };

test('window: an initial search handed over by the panel can be cleared', async () => {
  const f = bootField('window');
  await settle();
  f.requests.length = 0;
  f.handedOver('dog');
  f.input(''); f.flush();
  assert.equal(f.submitted(), '');
  assert.equal(f.requests.filter((r) => r.op === 'search').length, 0);
});

for (const view of ['panel', 'window']) {
  test(`${view}: composition does not search intermediate Japanese text`, async () => {
    const f = bootField(view);
    await settle();
    f.requests.length = 0;
    f.event('compositionstart');
    f.input('とう', { isComposing: true }); f.flush();
    f.input('とうきょう', { isComposing: true }); f.flush();
    assert.equal(f.requests.filter((r) => r.op === 'search' || r.op === 'embed_ahead').length, 0);
    assert.equal(f.query.value, 'とうきょう');
  });

  for (const finalInputFirst of [false, true]) {
    test(`${view}: committed text searches once (final input first: ${finalInputFirst})`, async () => {
      const f = bootField(view);
      await settle();
      f.requests.length = 0;
      f.event('compositionstart');
      f.input('とうきょう', { isComposing: true });
      f.query.value = '東京';
      if (finalInputFirst) f.event('input', { isComposing: false });
      f.event('compositionend');
      if (!finalInputFirst) f.event('input', { isComposing: false });
      f.flush();
      assert.deepEqual(f.requests.filter((r) => r.op === 'embed_ahead').map((r) => r.q), ['東京']);
      assert.deepEqual(f.requests.filter((r) => r.op === 'search' && r.meaning).map((r) => r.q), ['東京']);
    });
  }

  test(`${view}: composition cancels the previous debounce`, async () => {
    const f = bootField(view);
    await settle();
    f.flush();
    f.requests.length = 0;
    f.input('old');
    const before = f.requests.filter((r) => r.op === 'search' || r.op === 'embed_ahead').length;
    f.event('compositionstart'); f.flush();
    assert.equal(f.requests.filter((r) => r.op === 'search' || r.op === 'embed_ahead').length, before);
  });

  for (const fails of [false, true]) {
    test(`${view}: late ${fails ? 'errors' : 'results'} do not interrupt composition`, async () => {
      const f = bootField(view);
      await settle();
      f.requests.length = 0;
      f.input('old'); f.flush();
      const pending = f.requests.filter((r) => r.op === 'search');
      f.event('compositionstart');
      for (const r of pending) {
        if (fails) r.reject(new Error('old request failed'));
        else r.resolve({ hits: [{ path: '/a.txt', kind: 'doc' }], strong: 1, meaning: true });
      }
      await settle();
      assert.equal(f.state().searchError, null);
      if (view === 'panel') assert.equal(f.state().strong.length, 0);
      else assert.equal(f.state().ranked.length, 0);
    });
  }

  test(`${view}: cancelled composition resumes the previous query`, async () => {
    const f = bootField(view);
    await settle();
    f.requests.length = 0;
    f.input('dog');
    f.event('compositionstart'); f.input('ど', { isComposing: true });
    f.query.value = 'dog'; f.event('compositionend'); f.event('input'); f.flush();
    assert.deepEqual(f.requests.filter((r) => r.op === 'search' && r.meaning).map((r) => r.q), ['dog']);
  });

  test(`${view}: ordinary typing and programmatic searches still work`, async () => {
    const f = bootField(view);
    await settle();
    f.requests.length = 0;
    f.input('dog'); f.flush();
    f.programmatic('dog'); f.flush();
    assert.deepEqual(f.requests.filter((r) => r.op === 'search' && r.meaning).map((r) => r.q), ['dog', 'dog']);
    f.input(''); f.flush();
    assert.equal(f.requests.filter((r) => r.op === 'search' && r.meaning).length, 2);
  });

  test(`${view} P0 #2: WebKitGTK commit-Enter after compositionend & keyCode 229 do not launch previous result`, async () => {
    const f = bootField(view);
    await settle();
    f.requests.length = 0;
    f.input('cat'); f.flush();
    for (const r of f.requests.filter((x) => x.op === 'search')) {
      r.resolve({ hits: [{ path: '/home/user/cat.png', kind: 'image' }], strong: 1, meaning: true });
    }
    await settle();
    f.invokes.length = 0;

    // keyCode 229 / Process key is ignored even if isComposing is false
    const procEv = f.fireDocKey('Process', { keyCode: 229 });
    assert.equal(procEv.defaultPrevented, false);

    // WebKitGTK fires compositionend right before commit keydown(Enter) in the same turn
    f.event('compositionstart');
    f.query.value = '猫';
    f.event('compositionend');
    const commitEnter = f.fireDocKey('Enter');
    assert.equal(commitEnter.defaultPrevented, false, 'WebKitGTK trailing commit Enter must not open previous result');
    assert.equal(f.invokes.some((c) => c.command === 'open_path'), false);

    // Once microtask/timer clears justEndedComposition, Enter works normally again
    f.flush();
    for (const r of f.requests.filter((x) => x.op === 'search' && x.q === '猫')) {
      r.resolve({ hits: [{ path: '/home/user/neko.png', kind: 'image' }], strong: 1, meaning: true });
    }
    await settle();
    const realEnter = f.fireDocKey('Enter');
    assert.equal(realEnter.defaultPrevented, true);
    assert.equal(f.invokes.some((c) => c.command === 'open_path' && c.args.path === '/home/user/neko.png'), true);
  });
}

test('panel & window P0 #2: stuck state.composing recovers on panel-shown/blur and window #clear/setFilter', async () => {
  // Panel: mid-composition blur / panel-shown must reset state.composing so typing works again
  const p = bootField('panel');
  await settle();
  p.event('compositionstart');
  assert.equal(p.state().composing, true);
  p.fireWin('blur');
  assert.equal(p.state().composing, false);

  p.event('compositionstart');
  assert.equal(p.state().composing, true);
  p.emitTauri('panel-shown');
  assert.equal(p.state().composing, false);
  p.requests.length = 0;
  p.input('invoice'); p.flush();
  assert.ok(p.requests.some((r) => r.op === 'search' && r.q === 'invoice'));

  // Window: clicking #clear or setFilter while stuck composing resets composing and clears cleanly
  const w = bootField('window');
  await settle();
  w.input('old'); w.flush();
  w.event('compositionstart');
  assert.equal(w.state().composing, true);
  w.byId.get('clear').click();
  assert.equal(w.state().composing, false);
  assert.equal(w.submitted(), '');

  w.event('compositionstart');
  w.ctx.setFilter('documents');
  assert.equal(w.state().composing, false);
});
