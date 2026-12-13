// Run with node --test shell/tests/*.test.cjs. No browser or model needed.
const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const { test } = require('node:test');
const vm = require('node:vm');

function loadResults({ platform = 'Linux x86_64', homeDir = '/home/al', invokeImpl } = {}) {
  const source = readFileSync(join(__dirname, '../ui/results.js'), 'utf8');
  const invokes = [];
  const clipboardWrites = [];
  const invoke = invokeImpl || (async (command, args) => {
    invokes.push({ command, args });
    return {};
  });
  const context = vm.createContext({
    navigator: {
      platform,
      clipboard: {
        writeText: async (text) => { clipboardWrites.push(text); },
      },
    },
    window: {
      __TAURI__: {
        core: {
          invoke,
          convertFileSrc: (p) => `asset://${p}`,
        },
        path: {
          homeDir: async () => homeDir,
        },
      },
      getSelection: () => ({ toString: () => '' }),
      dispatchEvent: () => {},
    },
    document: { activeElement: null },
    CustomEvent: function CustomEvent(name) { this.type = name; },
    console,
  });
  vm.runInContext(source, context);
  return { ctx: context, invokes, clipboardWrites };
}

test('highlighted: does not corrupt HTML entities when query matches entity tokens', () => {
  const { ctx } = loadResults();
  assert.equal(
    ctx.highlighted("it's error 39", '39'),
    'it&#39;s error <mark>39</mark>',
  );
  assert.equal(
    ctx.highlighted('R&D amp test', 'amp'),
    'R&amp;D <mark>amp</mark> test',
  );
  assert.equal(
    ctx.highlighted('<div title="quot">lt & gt</div>', 'lt gt quot'),
    '&lt;div title=&quot;<mark>quot</mark>&quot;&gt;<mark>lt</mark> &amp; <mark>gt</mark>&lt;/div&gt;',
  );
});

test('highlighted: matches longest words first and escapes regex metacharacters safely', () => {
  const { ctx } = loadResults();
  assert.equal(
    ctx.highlighted('pay payment', 'pay payment'),
    '<mark>pay</mark> <mark>payment</mark>',
  );
  assert.equal(
    ctx.highlighted('use a & b here', '', ['a & b']),
    'use <mark>a &amp; b</mark> here',
  );
  assert.equal(
    ctx.highlighted('call foo(bar)+1', '', ['foo(bar)+1']),
    'call <mark>foo(bar)+1</mark>',
  );
});

test('folderOf: enforces homeFolder path-segment boundary on Linux', () => {
  const { ctx } = loadResults({ platform: 'Linux x86_64' });
  ctx.setHomeFolder('/home/al');
  assert.equal(ctx.folderOf({ kind: 'doc', path: '/home/alice/report.pdf' }), '/home/alice');
  assert.equal(ctx.folderOf({ kind: 'doc', path: '/home/al/report.pdf' }), '~');
  assert.equal(ctx.folderOf({ kind: 'doc', path: '/home/al/Pictures/shot.png' }), '~/Pictures');
  assert.equal(ctx.folderOf({ kind: 'doc', path: '/top.txt' }), '/');
});

test('folderOf: handles Windows case-insensitive homeFolder, mixed slashes, drive root, and code repos', () => {
  const { ctx } = loadResults({ platform: 'Win32' });
  ctx.setHomeFolder('C:\\Users\\Al');
  assert.equal(ctx.folderOf({ kind: 'doc', path: 'C:\\Users\\Alice\\notes.txt' }), 'C:\\Users\\Alice');
  assert.equal(ctx.folderOf({ kind: 'doc', path: 'c:/users/al/Documents/notes.txt' }), '~\\Documents');
  assert.equal(ctx.folderOf({ kind: 'doc', path: 'C:\\root.txt' }), 'C:\\');
  // Code repo matching with mixed slashes, case differences, and prefix boundary
  assert.equal(
    ctx.folderOf({
      kind: 'code',
      path: 'c:/users/al/src/digup/shell/ui/panel.js',
      info: { repo: 'C:\\Users\\Al\\src\\digup' },
    }),
    'digup/shell/ui',
  );
  assert.equal(
    ctx.folderOf({
      kind: 'code',
      path: 'C:\\Users\\Al\\src\\digup\\Cargo.toml',
      info: { repo: 'C:\\Users\\Al\\src\\digup' },
    }),
    'digup',
  );
  assert.equal(
    ctx.folderOf({
      kind: 'code',
      path: 'C:\\Users\\Al\\src\\digup2\\main.rs',
      info: { repo: 'C:\\Users\\Al\\src\\digup' },
    }),
    '~\\src\\digup2',
  );
});

test('dateOf and details: omit missing, zero, negative, or non-finite timestamps instead of Jan 1, 1970', () => {
  const { ctx } = loadResults();
  assert.equal(ctx.dateOf(0), '');
  assert.equal(ctx.dateOf(null), '');
  assert.equal(ctx.dateOf(undefined), '');
  assert.equal(ctx.dateOf(-100), '');
  assert.equal(ctx.dateOf(NaN), '');
  assert.ok(ctx.dateOf(1760000000).length > 4);

  const info = ctx.details({ kind: 'doc', path: '/a/file.txt', modified: 0, size: 2400 });
  assert.equal(info, 'Document · 2 KB');
  assert.ok(!info.includes('1970'));
  assert.ok(!info.includes('Invalid'));
});

test('extensionOf: ignores dots in parent directory names', () => {
  const { ctx } = loadResults();
  assert.equal(ctx.extensionOf('/home/user/v1.2.3/Makefile'), '');
  assert.equal(ctx.extensionOf('C:\\my.folder\\PHOTO.JPG'), 'jpg');
  assert.equal(ctx.extensionOf('/home/user/.gitignore'), '');
});

test('sliceExcerpt: never splits inside «…» markers and leaks raw guillemets', () => {
  const { ctx } = loadResults();
  const excerpt = `${'a'.repeat(595)} «highlightedword» trailing text`;
  const sliced = ctx.sliceExcerpt(excerpt, 600);
  const html = ctx.marked(sliced);
  assert.ok(!html.includes('«'), `leaked opening marker: ${html}`);
  assert.ok(!html.includes('»'), `leaked closing marker: ${html}`);
  assert.ok(html.includes('<b>highlightedword</b>'));

  const hugeToken = `${'a'.repeat(595)} «${'x'.repeat(80)}» end`;
  const slicedHuge = ctx.sliceExcerpt(hugeToken, 600);
  const htmlHuge = ctx.marked(slicedHuge);
  assert.ok(!htmlHuge.includes('«'), `leaked opening marker on long word: ${htmlHuge}`);
});

const plain = (value) => JSON.parse(JSON.stringify(value));
const settle = async () => { for (let i = 0; i < 6; i++) await Promise.resolve(); };

test('rendered: evicts failed promises, keys by modified time, enforces LRU cap, and clears on clearRenders', async () => {
  let calls = 0;
  let shouldFail = true;
  const { ctx } = loadResults({
    invokeImpl: async (_cmd, { request }) => {
      calls += 1;
      if (shouldFail) throw new Error('transient helper error');
      return { image: `/tmp/preview-${calls}-${request.path}` };
    },
  });
  const cacheSize = () => vm.runInContext('renders.size', ctx);

  await assert.rejects(() => ctx.rendered('/img/a.heic', 'image', null, 240, 100), /transient/);
  assert.equal(cacheSize(), 0);

  shouldFail = false;
  const first = await ctx.rendered('/img/a.heic', 'image', null, 240, 100);
  const cached = await ctx.rendered('/img/a.heic', 'image', null, 240, 100);
  assert.equal(first, cached);
  assert.equal(calls, 2);

  // Modified timestamp change busts cache cleanly
  const updated = await ctx.rendered('/img/a.heic', 'image', null, 240, 200);
  assert.notEqual(updated, first);
  assert.equal(calls, 3);

  // Bounded LRU cap (MAX_RENDERS = 300)
  for (let i = 0; i < 310; i++) {
    await ctx.rendered(`/img/${i}.png`, 'image', null, 240, 1);
  }
  assert.equal(cacheSize(), 300);

  ctx.clearRenders();
  assert.equal(cacheSize(), 0);
});

test('copyResult: respects input selection when not navigated and supports setting URIs with feedback', async () => {
  const { ctx, invokes, clipboardWrites } = loadResults();
  let prevented = false;
  const event = { preventDefault() { prevented = true; } };

  // Selected text in search input before navigation -> do NOT hijack Ctrl+C
  ctx.document.activeElement = { selectionStart: 0, selectionEnd: 4 };
  assert.equal(ctx.copyResult(event, { kind: 'doc', path: '/a.pdf' }, false), false);
  assert.equal(prevented, false);

  // After navigation -> copies file and invokes feedback callback
  const notes = [];
  assert.equal(
    ctx.copyResult(event, { kind: 'doc', path: '/a.pdf' }, true, (ok, msg) => notes.push([ok, msg])),
    true,
  );
  assert.equal(prevented, true);
  await settle();
  assert.deepEqual(plain(invokes[0]), { command: 'copy_file', args: { path: '/a.pdf' } });
  assert.deepEqual(notes[0], [true, 'Copied file']);

  // Windows Setting -> copies URI to clipboard
  ctx.document.activeElement = null;
  prevented = false;
  assert.equal(
    ctx.copyResult(event, { kind: 'setting', path: 'ms-settings:display' }, true, (ok, msg) => notes.push([ok, msg])),
    true,
  );
  await settle();
  assert.deepEqual(clipboardWrites, ['ms-settings:display']);
  assert.deepEqual(notes[1], [true, 'Copied URI']);
});
