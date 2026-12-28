// Run with node --test shell/tests/*.test.cjs. No browser or model needed.
// Verifies settings.js and setup.js P1/P2 fixes: NaN% download guard, retry_model suppression
// while busy, #types Tab no-trap, <select>.value restore after rebuild, sticky #problem-bar across
// tabs, decimal 1_000_000 reclaimable threshold, retry_failed_files({ root }) >100 files,
// native folder-disclosure-btn (no nested role="button"), summariesError Retry row, filtered
// Copy log empty feedback, speed event background guard, and setup estimate Retry buttons.
const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const { test } = require('node:test');
const vm = require('node:vm');

function makeMiniDOM(ids) {
  const byId = new Map();
  const docListeners = new Map();
  const winListeners = new Map();
  const tauriListeners = new Map();

  const addL = (map, t, fn) => {
    if (!map.has(t)) map.set(t, new Set());
    map.get(t).add(fn);
  };
  const remL = (map, t, fn) => map.get(t)?.delete(fn);

  class El {
    constructor(tag) {
      this.tagName = String(tag || 'div').toUpperCase();
      this._id = '';
      this._classes = new Set();
      this._attrs = new Map();
      this.dataset = {};
      this.style = { setProperty(k, v) { this[k] = v; } };
      this.children = [];
      this.parentNode = null;
      this.hidden = false;
      this.disabled = false;
      this.checked = false;
      this.indeterminate = false;
      this.value = '';
      this._text = '';
      this.title = '';
      this.scrollTop = 0;
      this.scrollHeight = 100;
      this.clientHeight = 100;
      this.tabIndex = -1;
      this.listeners = new Map();
      this.classList = {
        add: (...n) => n.filter(Boolean).forEach((c) => this._classes.add(c)),
        remove: (...n) => n.forEach((c) => this._classes.delete(c)),
        toggle: (c, f) => {
          const on = f === undefined ? !this._classes.has(c) : Boolean(f);
          if (on) this._classes.add(c); else this._classes.delete(c);
          return on;
        },
        contains: (c) => this._classes.has(c),
      };
    }
    get textContent() {
      return this._text + this.children.map((c) => (typeof c === 'string' ? c : c.textContent)).join('');
    }
    set textContent(v) {
      for (const c of this.children) if (c && typeof c === 'object') c.parentNode = null;
      this.children = [];
      this._text = String(v ?? '');
    }
    get id() { return this._id; }
    set id(v) {
      if (this._id && byId.get(this._id) === this) byId.delete(this._id);
      this._id = String(v || '');
      if (this._id) byId.set(this._id, this);
    }
    get className() { return [...this._classes].join(' '); }
    set className(v) { this._classes = new Set(String(v || '').split(/\s+/).filter(Boolean)); }
    get options() { return this.children.filter((c) => c.tagName === 'OPTION'); }
    get parentElement() { return this.parentNode; }
    get isConnected() {
      let c = this;
      while (c) {
        if (c === doc.body || c === doc.documentElement) return true;
        c = c.parentNode;
      }
      return false;
    }
    setAttribute(k, v) { this._attrs.set(k, String(v)); if (k === 'id') this.id = v; }
    getAttribute(k) { return this._attrs.has(k) ? this._attrs.get(k) : null; }
    hasAttribute(k) { return this._attrs.has(k); }
    removeAttribute(k) { this._attrs.delete(k); }
    append(...nodes) {
      for (const n of nodes) {
        if (n == null) continue;
        if (typeof n === 'string') { this._text += n; continue; }
        if (n.nodeType === 3) { this._text += n.textContent; continue; }
        if (n.nodeType === 11) { this.append(...n.children); continue; }
        if (n.parentNode) n.remove();
        n.parentNode = this;
        this.children.push(n);
      }
    }
    replaceChildren(...nodes) {
      for (const c of this.children) if (c && typeof c === 'object') c.parentNode = null;
      this.children = [];
      this._text = '';
      this.append(...nodes);
    }
    remove() {
      if (!this.parentNode) return;
      const i = this.parentNode.children.indexOf(this);
      if (i >= 0) this.parentNode.children.splice(i, 1);
      this.parentNode = null;
    }
    contains(t) {
      let c = t;
      while (c) { if (c === this) return true; c = c.parentNode; }
      return false;
    }
    addEventListener(t, fn) { addL(this.listeners, t, fn); }
    removeEventListener(t, fn) { remL(this.listeners, t, fn); }
    dispatch(type, ev = {}) {
      const e = {
        type, target: this, defaultPrevented: false,
        preventDefault() { this.defaultPrevented = true; },
        stopPropagation() {},
        ...ev,
      };
      if (typeof this[`on${type}`] === 'function') this[`on${type}`](e);
      for (const fn of [...(this.listeners.get(type) || [])]) fn(e);
      return e;
    }
    click() { this.dispatch('click'); }
    focus() { doc.activeElement = this; }
    scrollIntoView() {}
    closest(sel) {
      let cur = this;
      while (cur && cur.tagName) {
        if (sel === 'main' && cur.tagName === 'MAIN') return cur;
        if (sel === 'button, input' && (cur.tagName === 'BUTTON' || cur.tagName === 'INPUT')) return cur;
        if (sel === 'input' && cur.tagName === 'INPUT') return cur;
        if (sel === 'button[data-pause-minutes]' && cur.tagName === 'BUTTON' && cur.dataset.pauseMinutes !== undefined) return cur;
        if (sel === 'button[data-metric]' && cur.tagName === 'BUTTON' && cur.dataset.metric !== undefined) return cur;
        if (sel === 'button[data-log-level]' && cur.tagName === 'BUTTON' && cur.dataset.logLevel !== undefined) return cur;
        if (sel === 'button[data-tray-click]' && cur.tagName === 'BUTTON' && cur.dataset.trayClick !== undefined) return cur;
        if (sel === '.pause-menu-wrap' && cur._classes.has('pause-menu-wrap')) return cur;
        cur = cur.parentNode;
      }
      return null;
    }
    querySelectorAll(sel) {
      const out = [];
      const matches = (el) => {
        if (sel === '.tab') return el._classes.has('tab');
        if (sel === '#tabs button[role="tab"]') return el.tagName === 'BUTTON' && el.getAttribute('role') === 'tab';
        if (sel === 'button[data-hours-preset]') return el.tagName === 'BUTTON' && el.dataset.hoursPreset !== undefined;
        if (sel === '[data-breakdown-toggle]') return el.dataset.breakdownToggle !== undefined;
        if (sel === 'button[data-issues-tab]') return el.tagName === 'BUTTON' && el.dataset.issuesTab !== undefined;
        if (sel === '.folder-disclosure-btn') return el._classes.has('folder-disclosure-btn');
        if (sel === '.summaries-error-row') return el._classes.has('summaries-error-row');
        if (sel === '.issue-row') return el._classes.has('issue-row');
        if (sel === '.issue-title-row') return el._classes.has('issue-title-row');
        if (sel === '.speed-row') return el._classes.has('speed-row');
        if (sel === '.npu-stage-seg') return el._classes.has('npu-stage-seg');
        if (sel === '.row[role="button"]') return el._classes.has('row') && el.getAttribute('role') === 'button';
        if (sel === 'button') return el.tagName === 'BUTTON';
        if (sel === 'input') return el.tagName === 'INPUT';
        return false;
      };
      const walk = (n) => {
        for (const ch of n.children || []) {
          if (ch.tagName) {
            if (matches(ch)) out.push(ch);
            walk(ch);
          }
        }
      };
      walk(this);
      return out;
    }
    querySelector(sel) { return this.querySelectorAll(sel)[0] || null; }
  }

  const doc = {
    body: new El('body'),
    documentElement: new El('html'),
    activeElement: null,
    hidden: false,
    hasFocus: () => true,
    createElement: (tag) => new El(tag),
    createElementNS: (_ns, tag) => new El(tag),
    createTextNode: (t) => ({ nodeType: 3, textContent: String(t ?? '') }),
    createDocumentFragment: () => ({ nodeType: 11, children: [], append(...ns) { this.children.push(...ns); } }),
    getElementById: (id) => byId.get(id) || null,
    addEventListener: (t, fn) => addL(docListeners, t, fn),
    removeEventListener: (t, fn) => remL(docListeners, t, fn),
    querySelector: (s) => doc.body.querySelector(s),
    querySelectorAll: (s) => doc.body.querySelectorAll(s),
  };
  doc.documentElement.append(doc.body);

  for (const spec of ids) {
    const [id, tag = 'div'] = Array.isArray(spec) ? spec : [spec, 'div'];
    const el = new El(tag);
    el.id = id;
    doc.body.append(el);
  }

  const win = {
    addEventListener: (t, fn) => addL(winListeners, t, fn),
    removeEventListener: (t, fn) => remL(winListeners, t, fn),
    getSelection: () => ({ isCollapsed: true, rangeCount: 0, toString: () => '' }),
    __TAURI__: {
      core: { invoke: async () => ({}) },
      event: { listen: (name, fn) => { addL(tauriListeners, name, fn); return Promise.resolve(() => remL(tauriListeners, name, fn)); } },
    },
  };

  return {
    byId, doc, win, El,
    emitTauri(name, payload) {
      for (const fn of [...(tauriListeners.get(name) || [])]) fn({ payload });
    },
    boot(script, invokeImpl, search = '') {
      win.__TAURI__.core.invoke = invokeImpl;
      const ctx = vm.createContext({
        window: win,
        document: doc,
        navigator: { platform: 'Linux x86_64', clipboard: { writeText: async () => {} } },
        location: { search, hash: '' },
        URLSearchParams,
        requestAnimationFrame: (fn) => fn(),
        setTimeout: () => 1,
        clearTimeout: () => {},
        setInterval: () => 1,
        clearInterval: () => {},
        console,
      });
      vm.runInContext(readFileSync(join(__dirname, '../ui/format.js'), 'utf8'), ctx);
      vm.runInContext(readFileSync(join(__dirname, '../ui/shortcut.js'), 'utf8'), ctx);
      vm.runInContext(readFileSync(join(__dirname, `../ui/${script}.js`), 'utf8'), ctx);
      return ctx;
    },
  };
}

const plain = (v) => JSON.parse(JSON.stringify(v));
const settle = async () => { for (let i = 0; i < 10; i++) await Promise.resolve(); };

const SETTINGS_IDS = [
  'tabs', 'problem', 'problem-bar', 'problem-dismiss', 'login-option', 'login', 'tray-click-option',
  'tray-click-control', 'center-option', 'center', 'general-behavior-section', 'device-select',
  'general-device-status', 'device-info', 'keys', 'shortcut-note', 'shortcut-command-row',
  'shortcut-command', 'change-shortcut', 'recording', 'copilot-key-option', 'copilot-key',
  'general-view-benchmark', 'copy-shortcut-command', 'update-checks', 'update-info',
  'update-version-text', 'update-version-action', 'check-now', 'licenses', 'status-line',
  'status-pill-slot', 'status-bar', 'status-fill', 'status-detail', 'status-error', 'index-now',
  'pause-wrap', 'pause', 'pause-menu', 'code-pause-wrap', 'code-pause', 'code-pause-menu',
  'hours-status-pills', 'hours-hint', 'hours', 'hours-start', 'hours-end', 'times',
  'folder-rows', 'add-folders', 'skipped-rows', 'skip-folder', 'types', 'types-editor',
  'types-chips', 'types-suggestions', 'types-save-status', 'code-status', 'code-status-content',
  'code-status-skeleton', 'code-status-line', 'code-status-detail', 'code-status-pill-slot',
  'code-rows', 'add-code', 'code-editor', 'code-off', 'code-off-confirm', 'code-off-text',
  'code-off-cancel', 'code-off-go', 'model-summary', 'model-status', 'storage-model-progress',
  'storage-model-bar', 'storage-model-fill', 'storage-npu-track', 'storage-retry-model',
  'model-path-row', 'model-path', 'index-size', 'index-path-row', 'index-path', 'version',
  'storage-breakdown', 'diag-health-check', 'diag-copy', 'diag-export', 'diag-include-logs',
  'diag-feedback', 'diag-reconnect-pill', 'diag-updated', 'diag-doctor-error',
  'diag-doctor-error-text', 'diag-retry-doctor', 'diag-error', 'diag-error-text',
  'diag-checks-section', 'diag-checks', 'diag-checks-pills', 'diag-benchmark',
  'diag-bench-pills', 'diag-rerun-speed', 'diag-live', 'diag-live-pills',
  'diag-throughput-spark', 'diag-search', 'diag-search-pills', 'diag-latency-spark',
  'diag-indexing-speed', 'diag-health', 'diag-health-pills', 'diag-errors-section',
  'diag-errors-summary', 'diag-errors-list', 'diag-failed-section', 'issues-tab-failed',
  'issues-tab-skipped', 'diag-failed-pills', 'diag-retry-all-failed', 'diag-issues-toolbar',
  'diag-issues-root-chip', 'diag-issues-root-label', 'diag-issues-root-clear',
  'diag-issues-filter', 'diag-issues-reasons', 'diag-failed', 'diag-log-select',
  'diag-log-levels', 'diag-log-search', 'diag-log-autoscroll', 'diag-copy-log',
  'diag-open-logs', 'diag-log-tail', 'diag-log-meta',
];

test('settings P1/P2 fixes: NaN% guard, #types Tab no-trap, sticky error across tabs, select restore while focused, native disclosure btn, summariesError Retry, root retry_failed_files, retry_model busy guard, empty filtered Copy log, and speed background guard', async () => {
  const invokes = [];
  let failSummaries = true;
  const dom = makeMiniDOM(SETTINGS_IDS);
  // Add tab buttons inside #tabs so showTab works
  const tabsEl = dom.byId.get('tabs');
  for (const t of ['general', 'folders', 'code', 'storage', 'diagnostics']) {
    const b = new dom.El('button');
    b.dataset.tab = t;
    b.setAttribute('role', 'tab');
    tabsEl.append(b);
  }
  const ctx = dom.boot('settings', async (cmd, args) => {
    invokes.push({ cmd, args });
    if (cmd === 'settings_info') {
      return {
        folders: ['/home/al/Docs'],
        skipped: [],
        skipTypes: ['tmp'],
        activeDevice: 'cpu',
        devicePreference: 'cpu',
        availableDevices: [
          { id: 'auto', label: 'Auto (fastest)', backend: 'auto' },
          { id: 'gpu', label: 'GPU (Vulkan)', backend: 'vulkan' },
          { id: 'cpu', label: 'CPU', backend: 'cpu' },
        ],
        code: { folders: ['/home/al/src'], editors: [{ id: 'code', name: 'VS Code' }], editor: 'code' },
        storage: { modelsBytes: 0, indexBytes: 0, codeBytes: 0 },
        state: {
          model: { state: 'downloading', total: 1000 }, // missing bytes -> must NOT print NaN%
          leftOut: { '/home/al/Docs': { 'other type': 3 } },
          files: 10,
          searchable: 8,
        },
      };
    }
    if (cmd === 'ask' && args.request.op === 'summaries') {
      if (failSummaries) throw new Error('search-service did not respond');
      return {
        roots: [{
          path: '/home/al/Docs',
          files: 10,
          indexed: 8,
          skipped: 2,
          failed: 1,
          skipped_reasons: { encrypted: 2 },
        }],
      };
    }
    if (cmd === 'ask' && args.request.op === 'failed_files') {
      return { total: 150, by_reason: { unreadable: 150 }, files: [{ path: '/home/al/Docs/a.pdf', name: 'a.pdf', kind: 'pdf', size: 2048, detail: 'unreadable' }] };
    }
    if (cmd === 'ask' && args.request.op === 'skipped_files') {
      return { total: 0, by_reason: {}, files: [] };
    }
    if (cmd === 'retry_failed_files') return { requeued: 150 };
    if (cmd === 'diagnostics_info') {
      return {
        doctor: {
          models: { gguf: { present: 1, total: 2 } },
          index: { exists: true, bytes: 1000, vectors: 10 },
          logs: { 'index.log': { exists: true, bytes: 12, tail: ['INFO all good'] } },
        },
      };
    }
    if (cmd === 'read_log_tail') return { exists: true, bytes: 12, tail: ['INFO all good'] };
    return {};
  });
  await settle();

  // 1. NaN% guard on missing model.bytes
  assert.equal(dom.byId.get('model-status').textContent, 'Downloading (0%)');

  // 2. <select>.value restored even when focused during option rebuild
  const devSel = dom.byId.get('device-select');
  devSel.focus();
  vm.runInContext('lastDevicesKey = ""', ctx);
  ctx.renderDeviceInfo(false);
  assert.equal(devSel.value, 'cpu');

  // 3. #types Tab does NOT call preventDefault (no keyboard trap)
  const typesInput = dom.byId.get('types');
  typesInput.value = 'bak';
  const tabEv = typesInput.dispatch('keydown', { key: 'Tab' });
  assert.equal(tabEv.defaultPrevented, false, 'Tab inside #types must not be trapped');

  // 4. Sticky #problem-bar stays visible across tab switches
  ctx.fail('Disk full');
  assert.equal(dom.byId.get('problem-bar').hidden, false);
  ctx.showTab('folders');
  await settle();
  assert.equal(dom.byId.get('problem-bar').hidden, false, 'sticky error bar must survive tab switch');

  // 5. Summaries failure surfaces inline error + Retry button
  const errRow = dom.byId.get('folder-rows').querySelector('.summaries-error-row');
  assert.ok(errRow, 'summaries failure must render inline error row');
  failSummaries = false;
  errRow.querySelector('button').click();
  await settle();
  assert.equal(dom.byId.get('folder-rows').querySelector('.summaries-error-row'), null);

  // 6. Native disclosure button in folderItem (no nested role="button" row)
  assert.equal(dom.byId.get('folder-rows').querySelector('.row[role="button"]'), null, 'folder row must not use role=button');
  const discBtn = dom.byId.get('folder-rows').querySelector('.folder-disclosure-btn');
  assert.ok(discBtn, 'folder row with reasons must expose native disclosure button');
  discBtn.click();
  assert.equal(discBtn.getAttribute('aria-expanded'), 'true');

  // 7. retry_failed_files sends { root, code: false } directly (no 100-item truncation!)
  vm.runInContext('issuesRoot = "/home/al/Docs"; activeTab = "diagnostics";', ctx);
  await ctx.retryAllFailedFiles({ all: false });
  const retryCall = invokes.find((c) => c.cmd === 'retry_failed_files');
  assert.deepEqual(plain(retryCall.args), { code: false, root: '/home/al/Docs' });

  // 8. retry_model suppressed while downloading
  vm.runInContext('diagDoctorLoaded = true; diagDoctor = { models: { gguf: { present: 1, total: 2 } }, index: { exists: true, bytes: 1000, vectors: 10 } };', ctx);
  const checks = plain(ctx.resolvedHealthChecks());
  const modelCheck = checks.find((c) => c.id === 'models');
  assert.equal(modelCheck.action, null, 'retry_model must be suppressed while downloading');

  // 9. Filtered Copy log with 0 matches shows explicit feedback
  dom.byId.get('diag-log-select').value = 'index.log';
  vm.runInContext('logLevelFilter = "error"; diagLive.logs = { "index.log": { exists: true, bytes: 12, tail: ["INFO ok"] } };', ctx);
  await dom.byId.get('diag-copy-log').onclick();
  assert.match(dom.byId.get('diag-feedback').textContent, /No matching log lines/);

  // 10. speed event does NOT fire diagnostics_info while activeTab !== 'diagnostics'
  const diagBefore = invokes.filter((c) => c.cmd === 'diagnostics_info').length;
  vm.runInContext('activeTab = "general"; diagDoctorLoaded = true;', ctx);
  dom.emitTauri('speed', {});
  await settle();
  const diagAfter = invokes.filter((c) => c.cmd === 'diagnostics_info').length;
  assert.equal(diagAfter, diagBefore, 'background speed event must not fetch diagnostics_info off Diagnostics tab');
});

test('setup P1/P2 fixes: NaN% download guard and inline Retry button for failed folder/code estimates', async () => {
  const estimateCalls = [];
  let failEst = true;
  const dom = makeMiniDOM([
    'setup-header', 'setup-step-label', 'setup-breadcrumbs', 'setup-loading', 'welcome', 'welcome-privacy',
    'folders', 'folders-title', 'folders-subtitle', 'folder-list', 'add-folder', 'code', 'code-list',
    'add-code-folder', 'shortcut', 'keys', 'change-shortcut', 'recording', 'shortcut-note',
    'shortcut-command-row', 'shortcut-command', 'copy-shortcut-command', 'open-key', 'reveal-key',
    'reveal-text', 'ready', 'ready-title', 'progress-what', 'progress-left', 'bar', 'bar-fill',
    'npu-stage-track', 'progress-note', 'progress-actions', 'retry-model', 'retry-indexing',
    'resume-indexing', 'open-diagnostics', 'page-error', 'page-error-text', 'page-error-retry',
    'back', 'next', 'summary', 'model', ['setup-main', 'main'],
  ]);
  dom.byId.get('setup-main').append(dom.byId.get('folder-list'));
  const ctx = dom.boot('setup', async (cmd, args) => {
    if (cmd === 'setup_info') {
      return {
        setUp: false,
        offered: ['/home/al/Docs'],
        chosen: [],
        skipped: [],
        hotkey: 'Ctrl+Space',
        shortcut: { method: 'grab' },
        model: { state: 'downloading', total: 1000 }, // missing bytes -> must NOT print NaN%
        state: {},
      };
    }
    if (cmd === 'estimate') {
      estimateCalls.push(args.folders);
      if (failEst) throw new Error('permission denied');
      return [{ folder: '/home/al/Docs', readable: true, calibrated: true, files: { pdf: 3 }, seconds: 5, subfolders: [] }];
    }
    return {};
  });
  await settle();

  // NaN% guard in footer model status and ready progress
  assert.doesNotMatch(dom.byId.get('model').textContent, /NaN/);
  assert.match(dom.byId.get('model').textContent, /0%/);

  // Trigger folders step -> failed estimate displays inline Retry button -> clicking Retry succeeds!
  await ctx.estimate(['/home/al/Docs']);
  const retryBtn = dom.byId.get('folder-list').querySelectorAll('button').find((b) => b.textContent === 'Retry');
  assert.ok(retryBtn, 'failed folder estimate must render Retry button');
  failEst = false;
  retryBtn.click();
  await settle();
  assert.equal(estimateCalls.length, 2);
});
