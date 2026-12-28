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
      this.style = { setProperty(k, v) { this[k] = v; } };
      this.children = [];
      this.parentNode = null;
      this._text = '';
      this._html = '';
      this.hidden = false;
      this.disabled = false;
      this.open = false;
      this.tabIndex = -1;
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
      if (name === 'tabindex') this.tabIndex = Number(value);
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
    insertBefore(node, ref) {
      if (node.parentNode) node.remove();
      node.parentNode = this;
      const idx = ref ? this.children.indexOf(ref) : -1;
      if (idx >= 0) this.children.splice(idx, 0, node);
      else this.children.push(node);
      return node;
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
    setSelectionRange(start, end) { this.selectionStart = start; this.selectionEnd = end; }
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
            : k === 'tabindex' ? (this.getAttribute('tabindex') ?? (this.tabIndex >= 0 ? String(this.tabIndex) : null))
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
    hidden: false,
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
  const intervals = new Map();
  let nextTimer = 0;
  let selectionText = '';

  const env = {
    doc, byId, timers, intervals, tauriListeners, docListeners, winListeners,
    setSelection(text) { selectionText = text; },
    flushTimers() {
      const pending = [...timers.values()];
      timers.clear();
      for (const fn of pending) fn();
    },
    emitTauri(name, payload) {
      for (const fn of [...(tauriListeners.get(name) || [])]) fn({ payload });
    },
    fireDoc(type, ev = {}) {
      for (const fn of [...(docListeners.get(type) || [])]) fn(ev);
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

  function boot(view, invokeImpl, { availHeight = 768, AudioClass } = {}) {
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
    const DefaultAudio = class {
      constructor(src) { this.src = src; this.paused = true; this.currentTime = 0; }
      play() { this.paused = false; this.onplay?.(); return Promise.resolve(); }
      pause() { this.paused = true; this.onpause?.(); }
      removeAttribute() { this.src = ''; }
      load() {}
    };
    const context = vm.createContext({
      window: win,
      document: doc,
      screen: { availHeight },
      navigator: { platform, clipboard: { writeText: async () => {} } },
      location: { search },
      innerWidth,
      innerHeight,
      URLSearchParams,
      CustomEvent: function CustomEvent(type) { this.type = type; },
      IntersectionObserver: class { observe() {} unobserve() {} disconnect() {} },
      getComputedStyle: () => ({ gridTemplateColumns: '180px 180px 180px' }),
      Audio: AudioClass || DefaultAudio,
      setTimeout: (fn) => { const id = ++nextTimer; timers.set(id, fn); return id; },
      clearTimeout: (id) => timers.delete(id),
      setInterval: (fn) => { const id = ++nextTimer; intervals.set(id, fn); return id; },
      clearInterval: (id) => intervals.delete(id),
      console,
    });
    vm.runInContext(readFileSync(join(__dirname, '../ui/format.js'), 'utf8'), context);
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
  assert.match(dom.byId.get('preview').textContent, /Search stopped unexpectedly/);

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
  assert.match(dom.byId.get('content').textContent, /Search files/);

  // Per-file searchable increments during indexing must NOT call synchronous window_info IPC.
  const beforeIndexing = windowInfoCalls;
  dom.emitTauri('state', { line: 'Indexing 1% · 1 of 100', activity: 'indexing', files: 100, searchable: 1, pending: 99, busy: true });
  dom.emitTauri('state', { line: 'Indexing 2% · 2 of 100', activity: 'indexing', files: 100, searchable: 2, pending: 98, busy: true });
  await settle();
  assert.equal(windowInfoCalls, beforeIndexing, 'per-file searchable increments must not call window_info');
});

test('window P1 #5, #6, #10: error clears skeleton with Retry, filter/code chips & parallel RPCs, no U+200E, single video playback', async () => {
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

  // P1 #5: Initial search renders skeleton grid while pending, and failure clears skeleton with Retry search CTA.
  const $query = dom.byId.get('query');
  $query.value = 'demo';
  $query.dispatch('input');
  assert.ok(dom.byId.get('content').querySelector('.skeleton-grid'), 'grid skeleton must render while searching');
  assert.equal(dom.byId.get('content').querySelector('.spinner'), null, 'no legacy spinner');
  dom.flushTimers();
  await settle();
  assert.equal(dom.byId.get('content').querySelector('.skeleton-grid'), null, 'skeleton must be cleared on search error');
  const retry = dom.byId.get('content').querySelector('button.primary');
  assert.ok(retry, 'Retry search button must render on search failure');
  assert.equal(retry.textContent, 'Retry search');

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

test('window P1 #7 & F1: open menu captures arrows/Enter/Escape, single-RPC counts_by_kind avoids redundant all RPC, and legacy backend falls back', async () => {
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

  // Pre-select Documents filter, then type a new query -> single filtered RPC runs first!
  ctx.setFilter('documents');
  const $query = dom.byId.get('query');
  $query.value = 'receipt';
  $query.dispatch('input');
  dom.flushTimers();
  assert.equal(pending.length, 1, 'filtered search issues single RPC first when counts_by_kind is supported');
  pending[0].resolve({
    meaning: true,
    strong: 2,
    counts_by_kind: { pdf: 2, screenshot: 5, image: 3 },
    ms: { embed: 8, search: 4 },
    hits: [
      { path: '/home/user/Docs/1.pdf', kind: 'pdf' },
      { path: '/home/user/Docs/2.pdf', kind: 'pdf' },
    ],
  });
  await settle();
  assert.equal(pending.length, 1, 'no redundant all RPC when counts_by_kind is present');
  assert.equal(ctx.$state.counts.documents, 2);
  assert.equal(ctx.$state.counts.screenshots, 5);
  assert.equal(ctx.$state.counts.images, 3);
  assert.equal(ctx.$state.selection, '/home/user/Docs/1.pdf');

  // Legacy backend without counts_by_kind falls back to fetching all for chip counts.
  $query.value = 'legacy';
  $query.dispatch('input');
  dom.flushTimers();
  assert.equal(pending.length, 2);
  pending[1].resolve({
    meaning: true,
    strong: 1,
    hits: [{ path: '/home/user/Docs/1.pdf', kind: 'pdf' }],
  });
  await settle();
  assert.equal(pending.length, 3, 'legacy fallback issues unfiltered search when counts_by_kind is missing');
  pending[2].resolve({
    meaning: true,
    strong: 2,
    hits: [
      { path: '/home/user/Docs/1.pdf', kind: 'pdf' },
      { path: '/home/user/Docs/shot.png', kind: 'screenshot' },
    ],
  });
  await settle();
  assert.equal(ctx.$state.counts.screenshots, 1);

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

// MARK: Wave 2 Regression & Feature Tests (Panel)

test('panel P0 #1/#3/#4/#5 & P1 #6/#14: media stop on hide/blur/open, big focus trap, stale error clear, non-Wayland height clamp, FILTER_OF.Code', async () => {
  const invokes = [];
  let failQuery = false;
  const dom = makeDOM([
    ['panel', 'main'], ['query', 'input'], ['loading-bar', 'div'], ['body', 'section'], ['list', 'div'],
    ['preview', 'div'], ['footer', 'footer'], ['summary', 'span'], ['keys', 'span'], ['activity', 'span'],
  ]);
  const ctx = dom.boot('panel', async (cmd, args) => {
    invokes.push({ cmd, args });
    if (cmd === 'debug_query') return null;
    if (cmd === 'get_history') return { recent: [], pinned: [] };
    if (cmd === 'ask' && args.request.op === 'search') {
      if (failQuery) throw new Error('second query failed');
      if (args.request.code) {
        return {
          meaning: true,
          strong: 20,
          hits: Array.from({ length: 20 }, (_, i) => ({ path: `/repo/f${i}.rs`, kind: 'code', segment: 'lines', loc: 1 })),
        };
      }
      return {
        meaning: true,
        strong: 2,
        ms: { embed: 10, search: 5 },
        hits: [
          { path: '/home/user/clip.mp4', kind: 'video', segment: 'frame', loc: 4, info: { duration: 20 } },
          { path: '/home/user/clip2.mp4', kind: 'video', segment: 'frame', loc: 2, info: { duration: 15 } },
        ],
      };
    }
    if (cmd === 'ask' && args.request.op === 'render') return { image: '/tmp/frame.jpg' };
    return {};
  }, { availHeight: 720 });

  const $query = dom.byId.get('query');
  $query.focus();
  $query.value = 'video';
  $query.dispatch('input');
  dom.flushTimers();
  await settle();

  // Start playing preview video -> panel-hidden, blur, visibilitychange must pause and clear src!
  const moment = dom.byId.get('preview').querySelector('.moment');
  assert.ok(moment);
  moment.click();
  const vid1 = dom.byId.get('preview').querySelector('video');
  assert.ok(vid1);
  dom.emitTauri('panel-hidden');
  assert.ok(vid1.pauseCalls >= 1, 'panel-hidden must stop playing preview media');
  assert.equal(vid1.src, '');

  // Open Big Preview -> non-Wayland height clamps to availHeight - 180 = 540 (not 640!)
  ctx.$state.navigated = true;
  ctx.toggleBig();
  const heightCalls = invokes.filter((c) => c.cmd === 'panel_height');
  assert.equal(heightCalls.at(-1).args.height, 540, 'non-Wayland Big Preview height must clamp against availHeight');

  // Focus moves into $big; Tab cycles strictly inside $big (Open -> Close -> video -> Open); typing-redirect is blocked
  assert.equal(dom.doc.activeElement, ctx.$bigEl);
  const bigButtons = ctx.$bigEl.querySelectorAll('button');
  const bigVid1 = ctx.$bigEl.querySelector('video');
  assert.ok(bigButtons.length >= 2 && bigVid1);
  dom.fireDocKey('Tab', { target: ctx.$bigEl });
  assert.equal(dom.doc.activeElement, bigButtons[0]);
  dom.fireDocKey('Tab', { target: bigButtons[0] });
  assert.equal(dom.doc.activeElement, bigButtons[1]);
  dom.fireDocKey('Tab', { target: bigButtons[1] });
  assert.equal(dom.doc.activeElement, bigVid1, 'Tab reaches video controls inside $big');
  dom.fireDocKey('Tab', { target: bigVid1 });
  assert.equal(dom.doc.activeElement, bigButtons[0], 'Tab wraps back to first button inside $big dialog');
  dom.fireDocKey('a', { target: bigButtons[0] });
  assert.notEqual(dom.doc.activeElement, $query, 'typing-redirect must NOT move focus to $query behind Big Preview');

  // Navigating to next video while $big is open stops previous big video without rebuilding hidden #preview
  dom.byId.get('preview').replaceChildren(); // sentinel: should stay empty while $big covers it
  dom.fireDocKey('ArrowDown', { target: ctx.$bigEl });
  assert.ok(bigVid1.pauseCalls >= 1, 'renderBig must stop previous big media before replacing DOM');
  assert.equal(dom.byId.get('preview').childElementCount, 0, 'hidden preview must not rebuild while Big Preview is open');

  // Closing Big Preview restores focus to $query and re-syncs #preview
  ctx.closeBig();
  assert.equal(dom.doc.activeElement, $query, 'closeBig must restore focus to $query');
  assert.ok(dom.byId.get('preview').childElementCount > 0);

  // Typing-redirect works in panel when $big is hidden
  dom.doc.activeElement = dom.doc.body;
  dom.fireDocKey('z', { target: dom.doc.body });
  assert.equal(dom.doc.activeElement, $query);

  // Subsequent search error clears stale results and shows inline Retry CTA
  failQuery = true;
  $query.value = 'broken';
  $query.dispatch('input');
  dom.flushTimers();
  await settle();
  assert.equal(ctx.$state.strong.length, 0, 'stale results from previous query must be cleared on error');
  assert.equal(ctx.$state.phase, 'error');
  assert.ok(dom.byId.get('preview').querySelector('button.primary'), 'Retry button must render on subsequent query failure');

  // FILTER_OF.Code: >18 code hits renders "Show all 20 code…" link
  failQuery = false;
  $query.value = 'code: retry';
  $query.dispatch('input');
  dom.flushTimers();
  await settle();
  const moreBtn = dom.byId.get('list').querySelector('button.more');
  assert.ok(moreBtn, 'FILTER_OF.Code must render Show all N code… button');
  assert.match(moreBtn.textContent, /Show all 20 code/);
});

test('panel F2 & F4: Find Similar handoff via open_window, Pin shortcut, and ArrowDown Launchpad on empty query', async () => {
  const invokes = [];
  const dom = makeDOM([
    ['panel', 'main'], ['query', 'input'], ['loading-bar', 'div'], ['body', 'section'], ['list', 'div'],
    ['preview', 'div'], ['footer', 'footer'], ['summary', 'span'], ['keys', 'span'], ['activity', 'span'],
  ]);
  const ctx = dom.boot('panel', async (cmd, args) => {
    invokes.push({ cmd, args });
    if (cmd === 'debug_query') return null;
    if (cmd === 'get_history') {
      return {
        pinned: [{ path: '/home/user/pin.pdf', kind: 'pdf', title: 'Pinned Spec', exists: true }],
        recent: [{ query: 'tax receipt', filter: null, code: false, timestamp: 1760000000 }],
      };
    }
    if (cmd === 'toggle_pin_file') {
      return { pinned: true, history: { pinned: [{ path: args.path, kind: args.kind, title: args.title, exists: true }], recent: [] } };
    }
    if (cmd === 'ask' && args.request.op === 'search') {
      return {
        meaning: true,
        strong: 1,
        ms: { embed: 6, search: 4 },
        hits: [{ path: '/home/user/tax.pdf', kind: 'pdf', segment: 'page', segment_id: 99, loc: 3, info: { pages: 12 } }],
      };
    }
    if (cmd === 'ask' && args.request.op === 'render') return { image: '/tmp/p.jpg' };
    return {};
  });
  await settle();

  // ArrowDown on empty query opens Launchpad with Pinned Files & Recent Searches!
  const $query = dom.byId.get('query');
  dom.fireDocKey('ArrowDown', { target: $query });
  assert.equal(ctx.$state.launchpad, true);
  assert.equal(dom.byId.get('body').hidden, false);
  assert.match(dom.byId.get('list').textContent, /Pinned Spec/);
  assert.match(dom.byId.get('list').textContent, /tax receipt/);

  // ArrowDown to recent search + Enter runs it!
  dom.fireDocKey('ArrowDown', { target: $query });
  dom.fireDocKey('Enter', { target: $query });
  dom.flushTimers();
  await settle();
  assert.equal(ctx.$state.launchpad, false);
  assert.equal($query.value, 'tax receipt');

  // Ctrl+D pins the selected hit
  dom.fireDocKey('d', { target: $query, ctrlKey: true });
  await settle();
  assert.ok(invokes.some((c) => c.cmd === 'toggle_pin_file' && c.args.path === '/home/user/tax.pdf'));

  // Ctrl+Shift+S hands off Find Similar to Window via open_window
  dom.fireDocKey('S', { target: $query, ctrlKey: true, shiftKey: true });
  await settle();
  const openWin = invokes.find((c) => c.cmd === 'open_window');
  assert.deepEqual(plain(openWin.args), {
    query: '', kind: null, similarPath: '/home/user/tax.pdf', similarSegmentId: 99, similarCode: false,
  });
});

// MARK: Wave 2 Regression & Feature Tests (Window)

const FULL_WINDOW_IDS = [
  ['field', 'div'], ['query', 'input'], ['clear', 'button'], ['syntax-help', 'button'], ['glass', 'span'],
  ['kinds', 'nav'], ['filters-bar', 'div'], ['filter-date', 'select'], ['filter-folder', 'select'],
  ['filter-sort', 'select'], ['clear-filters', 'button'], ['similar-banner', 'div'], ['loading-bar', 'div'],
  ['content', 'main'], ['splitter', 'div'], ['side', 'aside'], ['menu', 'div'], ['more', 'button'],
  ['toggle-preview', 'button'], ['settings', 'button'], ['status-line', 'button'],
  ['ring', 'span'], ['caveat', 'span'], ['count', 'span'], ['update', 'button'],
];

test('window P0 #1 & P1 #6/#7/#8/#9/#10: start vs focus race, small-render onerror, audio play reject race, All cache reuse, open stops video, subsequent error clears stale hits', async () => {
  let resolveInfo;
  let infoCalls = 0;
  let searchCalls = 0;
  let failSearch = false;
  let rejectAudioPlay = false;
  const searchReqs = [];
  const audioInstances = [];

  class MockAudio {
    constructor(src) {
      this.src = src;
      this.paused = true;
      this.currentTime = 0;
      this.pauseCalls = 0;
      audioInstances.push(this);
    }
    play() {
      if (rejectAudioPlay) {
        return new Promise((_, reject) => { this._rejectPlay = reject; });
      }
      this.paused = false;
      this.onplay?.();
      return Promise.resolve();
    }
    pause() { this.paused = true; this.pauseCalls += 1; this.onpause?.(); }
    removeAttribute() { this.src = ''; }
    load() {}
  }

  const dom = makeDOM(FULL_WINDOW_IDS);
  const ctx = dom.boot('window', async (cmd, args) => {
    if (cmd === 'window_info') {
      infoCalls += 1;
      if (infoCalls === 1) {
        return new Promise((r) => { resolveInfo = r; });
      }
      return { folders: ['/home/user/Docs'], hotkey: null, copilotKey: false, hasCode: false, state: { line: 'Refreshed' } };
    }
    if (cmd === 'get_history') return { recent: [], pinned: [] };
    if (cmd === 'ask' && args.request.op === 'search') {
      searchCalls += 1;
      searchReqs.push(args.request);
      if (failSearch) throw new Error('helper crashed on query 2');
      return {
        meaning: true,
        strong: 2,
        counts_by_kind: { audio: 2 },
        ms: { embed: 5, search: 7 },
        hits: [
          { path: '/home/user/a.mp3', kind: 'audio', segment: 'audio', loc: 10, info: { duration: 60 } },
          { path: '/home/user/b.mp3', kind: 'audio', segment: 'audio', loc: 20, info: { duration: 60 } },
        ],
      };
    }
    if (cmd === 'ask' && args.request.op === 'render') return { image: '/tmp/big.jpg' };
    return {};
  }, { AudioClass: MockAudio });

  // Focus event arriving BEFORE start() finishes must NOT trigger a competing window_info call.
  dom.fireWin('focus');
  assert.equal(infoCalls, 1, 'focus before start() finishes must not race a second window_info');

  // State event arriving BEFORE window_info resolves must NOT be overwritten by stale info.state.
  dom.emitTauri('state', { line: 'Fresh live state', activity: 'idle', files: 5, searchable: 5 });
  resolveInfo({
    folders: ['/home/user/Docs'], hotkey: null, copilotKey: false, hasCode: false,
    state: { line: 'Stale init state', activity: 'idle', files: 0, searchable: 0 },
  });
  await settle();
  assert.equal(ctx.$state.app.line, 'Fresh live state', 'stale window_info.state must not overwrite newer state event');

  // Audio .play().catch() race: rejecting track 1 after switching to track 2 must NOT kill track 2!
  const $query = dom.byId.get('query');
  $query.value = 'podcast';
  $query.dispatch('input');
  dom.flushTimers();
  await settle();

  rejectAudioPlay = true;
  dom.byId.get('side').querySelector('button.toggle').click();
  const track1 = audioInstances[0];
  assert.ok(track1);

  rejectAudioPlay = false;
  ctx.select('/home/user/b.mp3');
  dom.byId.get('side').querySelector('button.toggle').click();
  const track2 = audioInstances[1];
  assert.ok(track2);
  assert.equal(track2.paused, false);

  // Now reject track 1's old play() promise -> track 2 must stay playing!
  track1._rejectPlay(new Error('aborted'));
  await settle();
  assert.equal(track2.paused, false, 'stale track1 play().catch() must not stop newly selected track2');

  // open(audioHit) must stop inline playing audio!
  ctx.open({ path: '/home/user/b.mp3', kind: 'audio', segment: 'audio', loc: 20 });
  assert.equal(track2.paused, true, 'open(audio) must stop inline playback');

  // Returning from kind chip back to All reuses state.lastAll with 0 extra RPCs!
  const beforeSwitch = searchCalls;
  ctx.setFilter('audio');
  await settle();
  assert.equal(searchCalls, beforeSwitch + 1);
  ctx.setFilter(null);
  await settle();
  assert.equal(searchCalls, beforeSwitch + 1, 'returning to All must reuse cached unfiltered state.lastAll');

  // encoder: "ready" invalidates state.lastAll
  assert.ok(ctx.$state.lastAll);
  dom.emitTauri('helper', { from: 'search', event: { event: 'encoder', state: 'ready' } });
  assert.equal(ctx.$state.lastAll, null);

  // Subsequent search error clears stale results and shows Retry CTA
  failSearch = true;
  $query.value = 'failquery';
  $query.dispatch('input');
  dom.flushTimers();
  await settle();
  assert.equal(ctx.$state.ranked.length, 0);
  assert.equal(ctx.$state.hasResults, false);
  assert.ok(dom.byId.get('content').querySelector('button.primary'));
});

test('window P1 #12/#13/#14: section-aware grid nav across strong/weaker split, ArrowLeft@0, ARIA listbox, doc non-chunk excerpt, immediate codeLines, nothingFound Clear filters', async () => {
  const dom = makeDOM(FULL_WINDOW_IDS);
  const ctx = dom.boot('window', async (cmd, args) => {
    if (cmd === 'window_info') {
      return {
        folders: ['/home/user/Docs'], hotkey: null, copilotKey: false, hasCode: true,
        state: { line: '10 files indexed', activity: 'idle', files: 10, searchable: 10 },
      };
    }
    if (cmd === 'get_history') return { recent: [], pinned: [] };
    if (cmd === 'ask' && args.request.op === 'search') {
      if (args.request.code) {
        return {
          meaning: true,
          strong: 1,
          hits: [{ path: '/repo/main.rs', kind: 'code', segment: 'lines', segment_id: 7, loc: 10, excerpt: 'fn «retry»() {}' }],
        };
      }
      if (args.request.kinds?.[0] === 'video') {
        return { meaning: true, strong: 0, counts_by_kind: { doc: 4 }, hits: [] };
      }
      // 4 strong hits in 3-col grid (row 0: [0,1,2], row 1: [3]) + 2 weaker hits ([w0, w1])
      return {
        meaning: true,
        strong: 4,
        counts_by_kind: { doc: 4 },
        hits: [
          { path: '/home/user/s0.txt', kind: 'doc', segment: 'name', excerpt: 'non-chunk «doc» excerpt' },
          { path: '/home/user/s1.txt', kind: 'doc', segment: 'chunk', excerpt: 'one' },
          { path: '/home/user/s2.txt', kind: 'doc', segment: 'chunk', excerpt: 'two' },
          { path: '/home/user/s3.txt', kind: 'doc', segment: 'chunk', excerpt: 'three' },
          { path: '/home/user/w0.txt', kind: 'doc', segment: 'chunk', excerpt: 'weak zero' },
          { path: '/home/user/w1.txt', kind: 'doc', segment: 'chunk', excerpt: 'weak one' },
        ],
      };
    }
    if (cmd === 'ask' && args.request.op === 'text') {
      return new Promise(() => {}); // never resolves -> tests immediate excerpt rendering!
    }
    return {};
  });
  await settle();

  const $query = dom.byId.get('query');
  $query.value = 'doc';
  $query.dispatch('input');
  dom.flushTimers();
  await settle();

  // ARIA (Bug #7): single #results-list listbox with role="group" children, aria-controls stays "results-list".
  const resultsList = dom.byId.get('results-list');
  assert.ok(resultsList);
  assert.equal(resultsList.getAttribute('role'), 'listbox');
  assert.equal($query.getAttribute('aria-controls'), 'results-list');
  assert.equal(dom.byId.get('content').querySelectorAll('[role="listbox"]').length, 1);
  assert.equal(resultsList.querySelectorAll('[role="group"]').length, 1);
  const toggleBtn = dom.byId.get('content').querySelector('.weaker-toggle');
  assert.ok(toggleBtn);

  // Non-chunk doc with excerpt renders .passage in side preview!
  assert.ok(dom.byId.get('side').querySelector('.passage'), 'doc with non-chunk excerpt must render passage');

  // Unfold weaker matches: still one role="listbox", now with two role="group" sections
  toggleBtn.click();
  assert.equal($query.getAttribute('aria-controls'), 'results-list');
  assert.equal(dom.byId.get('content').querySelectorAll('[role="listbox"]').length, 1);
  assert.equal(dom.byId.get('weaker-list').getAttribute('role'), 'group');
  assert.equal(resultsList.querySelectorAll('[role="group"]').length, 2);

  // ArrowLeft at index 0 does NOT exit navigated mode!
  ctx.select('/home/user/s0.txt');
  assert.equal(ctx.$state.navigated, true);
  dom.fireDocKey('ArrowLeft', { target: $query });
  assert.equal(ctx.$state.navigated, true, 'ArrowLeft at index 0 must keep navigated=true');
  assert.equal(ctx.$state.selection, '/home/user/s0.txt');

  // Section-aware ArrowDown from partial last strong row (s3 at col 0) -> lands on w0 (NOT skipped!)
  ctx.select('/home/user/s3.txt');
  dom.fireDocKey('ArrowDown', { target: $query });
  assert.equal(ctx.$state.selection, '/home/user/w0.txt', 'ArrowDown from partial last strong row must land on weaker[0]');

  // ArrowUp from w0 returns to strong's last row (s3)
  dom.fireDocKey('ArrowUp', { target: $query });
  assert.equal(ctx.$state.selection, '/home/user/s3.txt');

  // Code search renders immediate excerpt in .code-lines BEFORE ask({ op: "text" }) resolves + aria-label on codeRow!
  ctx.setFilter('code');
  await settle();
  const codeRowEl = dom.byId.get('content').querySelector('.row');
  assert.ok(codeRowEl.getAttribute('aria-label')?.includes('main.rs'));
  assert.match(dom.byId.get('side').querySelector('.code-lines').textContent, /fn retry/);

  // Filter hiding matches -> nothingFound() offers "Show all results" button that clears filter!
  ctx.setFilter('video');
  await settle();
  const showAllBtn = dom.byId.get('content').querySelector('button.primary');
  assert.ok(showAllBtn);
  assert.match(showAllBtn.textContent, /Show all results/);
  showAllBtn.click();
  await settle();
  assert.equal(ctx.$state.filter, null);
  assert.equal(ctx.$state.ranked.length, 4);
});

test('window F1/F2/F3/F4/F7: filter bar, autocomplete, Find Similar, resizable splitter, PDF scrubber, Details disclosure, Home pinned/recent, timed pause menu', async () => {
  const invokes = [];
  const askReqs = [];
  const dom = makeDOM(FULL_WINDOW_IDS);
  const ctx = dom.boot('window', async (cmd, args) => {
    invokes.push({ cmd, args });
    if (cmd === 'window_info') {
      return {
        folders: ['/home/user/Downloads', '/home/user/Docs'],
        hotkey: 'Ctrl+Shift+Space',
        copilotKey: false,
        hasCode: true,
        showsPreview: true,
        previewWidth: 360,
        state: { line: '50 files indexed', activity: 'idle', files: 50, searchable: 50, paused: false, busy: false, caveat: 'Indexing 12 left' },
      };
    }
    if (cmd === 'get_history') {
      return {
        pinned: [
          { path: '/home/user/Docs/spec.pdf', kind: 'pdf', title: 'spec.pdf', exists: true },
          { path: '/home/user/Docs/gone.pdf', kind: 'pdf', title: 'gone.pdf', exists: false },
        ],
        recent: [{ query: 'quarterly report', filter: 'documents', code: false, timestamp: 1760000000 }],
      };
    }
    if (cmd === 'ask') {
      askReqs.push(args.request);
      if (args.request.op === 'search' || args.request.op === 'similar') {
        return {
          meaning: true,
          strong: 1,
          total_matches: 1,
          counts_by_kind: { pdf: 1 },
          ms: { embed: 11, search: 17 },
          source: args.request.op === 'similar' ? { path: args.request.path, kind: 'pdf', segment_id: 4 } : undefined,
          hits: [{
            path: '/home/user/Docs/spec.pdf', kind: 'pdf', segment: 'page', segment_id: 4, loc: 2,
            modified: 1760000000, size: 54000, info: { pages: 12 }, excerpt: 'quarterly «budget» summary',
          }],
        };
      }
      if (args.request.op === 'render') return { image: `/tmp/pdf-p${args.request.loc}.jpg` };
      if (args.request.op === 'file_info') {
        return {
          path: args.request.path, kind: 'pdf', size: 54000, modified: 1760000000, indexed_at: 1760000100,
          state: 'done', info: { pages: '12' }, segments: 12, vectors: 12, locs: [],
        };
      }
    }
    return {};
  });
  await settle();

  // F3: Hydrated previewWidth from window_info
  assert.equal(ctx.$state.previewWidth, 360);

  // F4: Home shows sentence-case Pinned files (with Missing badge) and Recent searches, omitting decorative .mark when history exists
  const homeText = dom.byId.get('content').textContent;
  assert.match(homeText, /Pinned files/);
  assert.match(homeText, /spec\.pdf/);
  assert.match(homeText, /Missing/);
  assert.match(homeText, /Recent searches/);
  assert.match(homeText, /Clear history/);
  assert.match(homeText, /quarterly report/);
  assert.equal(dom.byId.get('content').querySelector('.mark'), null, 'decorative hero icon collapses when history exists');

  // F1: Filter-only browse via Date + Folder + Sort selects sends modified_after, folder, sort
  const $filterDate = dom.byId.get('filter-date');
  const $filterFolder = dom.byId.get('filter-folder');
  const $filterSort = dom.byId.get('filter-sort');
  $filterDate.value = '7d';
  $filterDate.dispatch('change');
  $filterFolder.value = '/home/user/Docs';
  $filterFolder.dispatch('change');
  $filterSort.value = 'newest';
  $filterSort.dispatch('change');
  await settle();
  const lastSearch = askReqs.filter((r) => r.op === 'search').at(-1);
  assert.equal(lastSearch.q, '');
  assert.equal(lastSearch.folder, '/home/user/Docs');
  assert.equal(lastSearch.sort, 'newest');
  assert.ok(lastSearch.modified_after > 0);
  assert.equal(dom.byId.get('clear-filters').hidden, false);

  // F1/R06/R13: Latency renders in #count with NO routine Semantic pill/dot, while #caveat exception renders separately!
  assert.match(dom.byId.get('count').textContent, /28 ms/);
  assert.doesNotMatch(dom.byId.get('count').textContent, /Semantic/);
  assert.equal(dom.byId.get('count').querySelector('.badge-warn'), null);
  assert.equal(dom.byId.get('caveat').hidden, false);
  assert.match(dom.byId.get('caveat').textContent, /Indexing 12 left/);

  // F3: PDF Page Scrubber (`]` advances page 2 -> 3, updates Open button to "Open p. 3", opens at page 3!)
  ctx.$state.navigated = true;
  assert.match(dom.byId.get('side').querySelector('.pdf-scrubber').textContent, /p\. 2 \/ 12/);
  dom.fireDocKey(']', { target: dom.byId.get('query') });
  await settle();
  assert.match(dom.byId.get('side').querySelector('.pdf-scrubber').textContent, /p\. 3 \/ 12/);
  const openBtn = dom.byId.get('side').querySelector('.actions button.primary');
  assert.equal(openBtn.textContent, 'Open p. 3');
  openBtn.click();
  await settle();
  assert.ok(invokes.some((c) => c.cmd === 'open_path' && c.args.path === '/home/user/Docs/spec.pdf' && c.args.page === 3));

  // F3: Collapsible Details disclosure loads ask({ op: "file_info" }) on open!
  const detailsEl = dom.byId.get('side').querySelector('details.file-details');
  assert.ok(detailsEl);
  detailsEl.open = true;
  detailsEl.dispatch('toggle');
  await settle();
  assert.ok(askReqs.some((r) => r.op === 'file_info' && r.path === '/home/user/Docs/spec.pdf'));
  assert.match(detailsEl.textContent, /12 indexed parts/);

  // F3: Ctrl+\ toggles preview & persists via set_window_prefs; splitter dblclick resets to 324px
  dom.fireDocKey('\\', { target: dom.byId.get('query'), ctrlKey: true });
  assert.equal(ctx.$state.showsPreview, false);
  assert.ok(invokes.some((c) => c.cmd === 'set_window_prefs' && c.args.showsPreview === false));
  dom.byId.get('splitter').dispatch('dblclick');
  assert.equal(ctx.$state.previewWidth, 324);

  // F2: Find Similar via window-search handoff activates #similar-banner & queries op: "similar"
  dom.emitTauri('window-search', { similarPath: '/home/user/Docs/spec.pdf', similarSegmentId: 4, similarCode: false });
  await settle();
  assert.ok(askReqs.some((r) => r.op === 'similar' && r.path === '/home/user/Docs/spec.pdf'));
  assert.equal(dom.byId.get('similar-banner').hidden, false);
  assert.match(dom.byId.get('similar-banner').textContent, /Similar to/);

  // F7: Window ⋯ menu offers timed pause presets (30 min, 2 hours, until resumed) + live countdown when paused!
  ctx.showMainMenu();
  const menuBtns = dom.byId.get('menu').querySelectorAll('button');
  const pause30 = menuBtns.find((b) => /Pause 30 min/.test(b.textContent));
  const pause2h = menuBtns.find((b) => /Pause 2 hours/.test(b.textContent));
  const pauseInf = menuBtns.find((b) => /Pause until resumed/.test(b.textContent));
  assert.ok(pause30 && pause2h && pauseInf, '⋯ menu must show all 3 timed pause presets');
  pause30.click();
  await settle();
  assert.ok(invokes.some((c) => c.cmd === 'pause_indexing' && c.args.paused === true && c.args.minutes === 30));

  // Timed pause state updates status-line with live countdown & switches menu to Resume indexing
  const futureSecs = Math.floor(Date.now() / 1000) + 25 * 60;
  dom.emitTauri('state', { paused: true, pausedUntil: futureSecs, line: 'Paused', activity: 'idle', files: 50, searchable: 50 });
  assert.match(dom.byId.get('status-line').textContent, /Paused · resumes in \d+ min/);
  ctx.showMainMenu();
  const resumeBtn = dom.byId.get('menu').querySelectorAll('button').find((b) => /Resume indexing/.test(b.textContent));
  assert.ok(resumeBtn, '⋯ menu must show Resume indexing when paused');
  resumeBtn.click();
  await settle();
  assert.ok(invokes.some((c) => c.cmd === 'pause_indexing' && c.args.paused === false));
});

test('window P1 #8, P1 #12 & F1: small-render onerror does not kill in-flight loadBig, operator autocomplete accepts via Enter, and Home example resets conflicting filter', async () => {
  let resolveBigRender;
  const searchReqs = [];
  const dom = makeDOM(FULL_WINDOW_IDS);
  const ctx = dom.boot('window', async (cmd, args) => {
    if (cmd === 'window_info') {
      return {
        folders: ['/home/user/Downloads', '/home/user/Docs'],
        hotkey: null, copilotKey: false, hasCode: true,
        state: { line: '10 files indexed', activity: 'idle', files: 10, searchable: 10 },
      };
    }
    if (cmd === 'get_history') return { recent: [], pinned: [] };
    if (cmd === 'ask' && args.request.op === 'search') {
      searchReqs.push(args.request);
      return {
        meaning: true,
        strong: 1,
        counts_by_kind: { image: 1 },
        hits: [{ path: '/home/user/Docs/photo.heic', kind: 'image', modified: 42 }],
      };
    }
    if (cmd === 'ask' && args.request.op === 'render') {
      if (args.request.pixels <= 240) return { image: '/tmp/evicted-240.jpg' };
      return new Promise((resolve) => { resolveBigRender = resolve; });
    }
    return {};
  });
  await settle();

  // P1 #12: Pre-select Video filter on Home, then click "receipt" example -> conflicting filter resets!
  ctx.setFilter('video');
  assert.equal(ctx.$state.filter, 'video');
  const receiptEx = dom.byId.get('content').querySelectorAll('.example').find((b) => b.textContent.includes('receipt'));
  assert.ok(receiptEx);
  receiptEx.click();
  await settle();
  assert.equal(ctx.$state.filter, null, 'clicking incompatible Home example must clear conflicting kind filter');

  // P1 #8: Seed cached 240px render, re-render side preview, fire onerror on evicted 240px image while 300px loadBig is pending
  await ctx.rendered('/home/user/Docs/photo.heic', 'image', null, 240, 42);
  ctx.renderSide();
  await settle();
  const sideImg = dom.byId.get('side').querySelector('.frame img');
  assert.ok(sideImg);
  assert.equal(sideImg.src, 'asset:///tmp/evicted-240.jpg');
  sideImg.onerror();
  assert.equal(sideImg.isConnected, true, 'small-render onerror must NOT detach img while loadBig is pending');
  resolveBigRender({ image: '/tmp/fresh-300.jpg' });
  await settle();
  assert.equal(sideImg.src, 'asset:///tmp/fresh-300.jpg', 'in-flight loadBig must populate surviving img element');

  // F1: Typing "ext:p" opens operator autocomplete popover; pressing Enter completes "ext:pdf " and searches with ext:["pdf"]!
  const $query = dom.byId.get('query');
  $query.value = 'ext:p';
  $query.selectionStart = 5;
  $query.dispatch('input');
  const suggestEl = dom.doc.body.querySelector('.suggest');
  assert.ok(suggestEl && suggestEl.hidden === false, 'operator autocomplete popover must appear on ext:p');
  dom.fireDocKey('Enter', { target: $query });
  await settle();
  assert.equal($query.value, 'ext:pdf ');
  assert.equal(suggestEl.hidden, true);
  assert.deepEqual(plain(searchReqs.at(-1).ext), ['pdf']);
});

test('QA regressions: panel warning banner mounts above #body, window applyPreviewWidth uses --side-width without inline width, and narrow start collapses preview', async () => {
  // 1. Panel warning banner mounts before #body (above #footer) when #body is a child of #panel.
  const pDom = makeDOM([
    ['panel', 'main'], ['query', 'input'], ['loading-bar', 'div'], ['body', 'section'], ['list', 'div'],
    ['preview', 'div'], ['footer', 'footer'], ['summary', 'span'], ['keys', 'span'], ['activity', 'span'],
  ]);
  const $panel = pDom.byId.get('panel');
  const $body = pDom.byId.get('body');
  const $footer = pDom.byId.get('footer');
  $panel.append($body, $footer);
  pDom.boot('panel', async (cmd) => (cmd === 'debug_query' ? null : {}));
  const banner = $panel.querySelector('.warning-banner');
  assert.ok(banner);
  assert.ok(
    $panel.children.indexOf(banner) < $panel.children.indexOf($body),
    'warning banner must be inserted before #body, not below #footer',
  );

  // 2. Window opening narrow (<760px) auto-collapses preview during start(), and applyPreviewWidth does NOT set inline $side.style.width.
  const wDom = makeDOM(FULL_WINDOW_IDS, { innerWidth: 700, innerHeight: 700 });
  const wCtx = wDom.boot('window', async (cmd) => {
    if (cmd === 'window_info') {
      return {
        folders: ['/home/user/Docs'], hotkey: null, copilotKey: false, hasCode: false,
        showsPreview: true, previewWidth: 480,
        state: { line: '5 files indexed', activity: 'idle', files: 5, searchable: 5 },
      };
    }
    if (cmd === 'get_history') return { recent: [], pinned: [] };
    return {};
  });
  await settle();
  assert.equal(wCtx.$state.showsPreview, false, 'opening window < 760px must auto-collapse preview in start()');
  // Bug #11: dynamic MAX_PREVIEW_WIDTH clamps 480 -> 340 at 700px viewport (700 - 360 = 340)
  assert.equal(wCtx.$state.previewWidth, 340);
  assert.equal(wDom.doc.documentElement.style['--side-width'], '340px');
  assert.equal(wDom.byId.get('side').style.width, undefined, 'applyPreviewWidth must not set inline $side.style.width');
});

// MARK: Wave 2 Unslop & Bug-Fix Tests

test('results & shortcut helpers: MOD_SHIFT, ENTER_KEY, openLabelOf, Audio placeOf without ♪, uniform 1.75 stroke ICONS, and splitHotkey + edge cases', () => {
  const dom = makeDOM([
    ['panel', 'main'], ['query', 'input'], ['loading-bar', 'div'], ['body', 'section'], ['list', 'div'],
    ['preview', 'div'], ['footer', 'footer'], ['summary', 'span'], ['keys', 'span'], ['activity', 'span'],
  ], { platform: 'Win32' });
  const ctx = dom.boot('panel', async (cmd) => (cmd === 'debug_query' ? null : {}));

  const [mod, modShift, enterKey] = plain(vm.runInContext('[MOD, MOD_SHIFT, ENTER_KEY]', ctx));
  assert.equal(mod, 'Ctrl+');
  assert.equal(modShift, 'Ctrl+Shift+');
  assert.equal(enterKey, 'Enter');

  // Audio segment on video uses plain "Audio 0:25" (never U+266A ♪)
  assert.equal(ctx.placeOf({ kind: 'video', segment: 'audio', loc: 25 }), 'Audio 0:25');
  assert.equal(ctx.placeOf({ kind: 'code', segment: 'lines', loc: 12, loc_end: 40 }), 'L12-40');

  // Action-naming Open labels
  assert.equal(ctx.openLabelOf({ kind: 'doc' }), 'Open file');
  assert.equal(ctx.openLabelOf({ kind: 'app' }), 'Open app');
  assert.equal(ctx.openLabelOf({ kind: 'setting' }), 'Open setting');
  assert.equal(ctx.openLabelOf({ kind: 'pdf' }, 1), 'Open file');
  assert.equal(ctx.openLabelOf({ kind: 'pdf' }, 4), 'Open p. 4');

  // Uniform 1.75 stroke SVGs exist for all required icon keys
  for (const key of ['close', 'help', 'audio', 'chevronDown', 'chevronRight', 'minus', 'warning', 'search']) {
    const svg = ctx.iconSvg(key);
    assert.ok(svg.includes('viewBox="0 0 24 24"'), `${key} icon must use 24x24 viewBox`);
    assert.ok(svg.includes('stroke-width="1.75"'), `${key} icon must use stroke-width="1.75"`);
  }

  // splitHotkey handles literal "+" key without dropping it (canonical shared implementation in format.js)
  const shortcutCtx = vm.createContext({
    navigator: { platform: 'Win32' },
    document: { addEventListener() {}, removeEventListener() {} },
    window: { __TAURI__: { core: { invoke: async () => null } }, addEventListener() {}, removeEventListener() {} },
  });
  vm.runInContext(readFileSync(join(__dirname, '../ui/format.js'), 'utf8'), shortcutCtx);
  vm.runInContext(readFileSync(join(__dirname, '../ui/shortcut.js'), 'utf8'), shortcutCtx);
  for (const fn of [ctx.splitHotkey, shortcutCtx.splitHotkey]) {
    assert.deepEqual(plain(fn('Ctrl+Shift+Space')), ['Ctrl', 'Shift', 'Space']);
    assert.deepEqual(plain(fn('Ctrl++')), ['Ctrl', '+']);
    assert.deepEqual(plain(fn('Ctrl+Shift++')), ['Ctrl', 'Shift', '+']);
    assert.deepEqual(plain(fn('+')), ['+']);
    assert.deepEqual(plain(fn('⇧⌘Space')), ['⇧', '⌘', 'Space']);
    assert.deepEqual(plain(fn('⇧⌘+')), ['⇧', '⌘', '+']);
  }
});

test('panel Unslop & Bugs #2/#5/#6: list/preview skeletons, exception-only badges & live-dot, button .moment, toggleBig closes $suggest & preserves $big focus', async () => {
  let resolveMeaning;
  let searchMode = 'pending-meaning';
  const dom = makeDOM([
    ['panel', 'main'], ['query', 'input'], ['loading-bar', 'div'], ['body', 'section'], ['list', 'div'],
    ['preview', 'div'], ['footer', 'footer'], ['summary', 'span'], ['keys', 'span'], ['activity', 'span'],
  ], { platform: 'Linux x86_64' });
  const ctx = dom.boot('panel', async (cmd, args) => {
    if (cmd === 'debug_query') return null;
    if (cmd === 'get_history') return { recent: [], pinned: [] };
    if (cmd === 'ask' && args.request.op === 'search') {
      if (!args.request.meaning) {
        return { meaning: false, strong: 0, hits: [] };
      }
      if (searchMode === 'pending-meaning') {
        return new Promise((r) => { resolveMeaning = r; });
      }
      if (searchMode === 'words-only') {
        return {
          meaning: false,
          strong: 1,
          hits: [{ path: '/home/user/clip.mp4', kind: 'video', segment: 'frame', loc: 4, info: { duration: 20 } }],
        };
      }
      return {
        meaning: true,
        strong: 2,
        ms: { embed: 8, search: 4 },
        hits: [
          { path: '/home/user/clip.mp4', kind: 'video', segment: 'frame', loc: 4, info: { duration: 20 } },
          { path: '/home/user/app.desktop', kind: 'app', title: 'Editor' },
        ],
      };
    }
    if (cmd === 'ask' && args.request.op === 'render') return { image: '/tmp/frame.jpg' };
    return {};
  });

  const $query = dom.byId.get('query');
  const $list = dom.byId.get('list');
  const $preview = dom.byId.get('preview');
  const $summary = dom.byId.get('summary');
  const $keys = dom.byId.get('keys');

  // Phase === "words" with 0 keyword hits: renders geometry-matched list & preview skeletons + live-dot in warming badge!
  $query.value = 'sunset';
  $query.dispatch('input');
  await settle();
  assert.equal($list.hidden, false, 'list stays visible with skeletons while meaning search runs');
  assert.equal($list.querySelectorAll('.skeleton-row').length, 5);
  assert.ok($preview.querySelector('.skeleton-preview'), 'preview renders skeleton instead of Searching text');
  assert.ok($summary.querySelector('.badge-warn.warming .live-dot'), 'warming state renders pulsing .live-dot');
  assert.match($summary.textContent, /Keywords only/);

  // Flush timer -> resolve with meaning: false (wordsOnly): static Keywords only badge with NO live-dot!
  dom.flushTimers();
  resolveMeaning({
    meaning: false,
    strong: 1,
    hits: [{ path: '/home/user/clip.mp4', kind: 'video', segment: 'frame', loc: 4, info: { duration: 20 } }],
  });
  await settle();
  assert.ok($summary.querySelector('.badge-warn'), 'wordsOnly renders exception badge');
  assert.equal($summary.querySelector('.live-dot'), null, 'static wordsOnly badge must not render pulsing live-dot');

  // Bug #5: Video .moment is a keyboard-accessible <button type="button">
  const moment = $preview.querySelector('.moment');
  assert.ok(moment);
  assert.equal(moment.tagName, 'BUTTON');
  assert.ok(moment.getAttribute('aria-label')?.includes('Play from'));

  // Action-naming buttons & Win/Linux shortcut hygiene (no Ctrl+⇧, no ␣, no ↩)
  const openBtn = $preview.querySelector('.buttons button.primary');
  assert.equal(openBtn.textContent, 'Open file');
  const copyPathBtn = $preview.querySelectorAll('button').find((b) => b.getAttribute('aria-label') === 'Copy path');
  assert.ok(copyPathBtn);
  assert.equal(copyPathBtn.title, 'Copy path (Ctrl+Shift+C)');
  assert.equal($keys.textContent.includes('␣'), false);
  assert.equal($keys.textContent.includes('↩'), false);
  assert.ok($keys.textContent.includes('Enter Open'));
  assert.ok($keys.textContent.includes('Space Preview'));

  // Meaning results: NO routine Semantic pill or live-dot!
  searchMode = 'meaning';
  $query.value = 'sunset ext:m';
  $query.selectionStart = 12;
  $query.dispatch('input');
  dom.flushTimers();
  await settle();
  assert.equal($summary.querySelector('.badge-warn'), null);
  assert.equal($summary.querySelector('.live-dot'), null);
  assert.doesNotMatch($summary.textContent, /Semantic/);

  // Bug #2: toggleBig() closes open $suggest popover!
  const suggestEl = dom.byId.get('panel').querySelector('.suggest');
  assert.equal(suggestEl.hidden, false, 'operator suggest should be open for ext:m');
  ctx.$state.navigated = true;
  ctx.toggleBig();
  assert.equal(suggestEl.hidden, true, 'toggleBig must close $suggest popover');

  // Bug #6: ArrowDown inside $big preserves focus inside $big (never drops to body)
  const bigCloseBtn = ctx.$bigEl.querySelector('button.close');
  assert.ok(bigCloseBtn.innerHTML.includes('<svg'), 'Big Preview close button uses SVG instead of raw ×');
  bigCloseBtn.focus();
  assert.equal(dom.doc.activeElement, bigCloseBtn);
  dom.fireDocKey('ArrowDown', { target: bigCloseBtn });
  assert.equal(dom.doc.activeElement, ctx.$bigEl, 'renderBig must preserve focus inside $big after ArrowDown');
  assert.equal(ctx.$bigEl.querySelector('button.primary').textContent, 'Open app');
});

test('window Unslop & Bugs #2/#6/#8/#9/#11: awaits history before Home render, code skeleton, Keywords-only badge, #count diffing, $helpPopover focus, $big overlay & focus, dynamic resize clamp', async () => {
  let resolveHistory;
  let searchMode = 'pending';
  let resolveSearch;
  const dom = makeDOM(FULL_WINDOW_IDS, { innerWidth: 870, innerHeight: 720, platform: 'Linux x86_64' });
  const ctx = dom.boot('window', async (cmd, args) => {
    if (cmd === 'window_info') {
      return {
        folders: ['/home/user/Docs'],
        hotkey: 'Ctrl++',
        copilotKey: false,
        hasCode: true,
        showsPreview: true,
        previewWidth: 520,
        state: { line: '10 files indexed', activity: 'idle', files: 10, searchable: 10 },
      };
    }
    if (cmd === 'get_history') {
      return new Promise((r) => { resolveHistory = r; });
    }
    if (cmd === 'ask' && args.request.op === 'search') {
      if (searchMode === 'pending') {
        return new Promise((r) => { resolveSearch = r; });
      }
      return {
        meaning: false,
        strong: 2,
        counts_by_kind: { doc: 2 },
        ms: { embed: 0, search: 6 },
        hits: [
          { path: '/home/user/Docs/a.txt', kind: 'doc', segment: 'chunk', excerpt: 'first' },
          { path: '/home/user/Docs/b.txt', kind: 'doc', segment: 'chunk', excerpt: 'second' },
        ],
      };
    }
    return {};
  });

  // R07: Home does not render until BOTH window_info AND get_history resolve (no layout shift flash)
  await settle();
  assert.equal(dom.byId.get('content').childElementCount, 0, 'Home must wait for get_history before initial render');
  resolveHistory({
    pinned: [{ path: '/home/user/Docs/a.txt', kind: 'doc', title: 'a.txt', exists: true }],
    recent: [],
  });
  await settle();
  assert.match(dom.byId.get('content').textContent, /Pinned files/);
  assert.equal(dom.byId.get('content').querySelector('.mark'), null);
  // Keycaps preserve literal "+" from "Ctrl++"
  const keycaps = dom.byId.get('content').querySelectorAll('.keycap').map((el) => el.textContent);
  assert.deepEqual(keycaps, ['Ctrl', '+']);

  // Bug #11: At 870px viewport, previewWidth 520 clamps dynamically to 510 (870 - 360)
  assert.equal(ctx.$state.previewWidth, 510);
  assert.equal(dom.doc.documentElement.style['--side-width'], '510px');

  // R10: Code search renders .skeleton-code-list while search is pending
  ctx.setFilter('code');
  const $query = dom.byId.get('query');
  $query.value = 'retry';
  $query.dispatch('input');
  assert.ok(dom.byId.get('content').querySelector('.skeleton-code-list'), 'code mode must render code skeleton rows');
  dom.flushTimers();
  resolveSearch({ meaning: true, strong: 0, hits: [] });
  await settle();

  // R06/R13: meaning: false renders exception badge "Keywords only" with NO dot
  searchMode = 'keywords-only';
  ctx.setFilter(null);
  $query.value = 'first';
  $query.dispatch('input');
  dom.flushTimers();
  await settle();
  const $count = dom.byId.get('count');
  assert.ok($count.querySelector('.badge-warn'), 'meaning: false must show Keywords only exception badge');
  assert.equal($count.querySelector('.badge-warn').textContent, 'Keywords only');
  assert.equal($count.querySelector('.dot'), null);

  // Bug #8: Unchanged #count is NOT mutated on subsequent indexing state ticks (no SR live-region spam)
  let countReplaceCalls = 0;
  const origReplace = $count.replaceChildren.bind($count);
  $count.replaceChildren = (...nodes) => {
    countReplaceCalls += 1;
    return origReplace(...nodes);
  };
  dom.emitTauri('state', { line: 'Indexing 10%', activity: 'indexing', files: 10, searchable: 10, busy: true });
  dom.emitTauri('state', { line: 'Indexing 20%', activity: 'indexing', files: 10, searchable: 10, busy: true });
  assert.equal(countReplaceCalls, 0, 'unrelated state ticks must not mutate #count live region');

  // Bug #9: $helpPopover moves focus into close button, uses Ctrl+Shift+ / Ctrl+Enter, and restores focus on Escape
  const $syntaxHelp = dom.byId.get('syntax-help');
  $syntaxHelp.focus();
  $syntaxHelp.click();
  const helpEl = dom.doc.body.querySelector('.help-popover');
  assert.equal(helpEl.hidden, false);
  const helpClose = helpEl.querySelector('.help-popover-close');
  assert.ok(helpClose);
  assert.equal(dom.doc.activeElement, helpClose, 'opening help popover must move focus to close button');
  assert.ok(helpEl.textContent.includes('Ctrl+Shift+S'));
  assert.ok(helpEl.textContent.includes('Ctrl+Enter'));
  assert.equal(helpEl.textContent.includes('Ctrl+⇧'), false);
  assert.equal(helpEl.textContent.includes('Ctrl+↩'), false);
  dom.fireDocKey('Escape', { target: helpClose });
  assert.equal(helpEl.hidden, true);
  assert.equal(dom.doc.activeElement, $syntaxHelp, 'closing help popover via Escape must restore focus to trigger');

  // Bug #2 & #6: toggleBig() closes $helpPopover/$menu/$suggest and ArrowRight preserves focus inside $big
  $syntaxHelp.click();
  assert.equal(helpEl.hidden, false);
  ctx.$state.navigated = true;
  ctx.toggleBig();
  assert.equal(helpEl.hidden, true, 'toggleBig must close $helpPopover');
  const bigClose = ctx.$bigEl.querySelector('button.close');
  assert.ok(bigClose.innerHTML.includes('<svg'));
  bigClose.focus();
  dom.fireDocKey('ArrowRight', { target: bigClose });
  assert.equal(dom.doc.activeElement, ctx.$bigEl, 'renderBig must preserve focus inside $big across ArrowRight');
  ctx.closeBig();
});

test('UX polish regressions: panel prefix error clears meaning timer, actionError stays dismissible outside searchError, no redundant pin toast, and caret syncs autocomplete', async () => {
  const searchReqs = [];
  const dom = makeDOM([
    ['panel', 'main'], ['query', 'input'], ['loading-bar', 'div'], ['body', 'section'], ['list', 'div'],
    ['preview', 'div'], ['footer', 'footer'], ['summary', 'span'], ['keys', 'span'], ['activity', 'span'],
  ], { platform: 'Linux x86_64' });
  const ctx = dom.boot('panel', async (cmd, args) => {
    if (cmd === 'ask') {
      if (args.request.op === 'search') {
        searchReqs.push(args.request);
        if (args.request.prefix_last) throw new Error('search-service crashed');
        return { meaning: true, strong: 1, hits: [{ path: '/a.pdf', kind: 'pdf' }] };
      }
      return {};
    }
    if (cmd === 'toggle_pin_file') return { pinned: true, history: { pinned: [{ path: '/a.pdf', kind: 'pdf' }], recent: [] } };
    if (cmd === 'open_path') throw new Error('permission denied');
    return {};
  });
  await settle();

  // Prefix search failure clears pending meaning timer so delayed meaning RPC never fires
  const $query = dom.byId.get('query');
  $query.value = 'budget';
  $query.dispatch('input');
  await settle();
  dom.flushTimers();
  await settle();
  assert.equal(searchReqs.filter((r) => r.meaning === true).length, 0, 'meaning RPC must be cancelled when prefix search fails');

  // Action error goes to dismissible .warning-banner.is-error, NOT "Search failed:" in footer
  ctx.$state.searchError = null;
  ctx.$state.phase = 'meaning';
  ctx.$state.strong = [{ path: '/a.pdf', kind: 'pdf', title: 'a.pdf' }];
  ctx.$state.selection = '/a.pdf';
  ctx.openSelected();
  await settle();
  const banner = dom.byId.get('panel').children.find((c) => c.className?.includes('warning-banner'));
  assert.ok(banner && !banner.hidden && banner.className.includes('is-error'), 'actionError must show in dismissible error banner');
  assert.equal(ctx.$state.searchError, null, 'actionError must never pollute searchError');
  assert.doesNotMatch(dom.byId.get('summary').textContent, /Search failed/);
  banner.querySelector('button').click();
  assert.equal(banner.hidden, true, 'dismissing actionError banner hides it');

  // Pin toggle does NOT flash redundant "Pinned file" success toast
  ctx.togglePinSelected();
  await settle();
  assert.doesNotMatch(dom.byId.get('summary').textContent, /Pinned file/);

  // Caret move (click / ArrowLeft keyup) updates operator suggestions popover
  ctx.$state.roots = ['/home/user/Downloads'];
  $query.value = 'in:down notes';
  $query.selectionStart = 7;
  $query.dispatch('click');
  const suggest = dom.byId.get('panel').children.find((c) => c.className?.includes('suggest'));
  assert.ok(suggest && !suggest.hidden, 'clicking inside operator token opens suggestions');
  $query.selectionStart = 12;
  $query.dispatch('keyup', { key: 'ArrowLeft' });
  assert.equal(suggest.hidden, true, 'moving caret off operator token closes suggestions');
});

test('UX polish regressions: window operator sync, Show all results preserves non-kind filters, missing pin unpin button, scoped remove_recent_search, narrow manual override, and audio fallback', async () => {
  const invokes = [];
  const dom = makeDOM(FULL_WINDOW_IDS, { innerWidth: 1024, innerHeight: 768 });
  class FailingAudio {
    constructor(src) { this.src = src; this.paused = true; }
    play() { return Promise.reject(new Error('unsupported codec')); }
    pause() { this.paused = true; }
    removeAttribute() { this.src = ''; }
    load() {}
  }
  const ctx = dom.boot('window', async (cmd, args) => {
    invokes.push({ cmd, args });
    if (cmd === 'window_info') {
      return { folders: ['/home/user/Docs'], hasCode: false, showsPreview: true, previewWidth: 324, state: { files: 10, searchable: 10 } };
    }
    if (cmd === 'get_history') {
      return {
        pinned: [{ path: '/home/user/Docs/gone.pdf', kind: 'pdf', title: 'gone.pdf', exists: false }],
        recent: [{ query: 'tax', filter: 'documents', code: false }],
      };
    }
    if (cmd === 'remove_recent_search') return { pinned: [], recent: [] };
    if (cmd === 'toggle_pin_file') {
      return {
        pinned: false,
        history: {
          pinned: [],
          recent: [{ query: 'tax', filter: 'documents', code: false }],
        },
      };
    }
    if (cmd === 'ask' && args.request.op === 'search') {
      return {
        meaning: true,
        strong: args.request.kinds?.includes('image') ? 0 : 1,
        counts_by_kind: { doc: 1 },
        hits: args.request.kinds?.includes('image') ? [] : [{ path: '/home/user/Docs/tax.txt', kind: 'doc' }],
      };
    }
    return {};
  }, { AudioClass: FailingAudio });
  await settle();

  // Missing pinned card renders inline Unpin button without nesting buttons
  const unpinBtn = dom.byId.get('content').querySelector('button.pinned-unpin');
  assert.ok(unpinBtn, 'missing pinned card must include inline Unpin button');
  unpinBtn.click();
  await settle();
  assert.ok(invokes.some((c) => c.cmd === 'toggle_pin_file' && c.args.path === '/home/user/Docs/gone.pdf'));

  // Scoped remove_recent_search includes filter and code
  const rmRecent = dom.byId.get('content').querySelector('button.recent-remove');
  assert.ok(rmRecent);
  rmRecent.click();
  await settle();
  assert.deepEqual(
    plain(invokes.find((c) => c.cmd === 'remove_recent_search').args),
    { query: 'tax', filter: 'documents', code: false },
  );

  // Show all results clears only kind filter and preserves inline ext: operator
  dom.byId.get('query').value = 'kind:image ext:txt budget';
  dom.byId.get('query').dispatch('input');
  dom.flushTimers();
  await settle();
  ctx.$state.filter = 'images';
  ctx.renderContent();
  const showAllBtn = dom.byId.get('content').querySelector('button.primary');
  assert.ok(showAllBtn && /Show all results/.test(showAllBtn.textContent));
  showAllBtn.click();
  await settle();
  assert.equal(dom.byId.get('query').value, 'ext:txt budget', 'Show all results must preserve non-kind ext: operator');

  // Filter dropdown onchange strips conflicting inline operator
  dom.byId.get('query').value = 'after:7d budget';
  ctx.$state.query = 'after:7d budget';
  const $date = dom.byId.get('filter-date');
  $date.value = '30d';
  $date.dispatch('change');
  await settle();
  assert.equal(dom.byId.get('query').value, 'budget', 'changing date dropdown must strip conflicting inline after: token');

  // Manual preview toggle on narrow viewport overrides auto-collapse until widened again
  ctx.window.innerWidth = 640;
  dom.fireWin('resize');
  assert.equal(ctx.$state.showsPreview, false, 'narrow viewport auto-collapses preview');
  ctx.togglePreviewPane();
  assert.equal(ctx.$state.showsPreview, true, 'user manually reopened preview');
  ctx.window.innerWidth = 620;
  dom.fireWin('resize');
  assert.equal(ctx.$state.showsPreview, true, 'manual override keeps preview open on narrow resize');
  ctx.window.innerWidth = 900;
  dom.fireWin('resize');
  ctx.window.innerWidth = 640;
  dom.fireWin('resize');
  assert.equal(ctx.$state.showsPreview, false, 'widening resets override so shrinking auto-collapses again');

  // Audio playback failure shows plain message and inline Open file button
  ctx.$state.showsPreview = true;
  ctx.$state.ranked = [{ path: '/home/user/Docs/note.m4a', kind: 'audio', loc: 2, info: { duration: 30 } }];
  ctx.$state.selection = '/home/user/Docs/note.m4a';
  ctx.$state.hasResults = true;
  ctx.renderSide();
  const playBtn = dom.byId.get('side').querySelector('button.toggle');
  playBtn.click();
  await settle();
  const openFallback = dom.byId.get('side').querySelector('button.audio-open-fallback');
  assert.ok(openFallback, 'audio playback error must show inline Open file button');
  openFallback.click();
  await settle();
  assert.ok(invokes.some((c) => c.cmd === 'open_path' && c.args.path === '/home/user/Docs/note.m4a'));
});



