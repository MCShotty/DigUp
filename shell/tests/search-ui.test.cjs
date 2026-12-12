// Run with node --test shell/tests/*.test.cjs. No browser or model needed.
// Loads the real results.js + panel.js / window.js inside a lightweight fake DOM to verify
// P0/P1 UI interactions: double-click selection, folder refresh, filter/code chips, error
// recovery, keyboard traps, media/button isolation, double video playback, and drag cleanup.
const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const { test } = require('node:test');
const vm = require('node:vm');

function makeDOM(rootIds, { search = '', innerWidth = 1024, innerHeight = 768, platform = 'Linux x86_64' } = {}) {
  const byId = new Map();
  const docListeners = new Map();
  const winListeners = new Map();
  const tauriListeners = new Map();

  const addL = (map, type, fn) => {
    if (!map.has(type)) map.set(type, new Set());
    map.get(type).add(fn);
  };
  const remL = (map, type, fn) => map.get(type)?.delete(fn);

  class FakeElement {
    constructor(tag) {
      this.tagName = tag.toUpperCase();
      this._id = '';
      this._classes = new Set();
      this._attrs = new Map();
      this.dataset = {};
      this.style = {};
      this.children = [];
      this.parentNode = null;
      this._text = '';
      this._html = '';
      this.hidden = false;
      this.disabled = false;
      this.value = '';
      this.dir = '';
      this.title = '';
      this.src = '';
      this.paused = false;
      this.pauseCalls = 0;
      this.loadCalls = 0;
      this.listeners = new Map();
      this.classList = {
        add: (...names) => names.filter(Boolean).forEach((n) => this._classes.add(n)),
        remove: (...names) => names.forEach((n) => this._classes.delete(n)),
        toggle: (name, force) => {
          if (force === undefined) {
            if (this._classes.has(name)) { this._classes.delete(name); return false; }
            this._classes.add(name); return true;
          }
          if (force) this._classes.add(name); else this._classes.delete(name);
          return Boolean(force);
        },
        contains: (name) => this._classes.has(name),
      };
    }
    get id() { return this._id; }
    set id(val) {
      if (this._id && byId.get(this._id) === this) byId.delete(this._id);
      this._id = String(val || '');
      if (this._id) byId.set(this._id, this);
    }
    get className() { return [...this._classes].join(' '); }
    set className(val) {
      this._classes = new Set(String(val || '').split(/\s+/).filter(Boolean));
    }
    get parentElement() { return this.parentNode; }
    get childElementCount() { return this.children.length; }
    get isConnected() {
      let cur = this;
      while (cur) {
        if (cur === doc.body || cur === doc.documentElement) return true;
        cur = cur.parentNode;
      }
      return false;
    }
    get textContent() {
      if (!this.children.length) return this._text || this._html.replace(/<[^>]*>/g, '');
      return this._text + this.children.map((c) => (typeof c === 'string' ? c : c.textContent)).join('');
    }
    set textContent(val) {
      for (const c of this.children) if (c && typeof c === 'object') c.parentNode = null;
      this.children = [];
      this._html = '';
      this._text = String(val ?? '');
    }
    get innerHTML() { return this._html; }
    set innerHTML(val) {
      for (const c of this.children) if (c && typeof c === 'object') c.parentNode = null;
      this.children = [];
      this._text = '';
      this._html = String(val ?? '');
    }
    setAttribute(name, value) {
      this._attrs.set(name, String(value));
      if (name === 'id') this.id = value;
    }
    getAttribute(name) { return this._attrs.has(name) ? this._attrs.get(name) : null; }
    removeAttribute(name) {
      this._attrs.delete(name);
      if (name === 'src') this.src = '';
    }
    insertAdjacentHTML(_pos, html) { this._html += String(html); }
    append(...nodes) {
      for (const n of nodes) {
        if (typeof n === 'string') { this._text += n; continue; }
        if (n.parentNode) n.remove();
        n.parentNode = this;
        this.children.push(n);
      }
    }
    prepend(...nodes) {
      for (const n of [...nodes].reverse()) {
        if (typeof n === 'string') { this._text = n + this._text; continue; }
        if (n.parentNode) n.remove();
        n.parentNode = this;
        this.children.unshift(n);
      }
    }
    replaceChildren(...nodes) {
      for (const c of this.children) c.parentNode = null;
      this.children = [];
      this._text = '';
      this._html = '';
      this.append(...nodes);
    }
    remove() {
      if (!this.parentNode) return;
      const idx = this.parentNode.children.indexOf(this);
      if (idx >= 0) this.parentNode.children.splice(idx, 1);
      this.parentNode = null;
    }
    replaceWith(...nodes) {
      if (!this.parentNode) return;
      const parent = this.parentNode;
      const idx = parent.children.indexOf(this);
      this.parentNode = null;
      const inserted = nodes.filter((n) => typeof n === 'object');
      for (const n of inserted) { if (n.parentNode) n.remove(); n.parentNode = parent; }
      parent.children.splice(idx, 1, ...inserted);
    }
    contains(target) {
      let cur = target;
      while (cur) { if (cur === this) return true; cur = cur.parentNode; }
      return false;
    }
    addEventListener(type, fn) { addL(this.listeners, type, fn); }
    removeEventListener(type, fn) { remL(this.listeners, type, fn); }
    dispatch(type, event = {}) {
      const ev = { type, target: this, preventDefault() { this.defaultPrevented = true; }, stopPropagation() {}, ...event };
      if (typeof this[`on${type}`] === 'function') this[`on${type}`](ev);
      for (const fn of [...(this.listeners.get(type) || [])]) fn(ev);
      return ev;
    }
    click() {
      if (this.disabled) return;
      this.dispatch('click');
    }
    focus() { doc.activeElement = this; }
    select() { this.selectionStart = 0; this.selectionEnd = this.value.length; }
    scrollIntoView() {}
    pause() { this.paused = true; this.pauseCalls += 1; }
    load() { this.loadCalls += 1; }
    play() { this.paused = false; return Promise.resolve(); }
    getBoundingClientRect() {
      const h = parseFloat(this.style.height) || 56;
      const top = parseFloat(this.style.top) || 0;
      return { left: 100, top, right: 880, bottom: top + h, width: 780, height: h };
    }
    matches(selector) {
      return selector.split(',').map((s) => s.trim()).some((part) => {
        if (part.includes(' ')) {
          const segs = part.split(/\s+/);
          if (!this.matches(segs[segs.length - 1])) return false;
          let cur = this.parentNode;
          for (let i = segs.length - 2; i >= 0; i--) {
            while (cur && !cur.matches(segs[i])) cur = cur.parentNode;
            if (!cur) return false;
            cur = cur.parentNode;
          }
          return true;
        }
        let rest = part;
        let notSel = null;
        const notMatch = rest.match(/:not\(([^)]+)\)/);
        if (notMatch) {
          notSel = notMatch[1];
          rest = rest.replace(notMatch[0], '');
        }
        if (notSel && this.matches(notSel)) return false;
        if (rest === ':disabled') return Boolean(this.disabled);
        const tagMatch = rest.match(/^([a-zA-Z0-9]+)/);
        if (tagMatch && this.tagName !== tagMatch[1].toUpperCase()) return false;
        for (const cls of rest.matchAll(/\.([a-zA-Z0-9_-]+)/g)) {
          if (!this._classes.has(cls[1])) return false;
        }
        for (const attr of rest.matchAll(/\[([^=\]]+)(?:=['"]?([^'"\]]+)['"]?)?\]/g)) {
          const [, k, v] = attr;
          const actual = k.startsWith('data-')
            ? this.dataset[k.slice(5).replace(/-([a-z])/g, (_, c) => c.toUpperCase())]
            : this.getAttribute(k);
          if (v === undefined) { if (actual == null) return false; }
          else if (String(actual) !== v) return false;
        }
        return true;
      });
    }
    closest(selector) {
      let cur = this;
      while (cur) {
        if (cur.matches(selector)) return cur;
        cur = cur.parentNode;
      }
      return null;
    }
    querySelectorAll(selector) {
      const found = [];
      const walk = (node) => {
        for (const child of node.children) {
          if (child.matches(selector)) found.push(child);
          walk(child);
        }
      };
      walk(this);
      return found;
    }
    querySelector(selector) { return this.querySelectorAll(selector)[0] || null; }
  }

  const doc = {
    documentElement: new FakeElement('html'),
    body: new FakeElement('body'),
    activeElement: null,
    createElement: (tag) => new FakeElement(tag),
    getElementById: (id) => byId.get(id) || null,
    addEventListener: (type, fn) => addL(docListeners, type, fn),
    removeEventListener: (type, fn) => remL(docListeners, type, fn),
    querySelector: (s) => doc.body.querySelector(s),
    querySelectorAll: (s) => doc.body.querySelectorAll(s),
  };
  doc.documentElement.append(doc.body);

  for (const [id, tag] of rootIds) {
    const el = new FakeElement(tag);
    el.id = id;
    doc.body.append(el);
  }

  const timers = new Map();
  let nextTimer = 0;
  let selectionText = '';

  const env = {
    doc, byId, timers, tauriListeners, docListeners, winListeners,
    setSelection(text) { selectionText = text; },
    flushTimers() {
      const pending = [...timers.values()];
      timers.clear();
      for (const fn of pending) fn();
    },
    emitTauri(name, payload) {
      for (const fn of [...(tauriListeners.get(name) || [])]) fn({ payload });
    },
    fireDocKey(key, opts = {}) {
      const ev = {
        key, target: opts.target || doc.activeElement || doc.body,
        ctrlKey: false, metaKey: false, altKey: false, shiftKey: false, isComposing: false,
        defaultPrevented: false,
        preventDefault() { this.defaultPrevented = true; },
        stopPropagation() {},
        ...opts,
      };
      for (const fn of [...(docListeners.get('keydown') || [])]) fn(ev);
      return ev;
    },
    fireWin(type, ev = {}) {
      for (const fn of [...(winListeners.get(type) || [])]) fn(ev);
    },
  };

  function boot(view, invokeImpl) {
    const win = {
      innerWidth,
      innerHeight,
      devicePixelRatio: 1,
      addEventListener: (type, fn) => addL(winListeners, type, fn),
      removeEventListener: (type, fn) => remL(winListeners, type, fn),
      dispatchEvent: (ev) => env.fireWin(ev.type, ev),
      getSelection: () => ({ toString: () => selectionText }),
      __TAURI__: {
        core: {
          invoke: invokeImpl,
          convertFileSrc: (p) => `asset://${p}`,
        },
        path: { homeDir: async () => '/home/user' },
        event: {
          listen: (name, fn) => { addL(tauriListeners, name, fn); return Promise.resolve(() => remL(tauriListeners, name, fn)); },
        },
      },
    };
    const context = vm.createContext({
      window: win,
      document: doc,
      navigator: { platform, clipboard: { writeText: async () => {} } },
      location: { search },
      innerWidth,
      innerHeight,
      URLSearchParams,
      CustomEvent: function CustomEvent(type) { this.type = type; },
      IntersectionObserver: class { observe() {} unobserve() {} disconnect() {} },
      getComputedStyle: () => ({ gridTemplateColumns: '180px 180px 180px' }),
      Audio: class {
        constructor(src) { this.src = src; this.paused = true; this.currentTime = 0; }
        play() { this.paused = false; this.onplay?.(); return Promise.resolve(); }
        pause() { this.paused = true; this.onpause?.(); }
        removeAttribute() { this.src = ''; }
        load() {}
      },
      setTimeout: (fn) => { const id = ++nextTimer; timers.set(id, fn); return id; },
      clearTimeout: (id) => timers.delete(id),
      console,
    });
    vm.runInContext(readFileSync(join(__dirname, '../ui/results.js'), 'utf8'), context);
    vm.runInContext(readFileSync(join(__dirname, `../ui/${view}.js`), 'utf8'), context);
    context.$state = vm.runInContext('state', context);
    context.$bigEl = vm.runInContext('$big', context);
    return context;
  }

  return { ...env, boot };
}

const plain = (value) => JSON.parse(JSON.stringify(value));
const settle = async () => { for (let i = 0; i < 8; i++) await Promise.resolve(); };

// MARK: Panel tests

test('panel P0 #1: clicking a row updates selection in-place so double-click reliably opens the file', async () => {
  const invokes = [];
  const dom = makeDOM([
    ['panel', 'main'], ['query', 'input'], ['body', 'section'], ['list', 'div'],
    ['preview', 'div'], ['footer', 'footer'], ['summary', 'span'], ['keys', 'span'], ['activity', 'span'],
  ]);
  const ctx = dom.boot('panel', async (cmd, args) => {
    invokes.push({ cmd, args });
    if (cmd === 'debug_query') return null;
    if (cmd === 'ask' && args.request.op === 'search') {
      return {
        meaning: true,
        strong: 2,
        hits: [
          { path: '/home/user/a.pdf', kind: 'pdf', segment: 'page', loc: 1, modified: 1760000000 },
          { path: '/home/user/b.pdf', kind: 'pdf', segment: 'page', loc: 2, modified: 1760000000 },
        ],
      };
    }
    if (cmd === 'ask' && args.request.op === 'render') return { image: '/tmp/page.jpg' };
    return {};
  });

  const $query = dom.byId.get('query');
  const $list = dom.byId.get('list');
  $query.value = 'invoice';
  $query.dispatch('input');
  dom.flushTimers();
  await settle();

  const rowsBefore = $list.querySelectorAll('.row');
  assert.equal(rowsBefore.length, 2);
  const secondRow = rowsBefore[1];
  assert.equal(secondRow.getAttribute('aria-selected'), 'false');

  // Click #1 selects row 2 IN PLACE without detaching or recreating DOM node.
  secondRow.dispatch('click');
  const rowsAfter = $list.querySelectorAll('.row');
  assert.strictEqual(rowsAfter[1], secondRow, 'row DOM node must not be replaced on single click');
  assert.equal(secondRow.isConnected, true);
  assert.equal(secondRow.classList.contains('selected'), true);
  assert.equal(secondRow.getAttribute('aria-selected'), 'true');
  assert.equal($query.getAttribute('aria-activedescendant'), secondRow.id);

  // Click #2 fires ondblclick on the exact same node and opens /home/user/b.pdf at page 2.
  secondRow.dispatch('dblclick');
  await settle();
  const opened = invokes.find((c) => c.cmd === 'open_path');
  assert.deepEqual(plain(opened), { cmd: 'open_path', args: { path: '/home/user/b.pdf', page: 2 } });
  assert.equal(ctx.$state.selection, '/home/user/b.pdf');
});

test('panel P1 #4 & #7: navigated resets on panel-shown / ArrowUp@0 / Ctrl+A, and buttons/video are not hijacked', async () => {
  const invokes = [];
  const dom = makeDOM([
    ['panel', 'main'], ['query', 'input'], ['body', 'section'], ['list', 'div'],
    ['preview', 'div'], ['footer', 'footer'], ['summary', 'span'], ['keys', 'span'], ['activity', 'span'],
  ]);
  const ctx = dom.boot('panel', async (cmd, args) => {
    invokes.push({ cmd, args });
    if (cmd === 'debug_query') return null;
    if (cmd === 'ask' && args.request.op === 'search') {
      return {
        meaning: true,
        strong: 2,
        hits: [
          { path: '/home/user/a.txt', kind: 'doc', segment: 'chunk', segment_id: 1, excerpt: 'alpha' },
          { path: '/home/user/b.txt', kind: 'doc', segment: 'chunk', segment_id: 2, excerpt: 'beta' },
        ],
      };
    }
    return {};
  });

  const $query = dom.byId.get('query');
  $query.focus();
  $query.value = 'alpha';
  $query.dispatch('input');
  dom.flushTimers();
  await settle();

  // ArrowUp at index 0 does NOT trap state.navigated.
  dom.fireDocKey('ArrowUp', { target: $query });
  assert.equal(ctx.$state.navigated, false);

  // ArrowDown enters navigation; panel-shown resets navigated and selects query.
  dom.fireDocKey('ArrowDown', { target: $query });
  assert.equal(ctx.$state.navigated, true);
  dom.emitTauri('panel-shown');
  assert.equal(ctx.$state.navigated, false);

  // Ctrl+C right after panel-shown copies the selected query text (does NOT call copy_file).
  const copyEv = dom.fireDocKey('c', { target: $query, ctrlKey: true });
  assert.equal(copyEv.defaultPrevented, false);
  assert.equal(invokes.some((c) => c.cmd === 'copy_file'), false);

  // ArrowDown then Ctrl+A in $query resets navigated.
  dom.fireDocKey('ArrowDown', { target: $query });
  assert.equal(ctx.$state.navigated, true);
  $query.dispatch('keydown', { key: 'a', ctrlKey: true });
  assert.equal(ctx.$state.navigated, false);

  // Focused <button> is NOT hijacked by Enter; focused <video> is NOT hijacked by Space.
  const btn = dom.doc.createElement('button');
  dom.doc.body.append(btn);
  const enterOnBtn = dom.fireDocKey('Enter', { target: btn });
  assert.equal(enterOnBtn.defaultPrevented, false);
  assert.equal(invokes.some((c) => c.cmd === 'open_path'), false);

  ctx.$state.navigated = true;
  const video = dom.doc.createElement('video');
  dom.doc.body.append(video);
  const spaceOnVideo = dom.fireDocKey(' ', { target: video });
  assert.equal(spaceOnVideo.defaultPrevented, false);
  assert.equal(ctx.$bigEl.hidden, true);
});

test('panel P1 #5 & #12: search failure from empty expands panel with Retry, and Wayland clamps height', async () => {
  let failSearch = true;
  const areaCalls = [];
  const dom = makeDOM(
    [
      ['panel', 'main'], ['query', 'input'], ['body', 'section'], ['list', 'div'],
      ['preview', 'div'], ['footer', 'footer'], ['summary', 'span'], ['keys', 'span'], ['activity', 'span'],
    ],
    { search: '?fills=1', innerWidth: 1280, innerHeight: 680 },
  );
  const ctx = dom.boot('panel', async (cmd, args) => {
    if (cmd === 'debug_query') return null;
    if (cmd === 'panel_area') { areaCalls.push(args); return {}; }
    if (cmd === 'ask' && args.request.op === 'search') {
      if (failSearch) throw new Error('search-service crashed');
      return { meaning: true, strong: 1, hits: [{ path: '/home/user/ok.txt', kind: 'doc' }] };
    }
    return {};
  });

  const $query = dom.byId.get('query');
  $query.value = 'budget';
  $query.dispatch('input');
  dom.flushTimers();
  await settle();

  assert.equal(dom.byId.get('body').hidden, false, 'panel body must expand on error');
  assert.equal(dom.byId.get('footer').hidden, false, 'panel footer must show on error');
  const retryBtn = dom.byId.get('preview').querySelector('button');
  assert.ok(retryBtn, 'inline Retry button must render on search failure');
  assert.match(dom.byId.get('preview').textContent, /search-service crashed/);

  // Clicking Retry recovers cleanly.
  failSearch = false;
  retryBtn.click();
  dom.flushTimers();
  await settle();
  assert.equal(ctx.$state.strong.length, 1);

  // Wayland clamping: opening Big Preview (640px) on a 680px viewport clamps y+height <= 664px.
  ctx.$state.navigated = true;
  ctx.toggleBig();
  const lastArea = areaCalls.at(-1);
  assert.ok(lastArea.y >= 16);
  assert.ok(lastArea.y + lastArea.height <= 680 - 16);
});

test('panel P1 #9 & #12: toggleWeaker sets navigated in-place and search helper ready clears render cache', async () => {
  const dom = makeDOM([
    ['panel', 'main'], ['query', 'input'], ['body', 'section'], ['list', 'div'],
    ['preview', 'div'], ['footer', 'footer'], ['summary', 'span'], ['keys', 'span'], ['activity', 'span'],
  ]);
  const ctx = dom.boot('panel', async (cmd, args) => {
    if (cmd === 'debug_query') return null;
    if (cmd === 'ask' && args.request.op === 'search') {
      return {
        meaning: true,
        strong: 1,
        hits: [
          { path: '/home/user/strong.pdf', kind: 'pdf', segment: 'page', loc: 1, modified: 10 },
          { path: '/home/user/weak.pdf', kind: 'pdf', segment: 'page', loc: 1, modified: 10 },
        ],
      };
    }
    if (cmd === 'ask' && args.request.op === 'render') return { image: '/tmp/page.jpg' };
    return {};
  });

  const $query = dom.byId.get('query');
  $query.value = 'contract';
  $query.dispatch('input');
  dom.flushTimers();
  await settle();

  assert.ok(vm.runInContext('renders.size', ctx) > 0);
  const strongRowBefore = dom.byId.get('list').querySelector('.row');
  const weakerBtn = dom.byId.get('list').querySelector('.weaker');
  weakerBtn.click();
  assert.equal(ctx.$state.navigated, true, 'toggleWeaker must mark navigated=true');
  assert.equal(ctx.$state.showWeaker, true);
  assert.strictEqual(dom.byId.get('list').querySelector('.row'), strongRowBefore, 'strong row must not be rebuilt when toggling weaker');

  // Helper restart event must clear stale preview cache.
  dom.emitTauri('helper', { from: 'search', event: { event: 'ready' } });
  assert.equal(vm.runInContext('renders.size', ctx), 0);
});

// MARK: Window tests

test('window P0 #2: transitions out of Choose folders immediately when folders are added without polling window_info per indexed file', async () => {
  let folders = [];
  let windowInfoCalls = 0;
  const dom = makeDOM([
    ['query', 'input'], ['clear', 'button'], ['glass', 'span'], ['kinds', 'nav'],
    ['content', 'main'], ['side', 'aside'], ['menu', 'div'], ['more', 'button'],
    ['toggle-preview', 'button'], ['settings', 'button'], ['status-line', 'button'],
    ['ring', 'span'], ['count', 'span'], ['update', 'button'],
  ]);
  const ctx = dom.boot('window', async (cmd, args) => {
    if (cmd === 'window_info') {
      windowInfoCalls += 1;
      return {
        folders,
        hotkey: 'Ctrl+Space',
        copilotKey: false,
        hasCode: false,
        state: { line: folders.length ? 'Checking folders…' : 'No folders chosen yet', activity: folders.length ? 'syncing' : 'idle', files: 0, searchable: 0 },
      };
    }
    if (cmd === 'ask' && args.request.op === 'summaries') return { roots: [] };
    return {};
  });
  await settle();

  assert.match(dom.byId.get('content').textContent, /Choose folders to search/);

  // Simulate user adding a folder in Setup/Settings -> backend emits state update.
  folders = ['/home/user/Documents'];
  dom.emitTauri('state', { line: 'Checking folders…', activity: 'syncing', files: 100, searchable: 0, pending: 100, busy: true });
  await settle();

  assert.deepEqual(plain(ctx.$state.info.folders), ['/home/user/Documents']);
  assert.match(dom.byId.get('content').textContent, /Describe it\. Dig it up\./);

  // Per-file searchable increments during indexing must NOT call synchronous window_info IPC.
  const beforeIndexing = windowInfoCalls;
  dom.emitTauri('state', { line: 'Indexing 1% · 1 of 100', activity: 'indexing', files: 100, searchable: 1, pending: 99, busy: true });
  dom.emitTauri('state', { line: 'Indexing 2% · 2 of 100', activity: 'indexing', files: 100, searchable: 2, pending: 98, busy: true });
  await settle();
  assert.equal(windowInfoCalls, beforeIndexing, 'per-file searchable increments must not call window_info');
});

test('window P1 #5, #6, #10: error clears spinner with Retry, filter/code chips & parallel RPCs, no U+200E, single video playback', async () => {
  let failSearch = true;
  const searchRequests = [];
  const dom = makeDOM(
    [
      ['query', 'input'], ['clear', 'button'], ['glass', 'span'], ['kinds', 'nav'],
      ['content', 'main'], ['side', 'aside'], ['menu', 'div'], ['more', 'button'],
      ['toggle-preview', 'button'], ['settings', 'button'], ['status-line', 'button'],
      ['ring', 'span'], ['count', 'span'], ['update', 'button'],
    ],
    { platform: 'Win32' },
  );
  const ctx = dom.boot('window', async (cmd, args) => {
    if (cmd === 'window_info') {
      return {
        folders: ['C:\\Users\\Al\\Documents'],
        hotkey: 'Ctrl+Space',
        copilotKey: false,
        hasCode: true,
        state: { line: '10 files indexed', activity: 'idle', files: 10, searchable: 10 },
      };
    }
    if (cmd === 'ask' && args.request.op === 'search') {
      searchRequests.push(args.request);
      if (failSearch) throw new Error('helper unreachable');
      if (args.request.kinds && args.request.kinds[0] === 'app') {
        const apps = Array.from({ length: 12 }, (_, i) => ({
          path: `C:\\Apps\\App${i}.lnk`, kind: 'app', title: `App ${i}`,
        }));
        return { meaning: true, strong: 12, hits: apps };
      }
      return {
        meaning: true,
        strong: 2,
        hits: [
          { path: 'C:\\Users\\Al\\Documents\\demo.mp4', kind: 'video', segment: 'frame', loc: 5, info: { duration: 30 } },
          { path: 'C:\\Apps\\App0.lnk', kind: 'app', title: 'App 0' },
        ],
      };
    }
    if (cmd === 'ask' && args.request.op === 'render') return { image: 'C:\\tmp\\thumb.jpg' };
    return {};
  });
  await settle();

  // P1 #5: Initial search failure replaces spinner with Retry state.
  const $query = dom.byId.get('query');
  $query.value = 'demo';
  $query.dispatch('input');
  dom.flushTimers();
  await settle();
  assert.equal(dom.byId.get('content').querySelector('.spinner'), null, 'spinner must be cleared on search error');
  const retry = dom.byId.get('content').querySelector('button.primary');
  assert.ok(retry, 'Retry button must render on search failure');

  // Recover via Retry -> no U+200E in titles, video plays in side, opening Big Preview pauses side video!
  failSearch = false;
  retry.click();
  await settle();
  assert.equal(dom.byId.get('content').textContent.includes('\u200e'), false, 'must not contain U+200E in grid');
  assert.equal(dom.byId.get('side').textContent.includes('\u200e'), false, 'must not contain U+200E in side facts');

  const playBtn = dom.byId.get('side').querySelector('button.play');
  assert.ok(playBtn);
  playBtn.click();
  const sideVideo = dom.byId.get('side').querySelector('video');
  assert.ok(sideVideo);
  assert.equal(sideVideo.paused, false);
  ctx.$state.navigated = true;
  ctx.toggleBig();
  assert.equal(sideVideo.paused, true, 'opening Big Preview must pause inline side video');
  ctx.closeBig();

  // P1 #6 & #10: Switching filter chip on same query runs immediately with only 1 filtered search RPC (reusing all).
  const beforeSwitch = searchRequests.length;
  ctx.setFilter('apps');
  await settle();
  assert.equal(searchRequests.length - beforeSwitch, 1, 'filter switch on same query should issue only 1 filtered search RPC');
  assert.equal(ctx.$state.counts.apps, 12, 'filtered Apps chip count must reflect shown.strong (12), not unfiltered cap');

  // P1 #6: Typing "code: retry" then clicking "All" (or "Code") exits code mode in ONE click and syncs clear button.
  ctx.setFilter(null);
  await settle();
  ctx.setQuery('code: retry');
  dom.flushTimers();
  await settle();
  assert.equal(ctx.isCode(), true);
  assert.equal(ctx.$state.filter, null);
  // Clicking "All" (setFilter(null)) previously returned early because null === state.filter!
  ctx.setFilter(null);
  await settle();
  assert.equal(ctx.isCode(), false);
  assert.equal($query.value, 'retry');

  // Stripping "code:" alone hides #clear button.
  ctx.setQuery('code:');
  dom.flushTimers();
  await settle();
  assert.equal(dom.byId.get('clear').hidden, false);
  ctx.setFilter(null);
  await settle();
  assert.equal($query.value, '');
  assert.equal(dom.byId.get('clear').hidden, true);

  // Turning hasCode off clears stuck state.filter = "code".
  ctx.setFilter('code');
  assert.equal(ctx.$state.filter, 'code');
  dom.emitTauri('state', { hasCode: false, line: '10 files indexed', activity: 'idle', files: 10, searchable: 10 });
  assert.equal(ctx.$state.filter, null);
});

test('window P1 #7 & #10: open menu captures arrows/Enter/Escape and fresh filtered search issues parallel RPCs', async () => {
  const pending = [];
  let menuActionFired = 0;
  const dom = makeDOM([
    ['query', 'input'], ['clear', 'button'], ['glass', 'span'], ['kinds', 'nav'],
    ['content', 'main'], ['side', 'aside'], ['menu', 'div'], ['more', 'button'],
    ['toggle-preview', 'button'], ['settings', 'button'], ['status-line', 'button'],
    ['ring', 'span'], ['count', 'span'], ['update', 'button'],
  ]);
  const ctx = dom.boot('window', async (cmd, args) => {
    if (cmd === 'window_info') {
      return {
        folders: ['/home/user/Docs'], hotkey: null, copilotKey: false, hasCode: false,
        state: { line: '2 files indexed', activity: 'idle', files: 2, searchable: 2 },
      };
    }
    if (cmd === 'ask' && args.request.op === 'search') {
      return new Promise((resolve) => pending.push({ req: args.request, resolve }));
    }
    return {};
  });
  await settle();

  // Pre-select Documents filter, then type a new query -> both all and filtered RPCs launch in parallel!
  ctx.setFilter('documents');
  const $query = dom.byId.get('query');
  $query.value = 'receipt';
  $query.dispatch('input');
  dom.flushTimers();
  assert.equal(pending.length, 2, 'all and filtered search RPCs must launch in parallel via Promise.all');
  for (const p of pending) {
    p.resolve({
      meaning: true,
      strong: 2,
      hits: [
        { path: '/home/user/Docs/1.pdf', kind: 'pdf' },
        { path: '/home/user/Docs/2.pdf', kind: 'pdf' },
      ],
    });
  }
  await settle();
  assert.equal(ctx.$state.selection, '/home/user/Docs/1.pdf');

  // Open menu: ArrowDown + Enter must operate inside menu, NOT move selection in grid behind it!
  ctx.showMenu(10, 10, [
    ['First', () => { menuActionFired += 1; }],
    ['Second', () => { menuActionFired += 10; }],
  ]);
  const menuButtons = dom.byId.get('menu').querySelectorAll('button');
  assert.equal(dom.doc.activeElement, menuButtons[0]);
  dom.fireDocKey('ArrowDown', { target: menuButtons[0] });
  assert.equal(dom.doc.activeElement, menuButtons[1]);
  assert.equal(ctx.$state.selection, '/home/user/Docs/1.pdf', 'grid selection must not change while menu is open');
  dom.fireDocKey('Enter', { target: menuButtons[1] });
  assert.equal(menuActionFired, 10);
  assert.equal(dom.byId.get('menu').hidden, true);
});

test('window P1 #11: drag-out cleans up window listeners on blur or released button', async () => {
  const drags = [];
  const dom = makeDOM(
    [
      ['query', 'input'], ['clear', 'button'], ['glass', 'span'], ['kinds', 'nav'],
      ['content', 'main'], ['side', 'aside'], ['menu', 'div'], ['more', 'button'],
      ['toggle-preview', 'button'], ['settings', 'button'], ['status-line', 'button'],
      ['ring', 'span'], ['count', 'span'], ['update', 'button'],
    ],
    { platform: 'Win32' },
  );
  dom.boot('window', async (cmd, args) => {
    if (cmd === 'drag_out') { drags.push(args); return {}; }
    if (cmd === 'window_info') {
      return {
        folders: ['C:\\Docs'], hotkey: null, copilotKey: false, hasCode: false,
        state: { line: '1 file indexed', activity: 'idle', files: 1, searchable: 1 },
      };
    }
    if (cmd === 'ask' && args.request.op === 'search') {
      return { meaning: true, strong: 1, hits: [{ path: 'C:\\Docs\\a.pdf', kind: 'pdf' }] };
    }
    return {};
  });
  await settle();

  const $query = dom.byId.get('query');
  $query.value = 'a';
  $query.dispatch('input');
  dom.flushTimers();
  await settle();

  const cell = dom.byId.get('content').querySelector('.cell');
  cell.dispatch('mousedown', { button: 0, clientX: 10, clientY: 10 });
  // Release outside window (buttons === 0 on next mousemove) -> must clean up without invoking drag_out!
  dom.fireWin('mousemove', { buttons: 0, clientX: 40, clientY: 40 });
  assert.equal(drags.length, 0);
  assert.equal(dom.winListeners.get('mousemove')?.size || 0, 0);

  // Blur during mousedown also cleans up listeners.
  cell.dispatch('mousedown', { button: 0, clientX: 10, clientY: 10 });
  dom.fireWin('blur');
  dom.fireWin('mousemove', { buttons: 1, clientX: 40, clientY: 40 });
  assert.equal(drags.length, 0);
});
