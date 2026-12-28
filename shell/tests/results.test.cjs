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
  vm.runInContext(readFileSync(join(__dirname, '../ui/format.js'), 'utf8'), context);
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

test('highlighted & passageAround: CJK single-ideograph, unspaced mid-sentence, word-anchored passage, and surrogate safety', () => {
  const { ctx } = loadResults();

  // Single-ideograph CJK in query and in FTS5 `more`
  assert.equal(ctx.highlighted('黒い猫が走った', '猫'), '黒い<mark>猫</mark>が走った');
  assert.equal(ctx.highlighted('黒い猫が走った', '', ['猫']), '黒い<mark>猫</mark>が走った');

  // Unspaced mid-sentence Japanese/Chinese token matches despite preceding letter
  assert.equal(ctx.highlighted('私は東京に住んでいます', '東京'), '私は<mark>東京</mark>に住んでいます');

  // Non-CJK words still respect leading word boundary (cat must NOT match inside education)
  assert.equal(ctx.highlighted('higher education for cat lovers', 'cat'), 'higher education for <mark>cat</mark> lovers');

  // passageAround anchors on true word boundary match, NOT substring "education", and trims leading whitespace after "…"
  const longText = `${'intro '.repeat(60)}education ${'padding '.repeat(45)}the cat sat quietly on the mat`;
  const passage = ctx.passageAround(longText, ['cat']);
  assert.ok(passage.startsWith('…'), 'trimmed passage starts with ellipsis');
  assert.ok(!passage.startsWith('… '), 'no leading whitespace immediately after ellipsis');
  assert.ok(passage.includes('the cat sat quietly'), 'passage centered on actual word match cat');

  // Surrogate pair safety near slice boundaries (emoji = 2 UTF-16 code units)
  const emojiPrefix = 'word '.repeat(50) + '🎉'.repeat(10) + ' targetword ' + 'tail '.repeat(200);
  const sliced = ctx.passageAround(emojiPrefix, ['targetword']);
  for (let i = 0; i < sliced.length; i++) {
    const code = sliced.charCodeAt(i);
    if (code >= 0xD800 && code <= 0xDBFF) {
      const next = sliced.charCodeAt(i + 1);
      assert.ok(next >= 0xDC00 && next <= 0xDFFF, 'no unpaired high surrogate');
      i += 1;
    } else {
      assert.ok(!(code >= 0xDC00 && code <= 0xDFFF), 'no unpaired low surrogate');
    }
  }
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

test('renderOf and iconSvg: safe defaults for missing PDF loc and prototype-pollution kind names', () => {
  const { ctx } = loadResults();
  assert.deepEqual(plain(ctx.renderOf({ kind: 'pdf', segment: 'page', loc: null })), ['pdf', 1]);
  assert.deepEqual(plain(ctx.renderOf({ kind: 'pdf', segment: 'page_image' })), ['pdf', 1]);
  assert.deepEqual(plain(ctx.renderOf({ kind: 'pdf', segment: 'page', loc: 7 })), ['pdf', 7]);
  assert.deepEqual(plain(ctx.renderOf({ kind: 'video', segment: 'frame', loc: null })), ['video', 0.5]);

  // Object.hasOwn guard prevents Object.prototype properties from leaking into SVG HTML.
  assert.equal(ctx.iconSvg('constructor'), ctx.iconSvg('doc'));
  assert.equal(ctx.iconSvg('toString'), ctx.iconSvg('doc'));
  assert.equal(ctx.iconSvg('__proto__'), ctx.iconSvg('doc'));
  assert.ok(ctx.iconSvg('pdf').startsWith('<svg'));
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

test('copyResult & copyText: respects input selection, uses native copy_text for URIs, and falls back to clipboard', async () => {
  const { ctx, invokes } = loadResults();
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

  // Windows Setting -> copies URI via native copy_text command
  ctx.document.activeElement = null;
  prevented = false;
  assert.equal(
    ctx.copyResult(event, { kind: 'setting', path: 'ms-settings:display' }, true, (ok, msg) => notes.push([ok, msg])),
    true,
  );
  await settle();
  assert.deepEqual(plain(invokes[1]), { command: 'copy_text', args: { text: 'ms-settings:display' } });
  assert.deepEqual(notes[1], [true, 'Copied URI']);

  // Fallback to navigator.clipboard.writeText when native copy_text rejects
  const fb = loadResults({
    invokeImpl: async (cmd) => { if (cmd === 'copy_text') throw new Error('unsupported'); return {}; },
  });
  await fb.ctx.copyText('/home/al/doc.pdf');
  assert.deepEqual(fb.clipboardWrites, ['/home/al/doc.pdf']);
});

test('parseQueryOperators & operatorSuggestions (F1): parses structured filters cleanly while preserving normal text', () => {
  const { ctx } = loadResults();
  const roots = ['/home/al/Downloads', '/home/al/My Photos', '/home/al/Documents'];
  const fixedNow = new Date('2026-12-26T12:00:00Z');

  const p1 = plain(ctx.parseQueryOperators('budget ext:pdf,md in:Downloads after:7d sort:newest', roots, fixedNow));
  assert.equal(p1.cleanQuery, 'budget');
  assert.equal(p1.isCode, false);
  assert.equal(p1.hasOperators, true);
  assert.equal(p1.hasNonKindFilter, true);
  assert.deepEqual(p1.filter.ext, ['pdf', 'md']);
  assert.equal(p1.filter.folder, '/home/al/Downloads');
  assert.equal(p1.sort, 'newest');
  assert.equal(p1.filter.modified_after, Math.floor(fixedNow.getTime() / 1000) - 7 * 86400);

  // Quoted folder name with spaces + before date + kind:screenshot
  const p2 = plain(ctx.parseQueryOperators('kind:screenshot in:"My Photos" before:2026-06-01 sunset', roots, fixedNow));
  assert.equal(p2.cleanQuery, 'sunset');
  assert.deepEqual(p2.filter.kinds, ['screenshot']);
  assert.equal(p2.filterKey, 'screenshots');
  assert.equal(p2.filter.folder, '/home/al/My Photos');
  assert.ok(p2.filter.modified_before > 0);

  // Code prefix preserves clean query
  const p3 = plain(ctx.parseQueryOperators('code: ext:rs retry backoff', roots, fixedNow));
  assert.equal(p3.isCode, true);
  assert.equal(p3.cleanQuery, 'retry backoff');
  assert.deepEqual(p3.filter.ext, ['rs']);

  // Unknown colon tokens & URLs stay intact in cleanQuery
  const p4 = plain(ctx.parseQueryOperators('http://example.com error:404 12:30', roots, fixedNow));
  assert.equal(p4.cleanQuery, 'http://example.com error:404 12:30');
  assert.equal(p4.hasOperators, false);

  // Operator autocomplete suggestions
  assert.equal(ctx.operatorSuggestions('zebra in a video', 16, roots, true), null);
  const s1 = plain(ctx.operatorSuggestions('budget in:my', 12, roots, true));
  assert.equal(s1.key, 'in');
  assert.equal(s1.items[0].insert, 'in:"My Photos" ');
  const s2 = plain(ctx.operatorSuggestions('ext:p', 5, roots, true));
  assert.ok(s2.items.some((i) => i.insert === 'ext:pdf '));
});

test('formatSearchTiming & formatPausedCountdown (F1/F7): tabular formatting', () => {
  const { ctx } = loadResults();
  const timing = plain(ctx.formatSearchTiming({ ms: { embed: 12, search: 16 } }));
  assert.equal(timing.label, '28 ms');
  assert.equal(timing.tooltip, '12 ms embed · 16 ms search');

  const now = Date.UTC(2026, 11, 26, 12, 0, 0);
  assert.equal(ctx.formatPausedCountdown(now / 1000 + 24 * 60, now), 'Paused · resumes in 24 min');
  assert.match(ctx.formatPausedCountdown(now / 1000 + 120 * 60, now), /^Paused · resumes at \d{1,2}:\d{2}(\s?[AP]M)?$/i);
});

test('Swift↔JS parity: STOPWORDS, CODE_STOPWORDS, queryWords, highlighted exclusions, and kind:documents', () => {
  const { ctx } = loadResults();
  const roots = ['/home/al/Downloads', '/home/al/Archive', '/home/al/My Photos'];
  const fixedNow = new Date('2026-12-26T12:00:00Z');

  // audio & pdfs are dropped in main search stopwords, but preserved in code mode along with file/image/video/pdf/find/show.
  assert.deepEqual(plain(ctx.queryWords('audio pdfs report')), ['report']);
  assert.deepEqual(plain(ctx.queryWords('find show file image video pdf audio pdfs', false)), []);
  assert.deepEqual(
    plain(ctx.queryWords('find show file image video pdf audio pdfs', true)),
    ['find', 'show', 'file', 'image', 'video', 'pdf', 'audio', 'pdfs'],
  );
  assert.equal(
    ctx.highlighted('find image file', 'find image file', [], true),
    '<mark>find</mark> <mark>image</mark> <mark>file</mark>',
  );
  assert.equal(
    ctx.highlighted('find image file', 'find image file', [], false),
    'find image file',
  );

  // Negated terms and excluded phrases are NEVER highlighted; positive quoted phrase words ARE highlighted.
  assert.deepEqual(plain(ctx.queryWords('budget -draft -"old copy" "exact phrase"')), ['budget', 'exact', 'phrase']);
  assert.equal(
    ctx.highlighted('budget draft old copy exact phrase', 'budget -draft -"old copy" "exact phrase"'),
    '<mark>budget</mark> draft old copy <mark>exact</mark> <mark>phrase</mark>',
  );
  assert.deepEqual(plain(ctx.queryWords('report -ext:pdf -in:Archive --flag')), ['report', 'flag']);
  assert.deepEqual(plain(ctx.queryWords('مسودة -مسودة')), ['مسودة']);

  // kind:documents / kind:document maps to ["doc"] (matching Searcher.swift), not ["pdf", "doc"].
  const docOp = plain(ctx.parseQueryOperators('kind:documents report', roots, fixedNow));
  assert.deepEqual(docOp.filter.kinds, ['doc']);
  assert.equal(docOp.filterKey, null);
  const docSing = plain(ctx.parseQueryOperators('kind:document report', roots, fixedNow));
  assert.deepEqual(docSing.filter.kinds, ['doc']);

  // Negated operators, size filters, phrases, and term exclusions.
  const ex = plain(ctx.parseQueryOperators(
    'budget "out of memory" -draft -"old version" -ext:pdf,tmp -in:"My Photos" -kind:screenshot larger:10mb smaller:100mb',
    roots,
    fixedNow,
  ));
  assert.equal(ex.cleanQuery, 'budget "out of memory" -draft -"old version"');
  assert.equal(ex.hasOperators, true);
  assert.equal(ex.hasNonKindFilter, true);
  assert.deepEqual(ex.filter.excluded_ext, ['pdf', 'tmp']);
  assert.deepEqual(ex.filter.excluded_folders, ['/home/al/My Photos']);
  assert.deepEqual(ex.filter.excluded_kinds, ['screenshot']);
  assert.equal(ex.filter.min_size, 10 * 1024 * 1024);
  assert.equal(ex.filter.max_size, 100 * 1024 * 1024);
  assert.deepEqual(ex.phrases, ['out of memory']);
  assert.deepEqual(ex.excluded_terms, ['draft']);
  assert.deepEqual(ex.excluded_phrases, ['old version']);

  // size:>10mb and range 1mb..5mb
  const szGt = plain(ctx.parseQueryOperators('size:>10mb', roots, fixedNow));
  assert.equal(szGt.filter.min_size, 10 * 1024 * 1024 + 1);
  assert.equal(szGt.hasNonKindFilter, true);
  assert.equal(szGt.hasOperators, true);
  const szRange = plain(ctx.parseQueryOperators('size:1mb..5mb', roots, fixedNow));
  assert.equal(szRange.filter.min_size, 1024 * 1024);
  assert.equal(szRange.filter.max_size, 5 * 1024 * 1024);
  const szTrailDot = plain(ctx.parseQueryOperators('size:10.mb', roots, fixedNow));
  assert.equal(szTrailDot.filter.min_size, 10 * 1024 * 1024);

  // Bare -ext: / -in: / -kind: / larger: all set hasNonKindFilter = true.
  for (const q of ['-ext:pdf', '-in:Archive', '-kind:video', 'larger:5mb', 'smaller:1mb']) {
    const parsed = plain(ctx.parseQueryOperators(q, roots, fixedNow));
    assert.equal(parsed.hasOperators, true, `hasOperators for ${q}`);
    assert.equal(parsed.hasNonKindFilter, true, `hasNonKindFilter for ${q}`);
  }

  // Bare word exclusion / phrase keeps hasOperators/hasNonKindFilter false and leaves cleanQuery intact.
  const exclOnly = plain(ctx.parseQueryOperators('budget -draft', roots, fixedNow));
  assert.equal(exclOnly.hasOperators, false);
  assert.equal(exclOnly.hasNonKindFilter, false);
  assert.deepEqual(exclOnly.excluded_terms, ['draft']);

  // Quoted "ext:pdf" and -"in:Archive" are literal phrases, NOT filter operators.
  const quotedOp = plain(ctx.parseQueryOperators('"ext:pdf" -"in:Archive"', roots, fixedNow));
  assert.equal(quotedOp.hasOperators, false);
  assert.equal(quotedOp.filter.ext, null);
  assert.equal(quotedOp.filter.excluded_folders, null);
  assert.deepEqual(quotedOp.phrases, ['ext:pdf']);
  assert.deepEqual(quotedOp.excluded_phrases, ['in:Archive']);

  // operatorSuggestions supports optional leading - and larger:/smaller:/size:, rejects -after:/-larger:.
  const negExt = plain(ctx.operatorSuggestions('-ext:p', 6, roots, true));
  assert.equal(negExt.key, '-ext');
  assert.ok(negExt.items.some((i) => i.insert === '-ext:pdf '));
  const negKind = plain(ctx.operatorSuggestions('-kind:s', 7, roots, true));
  assert.equal(negKind.key, '-kind');
  assert.ok(negKind.items.some((i) => i.insert === '-kind:screenshot '));
  const negIn = plain(ctx.operatorSuggestions('-in:ar', 6, roots, true));
  assert.equal(negIn.key, '-in');
  assert.ok(negIn.items.some((i) => i.insert === '-in:Archive '));
  assert.equal(ctx.operatorSuggestions('-after:7', 8, roots, true), null);
  assert.equal(ctx.operatorSuggestions('-larger:1', 9, roots, true), null);

  const larger = plain(ctx.operatorSuggestions('larger:1', 8, roots, true));
  assert.equal(larger.key, 'larger');
  assert.ok(larger.items.some((i) => i.insert === 'larger:10mb '));
  const smaller = plain(ctx.operatorSuggestions('smaller:', 8, roots, true));
  assert.equal(smaller.key, 'smaller');
  assert.ok(smaller.items.some((i) => i.insert === 'smaller:1mb '));
  const size = plain(ctx.operatorSuggestions('size:>', 6, roots, true));
  assert.equal(size.key, 'size');
  assert.ok(size.items.some((i) => i.insert === 'size:>10mb '));
});

test('matchedMeaning & duplicate helpers match Results.swift:46 and zero-clutter contract', () => {
  const { ctx } = loadResults();
  assert.equal(ctx.matchedMeaning({ z: 2.1, keyword_rank: 1 }), true);
  assert.equal(ctx.matchedMeaning({ z: 1.5, keyword_rank: null }), true);
  assert.equal(ctx.matchedMeaning({ z: 1.5, keyword_rank: 2 }), false);
  assert.equal(ctx.matchedMeaning({ z: null, keyword_rank: 1 }), false);
  assert.equal(ctx.matchedMeaning({ z: null, keyword_rank: null }), false);

  assert.equal(ctx.duplicateCountOf({}), 0);
  assert.equal(ctx.duplicateCountOf({ duplicate_count: 0 }), 0);
  assert.equal(ctx.duplicateCountOf({ duplicate_count: -2 }), 0);
  assert.equal(ctx.duplicateCountOf({ duplicate_count: 3 }), 3);
  assert.equal(ctx.duplicateBadgeText({ duplicate_count: 0 }), null);
  assert.equal(ctx.duplicateBadgeText({ duplicate_count: 3 }), '+3 similar');
  assert.deepEqual(plain(ctx.duplicatePathsOf({})), []);
  assert.deepEqual(
    plain(ctx.duplicatePathsOf({ duplicate_paths: ['/a.jpg', '', null, '/b.jpg'] })),
    ['/a.jpg', '/b.jpg'],
  );
});
