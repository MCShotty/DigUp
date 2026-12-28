// DigUp's window on Windows and Linux (tried out on the Mac first), for the searches the panel is too small for: kind
// filters with what the query found of each kind, structured filters & sort, semantic Find Similar, the results as a
// grid of pictures (code as a list), a resizable preview pane with PDF scrubber & file details, and a status bar with
// indexing. Before a search it shows the home: pinned files, recent searches, examples, what's indexed, and shortcut.
"use strict";

const TYPING_PAUSE = 120;      // ms after the last keystroke until the search runs (the query was embedded meanwhile)
const PREVIEW_DEBOUNCE = 45;   // ms debounce for uncached heavy preview IPC during rapid arrow navigation
const RECENT_DWELL_MS = 2000;  // ms dwell on non-empty query with hits before recording a recent search
const DEFAULT_PREVIEW_WIDTH = 324;
const MIN_PREVIEW_WIDTH = 260;
const MAX_PREVIEW_WIDTH = 520;
const NARROW_COLLAPSE_WIDTH = 760;
const LIMIT = 120;

const FILTERS = [
  ...(isWindows ? [
    { key: "apps", title: "Apps", kinds: ["app"], icon: "app" },
    { key: "settings", title: "Settings", kinds: ["setting"], icon: "setting" },
  ] : []),
  { key: "screenshots", title: "Screenshots", kinds: ["screenshot"], icon: "screenshot" },
  { key: "images", title: "Images", kinds: ["image"], icon: "image" },
  { key: "documents", title: "Documents", kinds: ["pdf", "doc"], icon: "doc" },
  { key: "video", title: "Video", kinds: ["video"], icon: "video" },
  { key: "audio", title: "Audio", kinds: ["audio"], icon: "audio" },
];
const FILTER_OF_KIND = {
  app: "apps", setting: "settings", screenshot: "screenshots", image: "images",
  pdf: "documents", doc: "documents", video: "video", audio: "audio",
};
const EXAMPLES = [
  ["a screenshot of an error message", "screenshots"], ["receipt", "documents"], ["whiteboard notes", "images"],
  ["someone laughing", "audio"], ["a dog on the beach", "video"], ["slides about the budget", "documents"],
];
const CODE_EXAMPLES = [
  ["retry a request with backoff", "code"], ["where the settings are saved", "code"],
  ["parse command line arguments", "code"], ["keyboard shortcut handler", "code"],
];
/// What the home counts, in this order: "136 screenshots, 104 images, 25 PDFs…"
const KIND_ORDER = ["screenshot", "image", "pdf", "doc", "audio", "video", "code"];
const COUNTED = {
  screenshot: ["screenshot", "screenshots"], image: ["image", "images"], pdf: ["PDF", "PDFs"],
  doc: ["document", "documents"], audio: ["audio file", "audio files"], video: ["video", "videos"],
  code: ["code file", "code files"],
};
const $ = (id) => document.getElementById(id);
const $query = $("query"), $content = $("content"), $side = $("side"), $kinds = $("kinds"), $menu = $("menu");
const $field = $("field"), $syntaxHelp = $("syntax-help"), $filtersBar = $("filters-bar");
const $filterDate = $("filter-date"), $filterFolder = $("filter-folder"), $filterSort = $("filter-sort");
const $clearFilters = $("clear-filters"), $similarBanner = $("similar-banner"), $loadingBar = $("loading-bar");
const $splitter = $("splitter"), $caveat = $("caveat");
if ($menu && !$menu.childElementCount) $menu.hidden = true;

const state = {
  query: "",
  filter: null,         // a FILTERS key, "code", or null for everything
  filters: {            // F1 structured UI filters (merged with inline operators)
    date: "",           // "" | "today" | "7d" | "30d" | "1y"
    folder: "",         // "" | root path
    sort: "relevance",  // "relevance" | "newest" | "oldest" | "largest" | "name"
  },
  similar: null,        // F2: null or { path, title, kind, segmentId, code }
  text: "",             // what was searched (clean query without operators/code:)
  ranked: [],           // the strong results, best first
  weaker: [],           // below half the best one's score: folded
  counts: {},           // strong results of each filter for the query, whatever the filter (the chips' numbers)
  meaning: true,        // the results matched by meaning too (false: words only)
  totalMatches: null,
  lastMs: null,
  warning: null,
  warningDismissed: false,
  hasResults: false,    // the results of the query in the field are in
  loading: false,
  codePhase: null,      // "hint": "code:" alone; "off": no code folders
  selection: null,      // a result's path
  showWeaker: false,
  showsPreview: true,
  previewWidth: DEFAULT_PREVIEW_WIDTH,
  pdfPage: null,        // F3: currently scrubbed page for selected PDF hit
  navigated: false,     // the selection was moved by the arrow keys or a click since the last edit
  generation: 0,
  timer: null,
  composing: false,
  searchError: null,
  actionError: null,
  lastAll: null,        // cached unfiltered reply { key, isUnfiltered, reply }
  info: { folders: [], hotkey: null, copilotKey: false, hasCode: false },
  app: {},              // indexing and the model, from the shell (status.rs)
  indexed: null,        // files indexed of each kind (the home)
  history: { recent: [], pinned: [] },
};
let debugPending = false;
let previewTimer = null;
let bigPreviewTimer = null;
let dwellTimer = null;
let compEndTimer = null;
let pauseCountdownTimer = null;
let justEndedComposition = false;
let copyFeedback = null;
let copyTimer = null;
let chipsHasCode = null;
let optionSeq = 0;
let menuReturnFocus = null;
let bigReturnFocus = null;
let helpReturnFocus = null;
let infoRefreshInFlight = false;
let started = false;
let sawStateEvent = false;
let sawHistoryEvent = false;
let lastCountSig = null;
let indexedSeq = 0;
let currentPreviewText = null;
let narrowAutoHidden = false;
let narrowManualOverride = false;
const fileInfoCache = new Map();

// Dynamic popovers (appended to body so minimal test DOMs work cleanly)
const $suggest = element("div", "suggest");
$suggest.hidden = true;
$suggest.setAttribute("role", "listbox");
$suggest.setAttribute("aria-label", "Search operator suggestions");
document.body.append($suggest);
let suggestState = null;

const $helpPopover = element("div", "help-popover");
$helpPopover.hidden = true;
$helpPopover.tabIndex = -1;
$helpPopover.setAttribute("role", "dialog");
$helpPopover.setAttribute("aria-label", "Search operators and keyboard shortcuts");
document.body.append($helpPopover);

const $warningBanner = element("div", "warning-banner");
$warningBanner.hidden = true;
if ($similarBanner?.parentElement) $similarBanner.parentElement.append($warningBanner);

function setLoading(on) {
  state.loading = Boolean(on);
  if ($loadingBar) $loadingBar.hidden = !state.loading;
  if ($content) $content.setAttribute("aria-busy", String(state.loading));
}

function isPinned(path) {
  return state.history.pinned.some((item) => sameFilePath(item.path, path));
}

function applyHistory(data) {
  if (!data || typeof data !== "object") return;
  const recent = Array.isArray(data.recent) ? data.recent : [];
  const pinned = Array.isArray(data.pinned) ? data.pinned : [];
  state.history = { recent, pinned };
  if (!isSearchActive() && state.info.folders.length) {
    renderContent();
  } else if (state.hasResults) {
    syncPinBadges();
  }
}

function syncPinBadges() {
  for (const item of $content.querySelectorAll("[data-path]")) {
    const pinned = isPinned(item.dataset.path);
    const pic = item.querySelector(".picture");
    if (pic) {
      let badge = pic.querySelector(".pin-badge");
      if (pinned && !badge) {
        badge = element("span", "pin-badge");
        badge.innerHTML = iconSvg("starFilled");
        badge.setAttribute("aria-label", "Pinned");
        pic.append(badge);
      } else if (!pinned && badge) {
        badge.remove();
      }
    } else {
      const head = item.querySelector(".head");
      if (head) {
        let star = head.querySelector(".pin-star");
        if (pinned && !star) {
          star = element("span", "pin-star");
          star.innerHTML = iconSvg("starFilled");
          star.setAttribute("aria-label", "Pinned");
          head.append(star);
        } else if (!pinned && star) {
          star.remove();
        }
      }
    }
  }
  const pinBtn = $side.querySelector("[data-action='pin']");
  const hit = selectedHit();
  if (pinBtn && hit) {
    const pinned = isPinned(hit.path);
    pinBtn.classList.toggle("pinned", pinned);
    pinBtn.setAttribute("aria-pressed", String(pinned));
    pinBtn.innerHTML = iconSvg(pinned ? "starFilled" : "star");
    pinBtn.title = `${pinned ? "Unpin" : "Pin"} (${MOD}D)`;
    pinBtn.setAttribute("aria-label", pinned ? "Unpin file" : "Pin file");
  }
}

function collapseQuerySelection() {
  if (typeof $query.setSelectionRange === "function" && $query.selectionStart != null
      && $query.selectionStart !== $query.selectionEnd) {
    const end = $query.value.length;
    $query.setSelectionRange(end, end);
  }
}

// MARK: Searching

function parsedCurrentQuery() {
  return parseQueryOperators(state.query, state.info.folders);
}

function isCode() {
  if (state.similar) return Boolean(state.similar.code);
  return state.filter === "code" || parsedCurrentQuery().isCode;
}

function effectiveFilter() {
  return isCode() ? "code" : state.filter;
}

function hasUiFilters() {
  return Boolean(state.filters.date || state.filters.folder || (state.filters.sort && state.filters.sort !== "relevance"));
}

function hasAnyActiveFilters() {
  const parsed = parsedCurrentQuery();
  return Boolean(state.filter || hasUiFilters() || parsed.hasOperators);
}

function isSearchActive() {
  if (state.similar) return true;
  if (state.query.trim()) return true;
  return Boolean(state.filters.date || state.filters.folder);
}

function mergedFilterParams(parsed) {
  const kindsFromChip = (() => {
    if (isCode()) return null;
    const f = FILTERS.find((item) => item.key === state.filter);
    return f ? f.kinds : null;
  })();
  const kinds = kindsFromChip || (!isCode() ? parsed.filter.kinds : null);
  const excluded_kinds = !isCode() ? (parsed.filter.excluded_kinds || null) : null;
  const ext = parsed.filter.ext || null;
  const excluded_ext = parsed.filter.excluded_ext || null;
  const folder = parsed.filter.folder || state.filters.folder || null;
  const excluded_folders = parsed.filter.excluded_folders || null;
  const uiAfter = state.filters.date ? parseDateOperatorValue(state.filters.date) : null;
  const modified_after = parsed.filter.modified_after != null ? parsed.filter.modified_after : uiAfter;
  const modified_before = parsed.filter.modified_before != null ? parsed.filter.modified_before : null;
  const min_size = parsed.filter.min_size != null ? parsed.filter.min_size : null;
  const max_size = parsed.filter.max_size != null ? parsed.filter.max_size : null;
  const sort = parsed.sort || (state.filters.sort && state.filters.sort !== "relevance" ? state.filters.sort : null);
  const filterSig = JSON.stringify({
    excluded_kinds, ext, excluded_ext, folder, excluded_folders, modified_after, modified_before, min_size, max_size, sort,
  });
  return {
    kinds, excluded_kinds, ext, excluded_ext, folder, excluded_folders,
    modified_after, modified_before, min_size, max_size, sort, filterSig,
  };
}

function applyOptionalParams(req, params, includeKinds = true) {
  if (includeKinds && params.kinds && params.kinds.length) req.kinds = params.kinds;
  if (params.excluded_kinds && params.excluded_kinds.length) req.excluded_kinds = params.excluded_kinds;
  if (params.ext && params.ext.length) req.ext = params.ext;
  if (params.excluded_ext && params.excluded_ext.length) req.excluded_ext = params.excluded_ext;
  if (params.folder) req.folder = params.folder;
  if (params.excluded_folders && params.excluded_folders.length) req.excluded_folders = params.excluded_folders;
  if (params.modified_after != null) req.modified_after = params.modified_after;
  if (params.modified_before != null) req.modified_before = params.modified_before;
  if (params.min_size != null) req.min_size = params.min_size;
  if (params.max_size != null) req.max_size = params.max_size;
  if (params.sort) req.sort = params.sort;
  return req;
}

function cancelDwellRecord() {
  clearTimeout(dwellTimer);
  dwellTimer = null;
}

function recordRecentNow() {
  cancelDwellRecord();
  const q = state.query.trim();
  if (!q || state.similar) return;
  invoke("record_recent_search", { query: q, filter: state.filter, code: isCode() }).catch(() => {});
}

function scheduleDwellRecord() {
  cancelDwellRecord();
  const q = state.query.trim();
  if (!q || state.similar || (!state.ranked.length && !state.weaker.length)) return;
  const snapshot = { query: q, filter: state.filter, code: isCode() };
  dwellTimer = setTimeout(() => {
    dwellTimer = null;
    if (state.query.trim() === snapshot.query && state.hasResults && !state.similar
        && (state.ranked.length || state.weaker.length)) {
      invoke("record_recent_search", snapshot).catch(() => {});
    }
  }, RECENT_DWELL_MS);
}

/// The query, similar target, or filters changed: after a short pause in typing, runs the search.
/// Uses single-RPC `counts_by_kind` when returned by the backend (falling back to a separate unfiltered RPC only for
/// legacy backends that omit `counts_by_kind`), and reuses cached unfiltered `state.lastAll` when returning to All.
function run({ immediate = false, fromFilter = false } = {}) {
  if (state.composing) return;
  const generation = ++state.generation;
  clearTimeout(state.timer);
  cancelDwellRecord();
  state.navigated = false;
  state.searchError = null;
  state.actionError = null;
  state.warning = null;
  state.warningDismissed = false;
  state.pdfPage = null;

  const typed = state.query.trim();
  const parsed = parsedCurrentQuery();
  const code = isCode();
  const text = parsed.cleanQuery;
  const params = mergedFilterParams(parsed);
  const filterBrowse = !text && !state.similar && Boolean(
    params.ext || params.excluded_ext || params.excluded_kinds || params.folder || params.excluded_folders
    || params.modified_after != null || params.modified_before != null
    || params.min_size != null || params.max_size != null
    || (!code && parsed.filter.kinds),
  );
  state.codePhase = null;

  if (!state.similar && (!isSearchActive() || (code && (!state.info.hasCode || (!text && !filterBrowse))))) {
    setLoading(false);
    Object.assign(state, {
      ranked: [], weaker: [], counts: {}, hasResults: false, selection: null, lastAll: null,
      totalMatches: null, lastMs: null,
    });
    if (typed) state.codePhase = state.info.hasCode ? "hint" : "off";
    render();
    return;
  }

  const chipFilter = !code ? FILTERS.find((item) => item.key === state.filter) : null;
  const cacheKey = JSON.stringify({
    similar: state.similar ? `${state.similar.path}|${state.similar.segmentId ?? ""}|${state.similar.code}` : null,
    text, code, filterSig: params.filterSig,
  });
  const canReuseAll = Boolean(
    fromFilter && state.lastAll && state.lastAll.key === cacheKey && state.lastAll.isUnfiltered
    && (state.lastAll.reply.meaning || filterBrowse || Boolean(state.similar)),
  );

  if (!canReuseAll && !state.similar && text) {
    ask({ op: "embed_ahead", q: text, code }).catch(() => {});
  }

  setLoading(true);
  renderBar();
  if (!state.hasResults) renderContent();

  const applyCounts = (countsSource, shown, shownStrong, chipKey) => {
    const counts = {};
    if (code) {
      counts.code = shownStrong;
      return counts;
    }
    const rawMap = shown?.counts_by_kind || countsSource?.counts_by_kind;
    if (rawMap && typeof rawMap === "object") {
      for (const [kind, n] of Object.entries(rawMap)) {
        const key = FILTER_OF_KIND[kind];
        if (key) counts[key] = (counts[key] || 0) + Number(n || 0);
      }
    } else if (countsSource) {
      const allHits = countsSource.hits || [];
      const allStrong = Math.min(countsSource.strong ?? allHits.length, allHits.length);
      for (const hit of allHits.slice(0, allStrong)) {
        const key = FILTER_OF_KIND[hit.kind];
        if (key) counts[key] = (counts[key] || 0) + 1;
      }
    }
    if (chipKey && (!rawMap || (counts[chipKey] || 0) < shownStrong)) counts[chipKey] = shownStrong;
    return counts;
  };

  const execute = async () => {
    try {
      let all = null, shown = null, isUnfilteredCache = false;
      if (state.similar) {
        const simReq = applyOptionalParams({
          op: "similar",
          path: state.similar.path,
          segment_id: state.similar.segmentId ?? undefined,
          code: Boolean(state.similar.code),
          limit: LIMIT,
        }, params, true);
        if (chipFilter && !code) {
          shown = await ask(simReq);
          if (shown.counts_by_kind) {
            all = shown;
          } else if (canReuseAll) {
            all = state.lastAll.reply;
            isUnfilteredCache = true;
          } else {
            all = await ask(applyOptionalParams({
              op: "similar", path: state.similar.path, segment_id: state.similar.segmentId ?? undefined,
              code: Boolean(state.similar.code), limit: LIMIT,
            }, params, false));
            isUnfilteredCache = true;
          }
        } else if (canReuseAll) {
          all = state.lastAll.reply;
          shown = all;
          isUnfilteredCache = true;
        } else {
          all = await ask(simReq);
          shown = all;
          isUnfilteredCache = !params.kinds;
        }
      } else if (chipFilter && !code) {
        if (canReuseAll) {
          all = state.lastAll.reply;
          isUnfilteredCache = true;
          shown = await ask(applyOptionalParams({
            op: "search", q: text, code, meaning: Boolean(text), limit: LIMIT,
          }, params, true));
        } else {
          // Single-RPC first: modern search-service returns `counts_by_kind` on filtered requests!
          shown = await ask(applyOptionalParams({
            op: "search", q: text, code, meaning: Boolean(text), limit: LIMIT,
          }, params, true));
          if (shown.counts_by_kind) {
            all = shown;
          } else {
            // Legacy fallback when backend does not emit `counts_by_kind`.
            all = await ask(applyOptionalParams({
              op: "search", q: text, code, meaning: Boolean(text), limit: LIMIT,
            }, params, false));
            isUnfilteredCache = true;
          }
        }
      } else if (canReuseAll && !params.kinds) {
        // Returning from a kind chip back to "All": reuse cached unfiltered reply immediately (0 RPCs!).
        all = state.lastAll.reply;
        shown = all;
        isUnfilteredCache = true;
      } else {
        all = await ask(applyOptionalParams({
          op: "search", q: text, code, meaning: Boolean(text), limit: LIMIT,
        }, params, true));
        shown = all;
        isUnfilteredCache = !params.kinds;
      }

      if (generation !== state.generation) return;
      setLoading(false);
      const shownHits = shown.hits || [];
      const shownStrong = Math.min(shown.strong ?? shownHits.length, shownHits.length);
      const counts = applyCounts(all, shown, shownStrong, chipFilter && !code ? chipFilter.key : null);
      if (isUnfilteredCache) {
        state.lastAll = { key: cacheKey, isUnfiltered: true, reply: all };
      } else if (state.lastAll?.key !== cacheKey) {
        state.lastAll = null;
      }
      if (state.similar && shown.source) {
        state.similar = {
          ...state.similar,
          path: shown.source.path || state.similar.path,
          kind: shown.source.kind || state.similar.kind,
          title: state.similar.title || nameOf(shown.source.path || state.similar.path),
        };
      }
      Object.assign(state, {
        counts,
        text,
        meaning: shown.meaning !== false,
        totalMatches: shown.total_matches ?? null,
        lastMs: formatSearchTiming(shown),
        warning: shown.warning || null,
        hasResults: true,
        showWeaker: false,
        ranked: shownHits.slice(0, shownStrong),
        weaker: shownHits.slice(shownStrong),
      });
      if (!rows().some((hit) => hit.path === state.selection)) state.selection = rows()[0]?.path ?? null;
      render();
      scheduleDwellRecord();
      if (debugPending) report();
    } catch (error) {
      if (generation !== state.generation) return;
      setLoading(false);
      // Clear stale results from an earlier query so error banner + Retry CTA always surface clearly.
      Object.assign(state, {
        searchError: humanizeError(error, "Search did not respond. Click Retry search to try again."),
        ranked: [],
        weaker: [],
        hasResults: false,
        selection: null,
        totalMatches: null,
        lastMs: null,
      });
      renderContent();
      renderSide();
      renderStatus();
    }
  };

  if (immediate) execute();
  else state.timer = setTimeout(execute, TYPING_PAUSE);
}

function stripInlineOperators(raw, keysToStrip) {
  const targets = new Set(keysToStrip.map((k) => k.toLowerCase()));
  const kept = [];
  for (const tok of splitQueryTokens(raw)) {
    const t = tok.text;
    if (!t.startsWith('"') && !t.startsWith('-"')) {
      const colon = t.indexOf(":");
      if (colon > 0) {
        const rawKey = t.slice(0, colon).toLowerCase();
        if (targets.has(rawKey)) continue;
      }
    }
    kept.push(t);
  }
  return kept.join(" ").trim();
}

function setQuery(text, { immediate = false } = {}) {
  $query.value = text;
  queryChanged(null, { immediate });
}

function queryChanged(event, { immediate = false } = {}) {
  if (state.composing || event?.isComposing) return;
  // compositionend already submitted this value; ignore its trailing input event.
  if (event?.type === "input" && $query.value === state.query) return;
  closeBig({ restoreFocus: false });
  if (state.similar && $query.value.trim()) state.similar = null;
  state.query = $query.value;
  $("clear").hidden = !state.query;
  updateSuggestions();
  run({ immediate });
}

function setFilter(key) {
  state.composing = false;
  if (state.similar && Boolean(state.similar.code) !== (key === "code") && key === "code") {
    state.similar = null;
  }
  if (key === effectiveFilter()) return;
  const wasCode = isCode();
  state.filter = key;
  // Strip conflicting inline kind:/type: (and code: when leaving code) operators so UI chips stay in sync.
  const toStrip = key !== "code" ? ["kind", "type", "code"] : ["kind", "type"];
  const stripped = stripInlineOperators(state.query, toStrip);
  if (stripped !== state.query.trim()) {
    $query.value = stripped;
    state.query = stripped;
    $("clear").hidden = !state.query;
  }
  run({ immediate: true, fromFilter: !wasCode && key !== "code" });
}

function clearKindFilter({ rerun = true } = {}) {
  state.filter = null;
  const stripped = stripInlineOperators(state.query, ["kind", "type", "code"]);
  if (stripped !== state.query.trim()) {
    $query.value = stripped;
    state.query = stripped;
    $("clear").hidden = !state.query;
  }
  if (rerun) run({ immediate: true, fromFilter: true });
}

function clearAllFilters({ rerun = true } = {}) {
  state.filter = null;
  state.filters = { date: "", folder: "", sort: "relevance" };
  if ($filterDate) $filterDate.value = "";
  if ($filterFolder) $filterFolder.value = "";
  if ($filterSort) $filterSort.value = "relevance";
  const parsed = parsedCurrentQuery();
  if (parsed.hasOperators) {
    $query.value = (parsed.isCode ? "code: " : "") + parsed.cleanQuery;
    state.query = $query.value;
    $("clear").hidden = !state.query;
  }
  if (rerun) run({ immediate: true });
}

function startSimilar(target) {
  if (!target?.path) return;
  closeBig({ restoreFocus: false });
  closeSuggest();
  closeHelp();
  state.composing = false;
  state.similar = {
    path: target.path,
    title: target.title || nameOf(target.path),
    kind: target.kind || "doc",
    segmentId: target.segmentId ?? target.segment_id ?? null,
    code: Boolean(target.code ?? (target.kind === "code")),
  };
  if (state.similar.code) state.filter = "code";
  else if (state.filter === "code") state.filter = null;
  $query.value = "";
  state.query = "";
  $("clear").hidden = true;
  state.lastAll = null;
  run({ immediate: true });
}

function clearSimilar() {
  if (!state.similar) return;
  state.similar = null;
  state.lastAll = null;
  if (state.filter === "code" && !state.info.hasCode) state.filter = null;
  run({ immediate: true });
  $query.focus();
}

/// Every result shown, in order: the strong ones, then the weaker ones once they're unfolded.
function rows() {
  return [...state.ranked, ...(state.showWeaker ? state.weaker : [])];
}

function selectedHit() {
  const shown = rows();
  return shown.find((hit) => hit.path === state.selection) ?? shown[0] ?? null;
}

// MARK: Operator Autocomplete & ? Syntax Help (F1)

function updateSuggestions() {
  const cursor = $query.selectionStart ?? $query.value.length;
  const next = operatorSuggestions($query.value, cursor, state.info.folders, state.info.hasCode);
  if (!next) {
    closeSuggest();
    return;
  }
  suggestState = { ...next, active: 0 };
  renderSuggest();
}

function closeSuggest() {
  suggestState = null;
  $suggest.hidden = true;
  $suggest.replaceChildren();
}

function renderSuggest() {
  if (!suggestState || !suggestState.items.length) {
    closeSuggest();
    return;
  }
  $suggest.replaceChildren();
  suggestState.items.forEach((item, idx) => {
    const btn = element("button", "suggest-item" + (idx === suggestState.active ? " active" : ""));
    btn.type = "button";
    btn.setAttribute("role", "option");
    btn.setAttribute("aria-selected", String(idx === suggestState.active));
    btn.append(element("span", "op-label", item.label), element("span", "op-detail", item.detail));
    btn.onmousedown = (e) => e.preventDefault();
    btn.onclick = () => applySuggest(idx);
    $suggest.append(btn);
  });
  const rect = ($field || $query).getBoundingClientRect();
  $suggest.style.left = `${Math.max(12, Math.round(rect.left + 28))}px`;
  $suggest.style.top = `${Math.round(rect.bottom + 4)}px`;
  $suggest.hidden = false;
}

function applySuggest(index) {
  if (!suggestState) return;
  const item = suggestState.items[index ?? suggestState.active];
  if (!item) return;
  const val = $query.value;
  const nextVal = val.slice(0, suggestState.start) + item.insert + val.slice(suggestState.end);
  const nextPos = suggestState.start + item.insert.length;
  closeSuggest();
  $query.value = nextVal;
  if (typeof $query.setSelectionRange === "function") $query.setSelectionRange(nextPos, nextPos);
  state.query = "";
  queryChanged(null, { immediate: true });
  $query.focus();
}

function toggleHelp() {
  if (!$helpPopover.hidden) {
    closeHelp({ restoreFocus: true });
    return;
  }
  closeSuggest();
  hideMenu(false);
  helpReturnFocus = document.activeElement;
  $helpPopover.replaceChildren();
  const head = element("div", "help-popover-head");
  const opsTitle = element("h4", "", "Search operators");
  opsTitle.id = "help-popover-title";
  $helpPopover.setAttribute("aria-labelledby", opsTitle.id);
  const closeBtn = element("button", "help-popover-close");
  closeBtn.type = "button";
  closeBtn.innerHTML = iconSvg("close");
  closeBtn.title = "Close (Esc)";
  closeBtn.setAttribute("aria-label", "Close help");
  closeBtn.onmousedown = (e) => e.preventDefault();
  closeBtn.onclick = () => closeHelp({ restoreFocus: true });
  head.append(opsTitle, closeBtn);
  const opsGrid = element("div", "help-grid");
  const ops = [
    ["ext:pdf", "Filter by file extension (or ext:pdf,md)"],
    ["in:Downloads", "Limit to a folder (quote spaces)"],
    ["after:7d", "Modified after today, 7d, 30d, 1y, YYYY-MM-DD"],
    ["before:2026-01-01", "Modified before a date"],
    ["kind:screenshot", "Match screenshot, image, pdf, doc, video, audio"],
    ['"exact phrase"', "Match exact adjacent words"],
    ["-word -ext:pdf", "Exclude a term, phrase, or filter (-in:, -kind:)"],
    ["size:>10mb", "Filter by size (larger:10mb, smaller:1mb)"],
    ["sort:newest", "Sort by relevance, newest, oldest, largest, name"],
    ["code: backoff", "Search indexed code repositories"],
  ];
  for (const [syntax, desc] of ops) {
    opsGrid.append(element("code", "", syntax), element("span", "", desc));
  }
  const keysTitle = element("h4", "", "Keyboard shortcuts");
  const keysGrid = element("div", "help-grid");
  const keys = [
    ["Space", "Open large preview"],
    [`${MOD}1-8`, "Switch file kind filter"],
    [`${MOD}\\`, "Toggle preview pane"],
    [`${MOD}D`, "Pin or unpin selected file"],
    [`${MOD_SHIFT}S`, "Find similar files"],
    [`${MOD_SHIFT}C`, "Copy full file path"],
    ["[ / ]", "Previous or next PDF page"],
    [`${MOD}${ENTER_KEY}`, `Show in ${FILE_MANAGER}`],
  ];
  for (const [k, desc] of keys) {
    keysGrid.append(element("code", "", k), element("span", "", desc));
  }
  $helpPopover.append(head, opsGrid, keysTitle, keysGrid);
  const anchor = ($syntaxHelp || $field || $query).getBoundingClientRect();
  $helpPopover.style.left = "0px";
  $helpPopover.style.top = "0px";
  $helpPopover.hidden = false;
  const popRect = $helpPopover.getBoundingClientRect();
  $helpPopover.style.left = `${Math.max(12, Math.min(anchor.right - popRect.width, innerWidth - popRect.width - 12))}px`;
  $helpPopover.style.top = `${Math.round(anchor.bottom + 6)}px`;
  if ($syntaxHelp) $syntaxHelp.setAttribute("aria-expanded", "true");
  closeBtn.focus();
}

function closeHelp({ restoreFocus = false } = {}) {
  if ($helpPopover.hidden) return;
  const hadFocus = document.activeElement === $helpPopover || $helpPopover.contains(document.activeElement);
  $helpPopover.hidden = true;
  if ($syntaxHelp) $syntaxHelp.setAttribute("aria-expanded", "false");
  if (restoreFocus || hadFocus) {
    const target = helpReturnFocus?.isConnected && helpReturnFocus !== document.body
      ? helpReturnFocus
      : ($syntaxHelp || $query);
    target?.focus();
  }
  helpReturnFocus = null;
}

// MARK: Drawing

function render() {
  renderBar();
  renderContent();
  renderSide();
  renderStatus();
}

function buildKindChips() {
  $kinds.replaceChildren();
  $kinds.append(makeChip("all", "All", null, () => setFilter(null), 1));
  FILTERS.forEach((filter, index) => {
    $kinds.append(makeChip(
      filter.key,
      filter.title,
      filter.icon,
      () => setFilter(effectiveFilter() === filter.key ? null : filter.key),
      index + 2,
    ));
  });
  if (state.info.hasCode) {
    $kinds.append(element("span", "divider"));
    $kinds.append(makeChip(
      "code",
      "Code",
      "code",
      () => setFilter(isCode() ? null : "code"),
      FILTERS.length + 2,
    ));
  }
  chipsHasCode = Boolean(state.info.hasCode);
}

function makeChip(key, title, icon, action, number) {
  const button = element("button", "chip");
  button.type = "button";
  button.dataset.filterKey = key;
  if (icon) button.insertAdjacentHTML("beforeend", iconSvg(icon));
  button.append(title);
  button.title = `${title} (${MOD}${number})`;
  button.setAttribute("aria-pressed", "false");
  button.onclick = action;
  return button;
}

function syncChip(button, selected, count) {
  button.classList.toggle("selected", selected);
  button.setAttribute("aria-pressed", String(selected));
  let num = button.querySelector(".number");
  if (count != null && isSearchActive()) {
    if (!num) {
      num = element("span", "number");
      button.append(num);
    }
    num.textContent = count.toLocaleString();
  } else if (num) {
    num.remove();
  }
}

function syncFolderFilterOptions() {
  if (!$filterFolder) return;
  const folders = Array.isArray(state.info.folders) ? state.info.folders : [];
  const sig = JSON.stringify(folders);
  if ($filterFolder.dataset.foldersSig === sig) return;
  $filterFolder.dataset.foldersSig = sig;
  const prev = state.filters.folder;
  $filterFolder.replaceChildren();
  const allOpt = element("option", "", "All folders");
  allOpt.value = "";
  $filterFolder.append(allOpt);
  for (const folder of folders) {
    const opt = element("option", "", nameOf(folder) || folder);
    opt.value = folder;
    opt.title = folder;
    $filterFolder.append(opt);
  }
  if (prev && folders.includes(prev)) {
    $filterFolder.value = prev;
  } else if (prev) {
    state.filters.folder = "";
    $filterFolder.value = "";
  }
}

function renderFilterBar() {
  if (!$filtersBar) return;
  syncFolderFilterOptions();
  const parsed = parsedCurrentQuery();
  if ($filterDate) {
    $filterDate.value = state.filters.date;
    $filterDate.classList.toggle("active", Boolean(state.filters.date || parsed.filter.modified_after != null || parsed.filter.modified_before != null));
  }
  if ($filterFolder) {
    $filterFolder.value = state.filters.folder;
    $filterFolder.classList.toggle("active", Boolean(state.filters.folder || parsed.filter.folder));
  }
  if ($filterSort) {
    $filterSort.value = state.filters.sort;
    $filterSort.classList.toggle("active", Boolean((state.filters.sort && state.filters.sort !== "relevance") || (parsed.sort && parsed.sort !== "relevance")));
  }
  if ($clearFilters) {
    $clearFilters.hidden = !hasAnyActiveFilters();
  }
}

function renderSimilarBanner() {
  if (!$similarBanner) return;
  if (!state.similar) {
    $similarBanner.hidden = true;
    $similarBanner.replaceChildren();
    return;
  }
  $similarBanner.replaceChildren();
  const icon = element("span", "similar-icon");
  icon.innerHTML = iconSvg(state.similar.kind || "similar");
  const label = element("span", "similar-label");
  label.append("Similar to ", element("strong", "", state.similar.title || nameOf(state.similar.path)));
  label.title = state.similar.path;
  const dismiss = element("button");
  dismiss.type = "button";
  dismiss.innerHTML = iconSvg("close");
  dismiss.append("Back to search");
  dismiss.setAttribute("aria-label", "Exit similar files search");
  dismiss.onmousedown = (e) => e.preventDefault();
  dismiss.onclick = clearSimilar;
  $similarBanner.append(icon, label, dismiss);
  $similarBanner.hidden = false;
}

function renderWarningBanner() {
  const showActionError = Boolean(state.actionError);
  const showWarn = showActionError || Boolean(state.warning && !state.warningDismissed && state.hasResults);
  $warningBanner.hidden = !showWarn;
  $warningBanner.classList.toggle("is-error", showActionError);
  $warningBanner.setAttribute("role", showActionError ? "alert" : "status");
  if (!showWarn) return;
  $warningBanner.replaceChildren();
  $warningBanner.append(element("span", "warning-text", showActionError ? state.actionError : state.warning));
  const dismiss = element("button");
  dismiss.type = "button";
  dismiss.innerHTML = iconSvg("close");
  dismiss.setAttribute("aria-label", showActionError ? "Dismiss error" : "Dismiss warning");
  dismiss.onmousedown = (e) => e.preventDefault();
  dismiss.onclick = () => {
    if (showActionError) state.actionError = null;
    else state.warningDismissed = true;
    renderWarningBanner();
  };
  $warningBanner.append(dismiss);
}

function renderBar() {
  const code = isCode();
  $("glass").innerHTML = code ? iconSvg("code") : iconSvg("search");
  $query.placeholder = state.filter === "code" ? "Search code by behavior or symbol name"
    : state.info.hasCode ? "Search files, ext:pdf, after:7d, or code: query"
    : "Search files, screenshots, or type ext:pdf, after:7d";
  if (chipsHasCode !== Boolean(state.info.hasCode) || !$kinds.childElementCount) buildKindChips();
  for (const button of $kinds.querySelectorAll(".chip")) {
    const key = button.dataset.filterKey;
    if (key === "all") {
      syncChip(button, state.filter === null && !code, null);
    } else if (key === "code") {
      syncChip(button, code, code ? state.counts.code : null);
    } else {
      const selected = state.filter === key && !code;
      syncChip(button, selected, code ? null : state.counts[key]);
    }
  }
  renderFilterBar();
  renderSimilarBanner();
  renderWarningBanner();
}

function searchSkeleton() {
  if (isCode()) {
    const list = element("div", "code-list skeleton-code-list");
    list.setAttribute("role", "status");
    list.setAttribute("aria-label", "Searching");
    const widths = [
      ["36%", "78%", "58%"],
      ["44%", "68%", "52%"],
      ["32%", "82%", "64%"],
      ["40%", "72%", "48%"],
      ["38%", "76%", "60%"],
      ["34%", "70%", "54%"],
    ];
    for (const [wTitle, wLine1, wLine2] of widths) {
      const rowSk = element("div", "skeleton-row");
      const iconSk = element("div", "skeleton skeleton-code-icon");
      const linesSk = element("div", "skeleton-code-lines");
      const titleSk = element("div", "skeleton skeleton-code-title");
      titleSk.style.width = wTitle;
      const line1Sk = element("div", "skeleton skeleton-code-line");
      line1Sk.style.width = wLine1;
      const line2Sk = element("div", "skeleton skeleton-code-line");
      line2Sk.style.width = wLine2;
      linesSk.append(titleSk, line1Sk, line2Sk);
      rowSk.append(iconSk, linesSk);
      list.append(rowSk);
    }
    return list;
  }
  const box = element("div", "grid skeleton-grid");
  box.setAttribute("role", "status");
  box.setAttribute("aria-label", "Searching");
  const widths = [
    ["72%", "48%"],
    ["64%", "56%"],
    ["78%", "44%"],
    ["58%", "52%"],
    ["70%", "42%"],
    ["62%", "50%"],
    ["74%", "46%"],
    ["66%", "54%"],
  ];
  for (const [wName, wFolder] of widths) {
    const card = element("div", "skeleton-card");
    const thumb = element("div", "skeleton skeleton-card-thumb");
    const nameSk = element("div", "skeleton skeleton-card-name");
    nameSk.style.width = wName;
    const folderSk = element("div", "skeleton skeleton-card-folder");
    folderSk.style.width = wFolder;
    card.append(thumb, nameSk, folderSk);
    box.append(card);
  }
  return box;
}

function renderContent() {
  thumbnails.disconnect();
  $content.replaceChildren();
  $content.scrollTop = 0;
  optionSeq = 0;
  let hasList = false;
  if (!isSearchActive()) {
    $content.append(state.info.folders.length ? home() : chooseFolders());
  } else if (state.codePhase) {
    $content.append(codeHintOrOff());
  } else if (state.searchError && !state.hasResults) {
    $content.append(searchError());
  } else if (!state.hasResults) {
    $content.append(searchSkeleton());
  } else if (!state.ranked.length && !state.weaker.length) {
    $content.append(nothingFound());
  } else if (isCode()) {
    $content.append(codeList());
    hasList = true;
  } else {
    $content.append(grid());
    hasList = true;
  }
  $query.setAttribute("aria-expanded", String(hasList));
  if (hasList) {
    $query.setAttribute("aria-controls", "results-list");
  } else {
    $query.removeAttribute("aria-controls");
  }
  syncActiveDescendant();
}

function syncActiveDescendant() {
  const active = $content.querySelector(".selected[data-path]");
  if (active?.id) $query.setAttribute("aria-activedescendant", active.id);
  else $query.removeAttribute("aria-activedescendant");
}

function grid() {
  const wrap = element("div", "results-wrap");
  wrap.id = "results-list";
  wrap.setAttribute("role", "listbox");
  wrap.setAttribute("aria-label", "Search results");
  const primary = cells(state.ranked, "grid");
  primary.setAttribute("role", "group");
  primary.setAttribute("aria-label", "Best matches");
  wrap.append(primary);
  if (state.weaker.length) {
    const toggleWrap = element("div", "weaker-toggle-wrap");
    toggleWrap.setAttribute("role", "presentation");
    const slot = element("div", "weaker-slot");
    slot.setAttribute("role", "presentation");
    toggleWrap.append(weakerToggle(slot, false));
    wrap.append(toggleWrap, slot);
    if (state.showWeaker) {
      const weakerBox = cells(state.weaker, "grid weaker-results");
      weakerBox.id = "weaker-list";
      weakerBox.setAttribute("role", "group");
      weakerBox.setAttribute("aria-label", "Weaker matches");
      slot.append(weakerBox);
    }
  }
  return wrap;
}

function cells(hits, className) {
  const box = element("div", className);
  for (const hit of hits) box.append(cell(hit));
  return box;
}

/// A result in the grid: its picture in a fixed box (a picture's own shape never sizes the cell), what kind it is,
/// the page or moment that matched, its name and folder.
function cell(hit) {
  const selected = hit.path === state.selection;
  const item = element("div", "cell" + (selected ? " selected" : ""));
  item.id = `win-opt-${optionSeq++}`;
  item.dataset.path = hit.path;
  item.setAttribute("role", "option");
  item.setAttribute("aria-selected", String(selected));
  const place = placeOf(hit);
  const dupText = duplicateBadgeText(hit);
  item.setAttribute(
    "aria-label",
    `${KIND_TITLE[hit.kind] || "File"}, ${titleOf(hit)}, ${reasonOf(hit)}${dupText ? `, ${dupText}` : ""}`,
  );
  if (hit.kind === "app" && hit.info?.icon) item.dataset.thumb = hit.info.icon;
  const picture = element("div", "picture");
  picture.append(cellPicture(hit));
  // Only draw a corner kind badge over rendered thumbnails/text cards — not over standalone icon tiles.
  if (hit.kind !== "image" && hit.kind !== "screenshot"
      && hit.kind !== "app" && hit.kind !== "setting" && hit.kind !== "audio") {
    const badge = element("span", "kind-badge");
    badge.setAttribute("aria-hidden", "true");
    badge.innerHTML = iconSvg(hit.kind);
    picture.append(badge);
  }
  if (isPinned(hit.path)) {
    const pin = element("span", "pin-badge");
    pin.innerHTML = iconSvg("starFilled");
    pin.setAttribute("aria-label", "Pinned");
    picture.append(pin);
  }
  if (place || dupText) {
    const bar = element("div", "cell-badges");
    if (dupText) {
      const dupCount = duplicateCountOf(hit);
      const dup = element("span", "dup-badge on-image", dupText);
      dup.title = `${dupCount} similar ${dupCount === 1 ? "file" : "files"} folded`;
      bar.append(dup);
    }
    if (place) bar.append(element("span", "place on-image", place));
    picture.append(bar);
  }
  const name = element("div", "name");
  const nameBdi = document.createElement("bdi");
  nameBdi.dir = "auto";
  nameBdi.textContent = titleOf(hit);
  name.append(nameBdi);
  item.append(picture, name, folderLine(folderOf(hit)));
  wire(item, hit);
  return item;
}

/// The picture of a cell: the photo or screenshot, the frame or page that matched (from the helper, once the cell
/// scrolls into view), a document's passage in small print, or the kind's icon.
function cellPicture(hit) {
  if (hit.kind === "app" && hit.info?.icon) {
    const image = element("img", "app-icon is-loading");
    image.alt = "";
    image.decoding = "async";
    image.onload = () => image.classList.remove("is-loading");
    image.onerror = () => image.replaceWith(bigIcon("app", true));
    image.src = fileURL(hit.info.icon);
    return image;
  }
  if (hit.kind === "audio") return bigIcon("audio");
  const what = renderOf(hit);
  if (what) {
    const image = element("img", (hit.kind === "pdf" ? "page " : "") + "is-loading");
    image.alt = "";
    image.decoding = "async";
    image.onload = () => image.classList.remove("is-loading");
    image.dataset.render = JSON.stringify([
      ...what,
      Math.round(240 * (window.devicePixelRatio || 1)),
      hit.modified ?? "",
      hit.kind,
    ]);
    image.onerror = () => { if (image.isConnected) image.replaceWith(bigIcon(hit.kind, true)); };
    thumbnails.observe(image);
    return image;
  }
  if (hit.kind === "doc" && hit.excerpt) {
    const card = element("div", "text-card");
    card.dir = "auto";
    card.innerHTML = marked(sliceExcerpt(hit.excerpt, 600));
    return card;
  }
  return bigIcon(hit.kind, true);
}

function bigIcon(kind, quiet) {
  const icon = element("div", "big-icon" + (quiet ? " quiet" : ""));
  icon.innerHTML = iconSvg(kind);
  return icon;
}

/// Pictures are asked of the helper as their cells come into view: a search can show a hundred of them.
const thumbnails = new IntersectionObserver((entries) => {
  for (const entry of entries) {
    if (!entry.isIntersecting) continue;
    const image = entry.target;
    thumbnails.unobserve(image);
    const [kind, loc, pixels, modified, hitKind] = JSON.parse(image.dataset.render);
    const host = image.closest("[data-path]");
    if (!host) continue;
    const path = host.dataset.path;
    rendered(path, kind, loc, pixels, modified)
      .then((file) => {
        if (!image.isConnected) return;
        image.src = fileURL(file);
        host.dataset.thumb = file;   // the picture under the pointer when it's dragged out
      })
      .catch(() => { if (image.isConnected) image.replaceWith(bigIcon(hitKind || kind, true)); });
  }
}, { root: $content, rootMargin: "300px" });

function folderLine(text, tag = "div") {
  const line = element(tag, "folder");
  if (tag === "button") line.type = "button";
  const inner = document.createElement("bdi");
  inner.textContent = text;
  line.append(inner);
  line.title = text;
  return line;
}

function weakerToggle(slot, isCodeView) {
  const count = state.weaker.length;
  const toggle = element("button", "weaker-toggle" + (state.showWeaker ? " open" : ""));
  toggle.type = "button";
  toggle.setAttribute("aria-expanded", String(state.showWeaker));
  const label = () => {
    toggle.innerHTML = iconSvg("chevron");
    toggle.append(state.showWeaker ? "Weaker matches" : `${count} weaker ${count === 1 ? "match" : "matches"}`);
  };
  label();
  toggle.onmousedown = (event) => event.preventDefault();
  toggle.onclick = () => {
    state.showWeaker = !state.showWeaker;
    toggle.classList.toggle("open", state.showWeaker);
    toggle.setAttribute("aria-expanded", String(state.showWeaker));
    label();
    slot.replaceChildren();
    if (state.showWeaker) {
      const weakerBox = element("div", isCodeView ? "code-list weaker-results" : "grid weaker-results");
      weakerBox.id = "weaker-list";
      weakerBox.setAttribute("role", "group");
      weakerBox.setAttribute("aria-label", isCodeView ? "Weaker code matches" : "Weaker matches");
      if (isCodeView) {
        for (const hit of state.weaker) weakerBox.append(codeRow(hit, true));
      } else {
        for (const hit of state.weaker) weakerBox.append(cell(hit));
      }
      slot.append(weakerBox);
      // If there were no strong hits, auto-select the first unfolded weaker hit so preview & arrows work immediately.
      if (state.selection == null && state.weaker.length) {
        select(state.weaker[0].path);
        return;
      }
    } else if (!rows().some((hit) => hit.path === state.selection)) {
      select(rows()[0]?.path ?? null);
      return;
    }
    syncActiveDescendant();
  };
  return toggle;
}

/// Code results, one under another: the file, where in its repo, the lines that matched.
function codeList() {
  const wrap = element("div", "results-wrap");
  wrap.id = "results-list";
  wrap.setAttribute("role", "listbox");
  wrap.setAttribute("aria-label", "Code search results");
  const box = element("div", "code-list");
  box.setAttribute("role", "group");
  box.setAttribute("aria-label", "Best code matches");
  for (const hit of state.ranked) box.append(codeRow(hit));
  wrap.append(box);
  if (state.weaker.length) {
    const toggleWrap = element("div", "weaker-toggle-wrap");
    toggleWrap.setAttribute("role", "presentation");
    const slot = element("div", "weaker-slot");
    slot.setAttribute("role", "presentation");
    toggleWrap.append(weakerToggle(slot, true));
    wrap.append(toggleWrap, slot);
    if (state.showWeaker) {
      const weakerBox = element("div", "code-list weaker-results");
      weakerBox.id = "weaker-list";
      weakerBox.setAttribute("role", "group");
      weakerBox.setAttribute("aria-label", "Weaker code matches");
      for (const hit of state.weaker) weakerBox.append(codeRow(hit, true));
      slot.append(weakerBox);
    }
  }
  return wrap;
}

function codeRow(hit, weaker) {
  const selected = hit.path === state.selection;
  const item = element("div", "row" + (selected ? " selected" : "") + (weaker ? " weaker-results" : ""));
  item.id = `win-opt-${optionSeq++}`;
  item.dataset.path = hit.path;
  item.setAttribute("role", "option");
  item.setAttribute("aria-selected", String(selected));
  const place = placeOf(hit);
  const dupText = duplicateBadgeText(hit);
  item.setAttribute(
    "aria-label",
    `Code, ${nameOf(hit.path)}, ${span(hit) || reasonOf(hit)}${dupText ? `, ${dupText}` : ""}`,
  );
  const icon = element("div", "icon");
  icon.innerHTML = iconSvg("code");
  const text = element("div", "text");
  const head = element("div", "head");
  const title = element("span", "title");
  const titleBdi = document.createElement("bdi");
  titleBdi.dir = "auto";
  titleBdi.textContent = nameOf(hit.path);
  title.append(titleBdi);
  head.append(title);
  if (isPinned(hit.path)) {
    const star = element("span", "pin-star");
    star.innerHTML = iconSvg("starFilled");
    star.setAttribute("aria-label", "Pinned");
    head.append(star);
  }
  if (place) head.append(element("span", "place", place));
  if (dupText) {
    const dupCount = duplicateCountOf(hit);
    const dup = element("span", "dup-badge", dupText);
    dup.title = `${dupCount} similar ${dupCount === 1 ? "file" : "files"} folded`;
    head.append(dup);
  }
  head.append(folderLine(folderOf(hit), "span"));
  text.append(head);
  if (hit.excerpt) {
    const lines = element("div", "lines");
    lines.innerHTML = marked(hit.excerpt);
    text.append(lines);
  }
  item.append(icon, text);
  wire(item, hit);
  return item;
}

/// A result's clicks: one selects it, two open it, the other button offers what to do with the file.
function wire(item, hit) {
  const isSetting = hit.kind === "setting";
  // Dragged out of the window, the file goes along (to a file manager, a mail, a chat). On Linux, WebKit's own drag with
  // the file's address: GTK starts it from the press, as Wayland wants (a drag started later is refused).
  if (isLinux && !isSetting) {
    item.draggable = true;
    item.ondragstart = (event) => {
      const address = "file://" + hit.path.split("/").map(encodeURIComponent).join("/");
      event.dataTransfer.setData("text/uri-list", address);
      event.dataTransfer.setData("text/plain", hit.path);
      event.dataTransfer.effectAllowed = "copy";
    };
  }
  // Elsewhere: pressed and moved a little, the system's drag (which needs the button down).
  item.onmousedown = (event) => {
    if (event.button !== 0 || isLinux) return;
    event.preventDefault();
    if (isSetting) return;
    const [x, y] = [event.clientX, event.clientY];
    const done = () => {
      window.removeEventListener("mousemove", moved);
      window.removeEventListener("mouseup", done);
      window.removeEventListener("blur", done);
    };
    const moved = (move) => {
      if ((move.buttons & 1) === 0) {
        done();
        return;
      }
      if (Math.hypot(move.clientX - x, move.clientY - y) < 6) return;
      done();
      invoke("drag_out", { path: hit.path, icon: item.dataset.thumb || null }).catch(() => {});
    };
    window.addEventListener("mousemove", moved);
    window.addEventListener("mouseup", done);
    window.addEventListener("blur", done);
  };
  item.onclick = () => select(hit.path);
  item.ondblclick = () => open(hit);
  item.oncontextmenu = (event) => {
    event.preventDefault();
    select(hit.path);
    const pinned = isPinned(hit.path);
    const items = isSetting
      ? [
          [openLabelOf(hit), () => open(hit)],
          null,
          ["Copy URI", () => copyText(hit.path)
            .then(() => flashCopyFeedback(true, "Copied URI"), (err) => flashCopyFeedback(false, String(err)))],
        ]
      : [
          [openLabelOf(hit), () => open(hit)],
          [`Show in ${FILE_MANAGER}`, () => reveal(hit), `${MOD}${ENTER_KEY}`],
          ...(hit.kind !== "app" ? [["Find similar", () => startSimilar(hit), `${MOD_SHIFT}S`]] : []),
          [pinned ? "Unpin file" : "Pin file", () => togglePin(hit), `${MOD}D`],
          null,
          ["Copy file", () => invoke("copy_file", { path: hit.path })
            .then(() => flashCopyFeedback(true, "Copied file"), (err) => flashCopyFeedback(false, String(err))), `${MOD}C`],
          ["Copy path", () => copyText(hit.path)
            .then(() => flashCopyFeedback(true, "Copied path"), (err) => flashCopyFeedback(false, String(err))), `${MOD_SHIFT}C`],
        ];
    showMenu(event.clientX, event.clientY, items, $query);
  };
}

function select(path, { debouncePreview = false } = {}) {
  if (state.selection !== path) state.pdfPage = null;
  state.selection = path;
  state.navigated = true;
  collapseQuerySelection();
  let active = null;
  for (const item of $content.querySelectorAll("[data-path]")) {
    const picked = item.dataset.path === path;
    item.classList.toggle("selected", picked);
    item.setAttribute("aria-selected", String(picked));
    if (picked) active = item;
  }
  syncActiveDescendant();
  active?.scrollIntoView({ block: "nearest" });
  if ($big.hidden) {
    renderSide({ debounceHeavy: debouncePreview });
  } else {
    renderBig({ debounceHeavy: debouncePreview });
  }
}

/// Section-aware grid & list navigation: handles partial last row of strong results -> weaker grid cleanly,
/// and never exits navigated mode on ArrowLeft at index 0.
function moveGrid(direction) {
  const shown = rows();
  if (!shown.length) return;
  const cols = isCode() ? 1 : columns();
  const strongLen = state.ranked.length;
  const weakerLen = state.showWeaker ? state.weaker.length : 0;
  const index = shown.findIndex((hit) => hit.path === state.selection);

  if (direction === "left" || direction === "right") {
    const delta = direction === "right" ? 1 : -1;
    const base = index < 0 ? (delta > 0 ? -1 : 0) : index;
    const nextIdx = Math.max(0, Math.min(shown.length - 1, base + delta));
    select(shown[nextIdx].path, { debouncePreview: true });
    return;
  }

  // Vertical movement ("up" / "down")
  if (direction === "up") {
    if (index < 0) {
      state.navigated = false;
      return;
    }
    if (index < strongLen) {
      if (index < cols) {
        // Top row of strong section: return to typing mode cleanly.
        state.navigated = false;
        return;
      }
      select(shown[index - cols].path, { debouncePreview: true });
      return;
    }
    // Inside weaker section
    const wIdx = index - strongLen;
    if (wIdx >= cols) {
      select(shown[strongLen + wIdx - cols].path, { debouncePreview: true });
      return;
    }
    if (strongLen === 0) {
      state.navigated = false;
      return;
    }
    // Jump from Weaker row 0 back into Strong's last row at matching column (clamped).
    const col = wIdx % cols;
    const lastStrongRowStart = Math.floor((strongLen - 1) / cols) * cols;
    const target = Math.min(strongLen - 1, lastStrongRowStart + col);
    select(shown[target].path, { debouncePreview: true });
    return;
  }

  // direction === "down"
  if (index < 0) {
    select(shown[0].path, { debouncePreview: true });
    return;
  }
  if (index < strongLen) {
    const col = index % cols;
    const rowIdx = Math.floor(index / cols);
    const lastStrongRow = Math.floor((strongLen - 1) / cols);
    if (rowIdx < lastStrongRow) {
      const target = Math.min(strongLen - 1, (rowIdx + 1) * cols + col);
      select(shown[target].path, { debouncePreview: true });
      return;
    }
    // On last row of Strong -> jump into Weaker row 0 at same col (clamped) if unfolded.
    if (weakerLen > 0) {
      const target = strongLen + Math.min(weakerLen - 1, col);
      select(shown[target].path, { debouncePreview: true });
    } else {
      select(shown[strongLen - 1].path, { debouncePreview: true });
    }
    return;
  }
  // Inside weaker section
  const wIdx = index - strongLen;
  const nextW = Math.min(weakerLen - 1, wIdx + cols);
  select(shown[strongLen + nextW].path, { debouncePreview: true });
}

/// Backward-compatible numeric move(step).
function move(step) {
  if (step === 1) return moveGrid("right");
  if (step === -1) return moveGrid("left");
  return moveGrid(step > 0 ? "down" : "up");
}

/// The grid's columns right now (↑ ↓ move by a row); a list has one.
function columns() {
  const gridEl = $content.querySelector(".grid");
  if (!gridEl) return 1;
  const raw = String(getComputedStyle(gridEl).gridTemplateColumns || "").trim();
  if (!raw || raw === "none") return 1;
  return raw.split(/\s+/).filter(Boolean).length || 1;
}

function open(hit, overrides = null) {
  if (!hit) return;
  recordRecentNow();
  if (hit.kind === "video" || hit.kind === "audio") {
    stopPlaying();
    stopBigMedia();
  }
  const effective = overrides ?? (hit.kind === "pdf" && state.pdfPage != null ? { page: state.pdfPage } : null);
  openResult(hit, effective).catch(failed);
}

function reveal(hit) {
  if (hit && hit.kind !== "setting") invoke("reveal", { path: hit.path }).catch(failed);
}

function togglePin(hit) {
  if (!hit || hit.kind === "setting") return;
  invoke("toggle_pin_file", {
    path: hit.path,
    kind: hit.kind || "doc",
    title: titleOf(hit),
    segmentId: hit.segment_id ?? hit.segmentId ?? null,
    loc: hit.loc ?? null,
  })
    .then((res) => {
      if (res?.history) applyHistory(res.history);
    })
    .catch((err) => flashCopyFeedback(false, humanizeError(err, "Could not update pin.")));
}

function failed(error) {
  state.actionError = humanizeError(error, "That action could not be completed. Try again.");
  renderWarningBanner();
  renderStatus();
}

function flashCopyFeedback(ok, text) {
  clearTimeout(copyTimer);
  copyFeedback = { ok, text };
  renderStatus();
  copyTimer = setTimeout(() => {
    copyFeedback = null;
    renderStatus();
  }, 1800);
}

// MARK: What shows instead of results

/// Nothing typed yet: Pinned files, Recent searches, examples (adapted to Code/Files), what's indexed, and shortcut.
function home() {
  const hasHistory = state.history.pinned.length > 0 || state.history.recent.length > 0;
  const box = element("div", "center home" + (hasHistory ? " home-with-history" : ""));
  const codeMode = isCode();

  if (!hasHistory) box.append(brandMark());
  box.append(element("h1", "", codeMode ? "Search code" : "Search files"));

  // Pinned files strip (div wrapper avoids nested interactive buttons when missing pin shows inline Unpin)
  if (state.history.pinned.length > 0) {
    const sec = element("section", "home-section");
    const head = element("div", "home-section-head");
    head.append(element("span", "home-section-title", "Pinned files"));
    sec.append(head);
    const strip = element("div", "pinned-strip");
    for (const pin of state.history.pinned) {
      const missing = pin.exists === false;
      const card = element("div", "pinned-card" + (missing ? " missing" : ""));
      const openBtn = element("button", "pinned-card-open");
      openBtn.type = "button";
      openBtn.title = missing ? `${pin.path} (File not found)` : pin.path;
      const pIcon = element("span", "p-icon");
      pIcon.innerHTML = iconSvg(pin.kind || "doc");
      const pText = element("div", "p-text");
      const pName = element("div", "p-name", pin.title || nameOf(pin.path));
      const pSub = element("div", "p-sub");
      if (missing) {
        pSub.append(element("span", "missing-badge", "Missing"));
      } else {
        pSub.textContent = folderOf({ path: pin.path, kind: pin.kind || "doc" });
      }
      pText.append(pName, pSub);
      openBtn.append(pIcon, pText);
      const pinHit = { path: pin.path, kind: pin.kind || "doc", title: pin.title, segment_id: pin.segmentId, loc: pin.loc };
      openBtn.onmousedown = (e) => e.preventDefault();
      openBtn.onclick = () => {
        if (missing) {
          flashCopyFeedback(false, "File no longer exists");
          return;
        }
        open(pinHit);
      };
      card.append(openBtn);
      if (missing) {
        const unpinBtn = element("button", "pinned-unpin");
        unpinBtn.type = "button";
        unpinBtn.innerHTML = iconSvg("close");
        unpinBtn.title = "Unpin missing file";
        unpinBtn.setAttribute("aria-label", `Unpin missing file ${pin.title || nameOf(pin.path)}`);
        unpinBtn.onmousedown = (e) => e.preventDefault();
        unpinBtn.onclick = (event) => {
          event.stopPropagation();
          togglePin(pinHit);
        };
        card.append(unpinBtn);
      }
      card.oncontextmenu = (event) => {
        event.preventDefault();
        showMenu(event.clientX, event.clientY, [
          [openLabelOf(pinHit), () => open(pinHit), null, !missing],
          [`Show in ${FILE_MANAGER}`, () => reveal(pinHit), null, !missing],
          ...(pinHit.kind !== "app" && !missing ? [["Find similar", () => startSimilar(pinHit)]] : []),
          null,
          ["Unpin file", () => togglePin(pinHit)],
        ], $query);
      };
      strip.append(card);
    }
    sec.append(strip);
    box.append(sec);
  }

  // Recent searches chips
  if (state.history.recent.length > 0) {
    const sec = element("section", "home-section");
    const head = element("div", "home-section-head");
    head.append(element("span", "home-section-title", "Recent searches"));
    const clearAll = element("button", "section-clear", "Clear history");
    clearAll.type = "button";
    clearAll.onmousedown = (e) => e.preventDefault();
    clearAll.onclick = () => {
      invoke("remove_recent_search", { query: null })
        .then(applyHistory)
        .catch(() => {});
    };
    head.append(clearAll);
    sec.append(head);
    const list = element("div", "recent-list");
    for (const rec of state.history.recent) {
      const chip = element("div", "recent-chip");
      const go = element("button", "recent-go");
      go.type = "button";
      go.innerHTML = iconSvg("clock");
      go.append(element("span", "", rec.query));
      if (rec.code) go.append(element("span", "recent-tag", "code"));
      else if (rec.filter) go.append(element("span", "recent-tag", rec.filter));
      go.onmousedown = (e) => e.preventDefault();
      go.onclick = () => {
        state.filter = rec.code ? "code" : (rec.filter || null);
        setQuery(rec.query, { immediate: true });
      };
      const rm = element("button", "recent-remove");
      rm.type = "button";
      rm.innerHTML = iconSvg("close");
      rm.title = "Remove recent search";
      rm.setAttribute("aria-label", `Remove "${rec.query}"`);
      rm.onmousedown = (e) => e.preventDefault();
      rm.onclick = () => {
        invoke("remove_recent_search", {
          query: rec.query,
          filter: rec.filter ?? null,
          code: Boolean(rec.code),
        })
          .then(applyHistory)
          .catch(() => {});
      };
      chip.append(go, rm);
      list.append(chip);
    }
    sec.append(list);
    box.append(sec);
  }

  // Examples (adapted to Code mode when Code chip is active, compacted when history exists)
  const examples = element("div", "examples" + (hasHistory ? " examples-compact" : ""));
  const baseExamples = codeMode
    ? CODE_EXAMPLES
    : [...EXAMPLES, ...(state.info.hasCode ? [["code: where the settings are saved", "code"]] : [])];
  const shownExamples = hasHistory ? baseExamples.slice(0, 4) : baseExamples;
  for (const [text, kind] of shownExamples) {
    const example = element("button", "example");
    example.type = "button";
    const iconName = FILTERS.find((filter) => filter.key === kind)?.icon ?? kind;
    example.innerHTML = iconSvg(iconName);
    example.append(text);
    example.title = `Search for ${text}`;
    example.onmousedown = (event) => event.preventDefault();
    example.onclick = () => {
      // Reset any conflicting filter so clicking an example always matches its intended kind.
      if (kind === "code") {
        state.filter = state.info.hasCode ? "code" : null;
      } else if (state.filter && state.filter !== kind) {
        state.filter = null;
      }
      state.filters = { date: "", folder: "", sort: "relevance" };
      if ($filterDate) $filterDate.value = "";
      if ($filterFolder) $filterFolder.value = "";
      if ($filterSort) $filterSort.value = "relevance";
      setQuery(text, { immediate: true });
    };
    examples.append(example);
  }
  box.append(examples, about());
  box.onmousedown = (event) => { if (!event.target.closest("button")) event.preventDefault(); };
  box.onclick = (event) => { if (!event.target.closest("button")) $query.focus(); };
  return box;
}

/// What's in the index ("136 screenshots, 104 images in Pictures and Documents") and the shortcut.
function about() {
  const box = element("div", "about");
  const kinds = state.indexed && KIND_ORDER.filter((kind) => state.indexed[kind] > 0);
  if (kinds?.length) {
    const line = element("div", "line");
    const counts = element("div", "kind-counts");
    for (const kind of kinds) {
      const item = element("span");
      item.innerHTML = iconSvg(kind);
      item.append(state.indexed[kind].toLocaleString());
      counts.append(item);
    }
    counts.title = kinds.map((kind) => counted(kind, state.indexed[kind])).join(", ");
    line.append(counts, element("span", "", `in ${folderNames()}`));
    box.append(line);
  } else if (state.app.searchable > 0) {
    box.append(element("div", "line", `${state.app.searchable.toLocaleString()} files to search in ${folderNames()}`));
  }
  if (state.info.hotkey) {
    const line = element("div", "line");
    const caps = element("span", "keycaps");
    for (const key of keysOf(state.info.hotkey)) caps.append(element("span", "keycap", key));
    if (state.info.copilotKey) {
      line.append(caps, element("span", "", "or"), element("span", "keycap", "Copilot"),
                  element("span", "", "opens DigUp from any app"));
    } else {
      line.append(caps, element("span", "", "opens DigUp from any app"));
    }
    box.append(line);
  }
  return box;
}

/// "1 screenshot", "25 PDFs", "6 audio files"
function counted(kind, count) {
  const [one, many] = COUNTED[kind] || ["file", "files"];
  return `${count.toLocaleString()} ${count === 1 ? one : many}`;
}

/// "Pictures, Documents and Videos", or "5 folders".
function folderNames() {
  const names = state.info.folders.map((folder) => folder.split(/[\\/]/).filter(Boolean).pop() || folder);
  return names.length <= 3 ? new Intl.ListFormat("en", { type: "conjunction" }).format(names) : `${names.length} folders`;
}

/// "Ctrl+Shift+Space", "Ctrl++", or "⇧⌘Space" as keycaps.
function keysOf(hotkey) {
  return splitHotkey(hotkey);
}

function brandMark() {
  const mark = element("div", "mark");
  const icon = element("img");
  icon.src = "icon.png";
  icon.alt = "";
  mark.append(icon);
  return mark;
}

function chooseFolders() {
  const button = element("button", "button primary", "Choose folders");
  button.type = "button";
  button.onclick = () => invoke("choose_folders").catch(failed);
  return centered(brandMark(), element("h2", "", "Choose folders to search"),
                  element("p", "", "DigUp only indexes folders you select."), button);
}

function searchError() {
  const icon = element("div", "danger-icon");
  icon.innerHTML = iconSvg("warning");
  const retry = element("button", "button primary", "Retry search");
  retry.type = "button";
  retry.onmousedown = (e) => e.preventDefault();
  retry.onclick = () => {
    run({ immediate: true });
    $query.focus();
  };
  return centered(icon, element("h3", "", "Search failed"),
                  element("p", "error-detail", state.searchError || "Search did not respond. Click Retry search to try again."), retry);
}

function nothingFound() {
  const icon = element("div", "quiet-icon");
  icon.innerHTML = isCode() ? iconSvg("code") : iconSvg("search");
  const label = state.similar
    ? `No similar files for "${state.similar.title || nameOf(state.similar.path)}"`
    : state.query.trim()
      ? `No matches for "${state.query.trim()}"`
      : "No files match these filters";
  const otherKindMatches = Object.entries(state.counts).some(([k, n]) => k !== state.filter && n > 0);
  const children = [
    icon,
    element("h3", "", label),
    element("p", "", otherKindMatches
      ? "Other file kinds matched your query. Show all results to see them."
      : isCode()
        ? "Try describing what the code does or a symbol name."
        : "Try different words or describe what is in the file."),
  ];
  if (hasAnyActiveFilters()) {
    const clearBtn = element("button", "button primary", otherKindMatches ? "Show all results" : "Clear filters");
    clearBtn.type = "button";
    clearBtn.onmousedown = (e) => e.preventDefault();
    clearBtn.onclick = () => (otherKindMatches ? clearKindFilter() : clearAllFilters());
    children.push(clearBtn);
  } else if (state.app.searchable === 0 && !state.app.busy) {
    const settingsBtn = element("button", "button", "Open settings");
    settingsBtn.type = "button";
    settingsBtn.onclick = () => invoke("open_settings").catch(failed);
    children.push(settingsBtn);
  }
  return centered(...children);
}

/// "code:" with nothing after it (what to type), or without code folders (what code search is).
function codeHintOrOff() {
  const icon = element("div", "brand-icon");
  icon.innerHTML = iconSvg("code");
  if (state.codePhase === "off") {
    const actionsEl = element("div", "actions");
    const choose = element("button", "primary", "Choose code folders");
    choose.type = "button";
    choose.onclick = () => invoke("choose_code_folders").catch(failed);
    actionsEl.append(choose);
    return centered(icon, element("h3", "", "Code search is off"),
                    element("p", "", "Choose folders to index code separately from your regular files."), actionsEl);
  }
  return centered(icon, element("h3", "", "Search code"),
                  element("p", "", "Describe what the code does or type a symbol name."));
}

function centered(...children) {
  const box = element("div", "center");
  box.append(...children);
  return box;
}

// MARK: The preview pane (F3: Resizable, PDF Scrubber, Quick Actions, File Details Disclosure)

let playing = null;   // the audio of the selected result, while it plays

function scheduleHeavy(debounce, fn, forBig = false) {
  if (!debounce) {
    fn();
    return;
  }
  if (forBig) {
    clearTimeout(bigPreviewTimer);
    bigPreviewTimer = setTimeout(() => {
      bigPreviewTimer = null;
      fn();
    }, PREVIEW_DEBOUNCE);
    return;
  }
  previewTimer = setTimeout(() => {
    previewTimer = null;
    fn();
  }, PREVIEW_DEBOUNCE);
}

function maxPreviewWidth() {
  const vw = typeof window !== "undefined" && Number.isFinite(window.innerWidth) && window.innerWidth > 0
    ? window.innerWidth : 1024;
  return Math.max(MIN_PREVIEW_WIDTH, Math.min(MAX_PREVIEW_WIDTH, vw - 360));
}

function clampPreviewWidth(px) {
  const maxW = maxPreviewWidth();
  const num = Number(px);
  if (!Number.isFinite(num)) return Math.min(DEFAULT_PREVIEW_WIDTH, maxW);
  return Math.round(Math.max(MIN_PREVIEW_WIDTH, Math.min(maxW, num)));
}

function applyPreviewWidth(px) {
  state.previewWidth = clampPreviewWidth(px);
  if (document.documentElement?.style?.setProperty) {
    document.documentElement.style.setProperty("--side-width", `${state.previewWidth}px`);
  }
}

function saveWindowPrefs() {
  invoke("set_window_prefs", {
    showsPreview: state.showsPreview,
    previewWidth: state.previewWidth,
  }).catch(() => {});
}

function activePdfPage(hit) {
  if (!hit || hit.kind !== "pdf") return 1;
  return state.pdfPage ?? Math.max(1, Math.trunc(hit.loc ?? 1));
}

function pdfTotalPages(hit) {
  const cached = fileInfoCache.get(`${hit?.path}|${hit?.modified ?? ""}`);
  const n = Number(hit?.info?.pages || cached?.info?.pages || 0);
  return Number.isFinite(n) && n > 0 ? Math.trunc(n) : 0;
}

function stepPdfPage(delta) {
  const hit = selectedHit();
  if (!hit || hit.kind !== "pdf") return false;
  const total = pdfTotalPages(hit);
  const cur = activePdfPage(hit);
  const next = total > 0 ? Math.max(1, Math.min(total, cur + delta)) : Math.max(1, cur + delta);
  if (next === cur) return true;
  state.pdfPage = next;
  if (!$big.hidden) renderBig();
  else renderSide();
  return true;
}

function makePdfScrubber(hit) {
  const page = activePdfPage(hit);
  const total = pdfTotalPages(hit);
  if (total === 1) return null;
  const bar = element("div", "pdf-scrubber");
  const prev = element("button");
  prev.type = "button";
  prev.innerHTML = iconSvg("chevronLeft");
  prev.title = "Previous page ([)";
  prev.setAttribute("aria-label", "Previous page");
  prev.disabled = page <= 1;
  prev.onmousedown = (e) => e.preventDefault();
  prev.onclick = () => stepPdfPage(-1);
  const label = element("span", "page-label", total > 0 ? `p. ${page} / ${total}` : `p. ${page}`);
  const next = element("button");
  next.type = "button";
  next.innerHTML = iconSvg("chevronRight");
  next.title = "Next page (])";
  next.setAttribute("aria-label", "Next page");
  next.disabled = total > 0 && page >= total;
  next.onmousedown = (e) => e.preventDefault();
  next.onclick = () => stepPdfPage(1);
  bar.append(prev, label, next);
  return bar;
}

function renderSide({ debounceHeavy = false } = {}) {
  clearTimeout(previewTimer);
  previewTimer = null;
  stopPlaying();
  currentPreviewText = null;
  const hit = state.hasResults && !state.codePhase && isSearchActive() ? selectedHit() : null;
  const visible = Boolean(state.showsPreview && hit);
  $side.hidden = !visible;
  if ($splitter) $splitter.hidden = !visible;
  $side.replaceChildren();
  if (!visible) return;
  applyPreviewWidth(state.previewWidth);
  const parts = [previewPicture(hit, { debounceHeavy }), facts(hit), why(hit), actions(hit)];
  if (hit.kind !== "app" && hit.kind !== "setting") parts.push(fileDetailsDisclosure(hit));
  $side.append(...parts);
}

function kindPlaceholder(kind) {
  const placeholder = element("div", "placeholder");
  placeholder.innerHTML = iconSvg(kind);
  return placeholder;
}

/// The big picture: the photo or screenshot, the frame at the moment (it plays from there), the page, the moment in a
/// recording, the passage that matched, or the lines of code.
function previewPicture(hit, { debounceHeavy = false } = {}) {
  const box = element("div", "preview-picture");
  if (hit.kind === "audio") {
    box.append(audioMoment(hit));
    return box;
  }
  if (hit.kind === "code") {
    box.append(codeLines(hit, { debounceHeavy }));
    addPlace(box, span(hit));
    return box;
  }
  if (hit.segment === "chunk" || (hit.kind === "doc" && hit.excerpt)) {
    box.append(passage(hit, { debounceHeavy }));
    const parts = Number(hit.info?.chunks || 0);
    if (hit.loc != null && parts > 1) addPlace(box, `Part ${Math.trunc(hit.loc)} of ${parts}`);
    return box;
  }
  if (hit.kind === "app" && hit.info?.icon) {
    const placeholder = element("div", "placeholder");
    const img = element("img", "app-icon is-loading");
    img.alt = "";
    img.decoding = "async";
    img.onload = () => img.classList.remove("is-loading");
    img.onerror = () => { if (placeholder.isConnected) placeholder.innerHTML = iconSvg("app"); };
    img.src = fileURL(hit.info.icon);
    placeholder.append(img);
    placeholder.ondblclick = () => open(hit);
    box.append(placeholder);
    return box;
  }
  const what = renderOf(hit);
  if (!what) {
    const placeholder = kindPlaceholder(hit.kind);
    placeholder.ondblclick = () => open(hit);
    box.append(placeholder);
    return box;
  }
  const renderKind = what[0];
  const renderLoc = hit.kind === "pdf" ? activePdfPage(hit) : what[1];
  const frame = element("div", "frame");
  const image = element("img", "is-loading");
  image.alt = "";
  image.decoding = "async";
  image.onload = () => image.classList.remove("is-loading");
  let bigFailed = false;
  const showFallback = () => {
    if (!frame.isConnected) return;
    if (hit.kind === "video") {
      frame.classList.add("fallback-shown");
      image.remove();
      if (!frame.querySelector(".placeholder")) frame.prepend(kindPlaceholder("video"));
    } else {
      const placeholder = kindPlaceholder(hit.kind);
      placeholder.ondblclick = () => open(hit);
      frame.replaceWith(placeholder);
    }
  };
  // Guard small-render onerror so an evicted 240px cache file never detaches `image` before `loadBig` resolves.
  image.onerror = () => {
    if (image.dataset.big === "1" || bigFailed) showFallback();
    else image.removeAttribute("src");
  };
  frame.append(image);
  // The cell's picture first (already drawn), then the bigger one.
  const dpr = window.devicePixelRatio || 1;
  const small = peekRender(hit.path, renderKind, renderLoc, Math.round(240 * dpr), hit.modified);
  small?.then((file) => { if (image.isConnected && !image.dataset.big) image.src = fileURL(file); }).catch(() => {});
  const bigPixels = Math.round(300 * dpr);
  const cachedBig = peekRender(hit.path, renderKind, renderLoc, bigPixels, hit.modified);
  const loadBig = () => {
    rendered(hit.path, renderKind, renderLoc, bigPixels, hit.modified)
      .then((file) => { if (image.isConnected) { image.dataset.big = "1"; image.src = fileURL(file); } })
      .catch(() => {
        bigFailed = true;
        if (!image.src || image.dataset.big !== "1") showFallback();
      });
  };
  scheduleHeavy(debounceHeavy && !cachedBig, loadBig);
  image.ondblclick = () => open(hit);
  const place = hit.kind === "pdf" ? `p. ${renderLoc}` : placeOf(hit);
  if (place) {
    const marks = element("div", "marks" + (hit.kind === "video" ? " dim" : ""));
    marks.append(element("span", "place on-image", place));
    const duration = Number(hit.info?.duration || 0);
    if (hit.kind === "video" && hit.loc != null && duration > 0) {
      marks.append(momentBar(hit.loc, hit.loc_end ?? hit.loc + 3, duration));
    }
    frame.append(marks);
  }
  if (hit.kind === "video") {
    // Play from the moment that matched.
    const play = element("button", "play");
    play.type = "button";
    play.innerHTML = iconSvg("play");
    play.title = `Play from ${clock(hit.loc ?? 0)}`;
    play.setAttribute("aria-label", play.title);
    play.onmousedown = (e) => e.preventDefault();
    play.onclick = () => {
      stopPlaying();
      const video = element("video");
      video.src = `${fileURL(hit.path)}#t=${hit.loc ?? 0}`;
      video.controls = true;
      video.autoplay = true;
      box.replaceChildren(video);
    };
    frame.append(play);
  }
  box.append(frame);
  if (hit.kind === "pdf") {
    const scrubber = makePdfScrubber(hit);
    if (scrubber) box.append(scrubber);
  }
  return box;
}

// MARK: The big preview (Space, as Quick Look on the Mac)

const $big = element("div", "big");
$big.hidden = true;
$big.tabIndex = -1;
$big.setAttribute("role", "dialog");
$big.setAttribute("aria-modal", "true");
$big.setAttribute("aria-label", "Preview");
$big.onclick = (event) => { if (event.target === $big) closeBig(); };
document.body.append($big);

function stopBigMedia() {
  clearTimeout(bigPreviewTimer);
  bigPreviewTimer = null;
  for (const media of $big.querySelectorAll("video, audio")) {
    media.pause();
    media.removeAttribute("src");
    media.load();
  }
}

/// Space shows the selected result over the window, big; Space, Esc or a click beside it puts it away. The arrows move
/// through the results under it, and Enter opens the one shown.
function toggleBig() {
  if (!$big.hidden) return closeBig();
  if (!selectedHit()) return;
  closeHelp({ restoreFocus: false });
  closeSuggest();
  hideMenu(false);
  bigReturnFocus = document.activeElement;
  stopPlaying();
  $big.hidden = false;
  renderBig();
  $big.focus();
}

function closeBig({ restoreFocus = true } = {}) {
  if ($big.hidden) return;
  stopBigMedia();
  const hadFocus = document.activeElement === $big || $big.contains(document.activeElement);
  $big.hidden = true;
  $big.replaceChildren();   // its video or sound stops with it
  renderSide();
  if (restoreFocus) {
    if (hadFocus && bigReturnFocus?.isConnected && bigReturnFocus !== document.body) bigReturnFocus.focus();
    else $query.focus();
  }
  bigReturnFocus = null;
}

function renderBig({ debounceHeavy = false } = {}) {
  stopBigMedia();
  const hit = state.hasResults && isSearchActive() ? selectedHit() : null;
  if (!hit) return closeBig();
  const hadFocus = document.activeElement === $big || $big.contains(document.activeElement);
  const sheet = element("div", "sheet");
  const head = element("div", "head");
  const title = element("div", "title");
  const name = element("span", "name", titleOf(hit));
  name.id = "big-preview-title";
  name.dir = "auto";
  $big.setAttribute("aria-labelledby", name.id);
  title.append(name);
  const page = hit.kind === "pdf" ? activePdfPage(hit) : 1;
  const place = hit.kind === "pdf" ? `p. ${page}` : placeOf(hit);
  if (place) title.append(element("span", "place", place));
  head.append(title);
  if (hit.kind === "pdf") {
    const scrubber = makePdfScrubber(hit);
    if (scrubber) head.append(scrubber);
  }
  const opening = element("button", "primary", openLabelOf(hit, page));
  opening.type = "button";
  opening.onmousedown = (e) => e.preventDefault();
  opening.onclick = () => { closeBig({ restoreFocus: false }); open(hit); };
  const close = element("button", "close");
  close.type = "button";
  close.innerHTML = iconSvg("close");
  close.title = "Close (Space or Esc)";
  close.setAttribute("aria-label", "Close preview");
  close.onmousedown = (e) => e.preventDefault();
  close.onclick = () => closeBig();
  head.append(opening, close);
  sheet.append(head, bigView(hit, { debounceHeavy }));
  $big.replaceChildren(sheet);
  if (hadFocus) $big.focus();
}

/// The result as big as the window allows: the picture or the page, the video or the recording from the moment, the
/// passage or the lines of code.
function bigView(hit, { debounceHeavy = false } = {}) {
  const view = element("div", "view");
  if (hit.kind === "app" && hit.info?.icon) {
    const placeholder = element("div", "placeholder");
    const img = element("img", "app-icon is-loading");
    img.alt = "";
    img.decoding = "async";
    img.onload = () => img.classList.remove("is-loading");
    img.onerror = () => { if (placeholder.isConnected) placeholder.innerHTML = iconSvg("app"); };
    img.src = fileURL(hit.info.icon);
    placeholder.append(img);
    view.append(placeholder);
    return view;
  }
  if (hit.kind === "code" || hit.segment === "chunk" || (hit.kind === "doc" && hit.excerpt)) {
    view.classList.add("text");
    view.append(hit.kind === "code" ? codeLines(hit, { debounceHeavy, forBig: true }) : passage(hit, { full: true, debounceHeavy, forBig: true }));
    return view;
  }
  if (hit.kind === "video" || hit.kind === "audio") {
    const media = element(hit.kind === "video" ? "video" : "audio");
    media.src = `${fileURL(hit.path)}#t=${hit.loc ?? 0}`;
    media.controls = true;
    media.autoplay = true;
    view.append(media);
    return view;
  }
  const what = renderOf(hit);
  if (!what) {
    view.append(kindPlaceholder(hit.kind));
    return view;
  }
  const renderKind = what[0];
  const renderLoc = hit.kind === "pdf" ? activePdfPage(hit) : what[1];
  const image = element("img", "is-loading");
  image.alt = "";
  image.decoding = "async";
  image.onload = () => image.classList.remove("is-loading");
  image.onerror = () => { if (image.isConnected) image.replaceWith(kindPlaceholder(hit.kind)); };
  const extension = extensionOf(hit.path);
  if (renderKind === "image" && SHOWN_AS_IS.has(extension)) {
    image.src = fileURL(hit.path);
  } else {
    const pixels = Math.round(Math.max(innerWidth, innerHeight) * (window.devicePixelRatio || 1));
    const cached = peekRender(hit.path, renderKind, renderLoc, pixels, hit.modified);
    const load = () => {
      rendered(hit.path, renderKind, renderLoc, pixels, hit.modified)
        .then((file) => { if (image.isConnected) image.src = fileURL(file); })
        .catch(() => { if (image.isConnected) image.replaceWith(kindPlaceholder(hit.kind)); });
    };
    scheduleHeavy(debounceHeavy && !cached, load, true);
  }
  image.ondblclick = () => { closeBig({ restoreFocus: false }); open(hit); };
  view.append(image);
  return view;
}

function trapFocusInBig(event) {
  const focusables = [...$big.querySelectorAll("button:not(:disabled), [tabindex]:not([tabindex='-1']), video, audio")];
  event.preventDefault();
  if (!focusables.length) {
    $big.focus();
    return;
  }
  const idx = focusables.indexOf(document.activeElement);
  const nextIdx = event.shiftKey
    ? (idx <= 0 ? focusables.length - 1 : idx - 1)
    : (idx < 0 || idx >= focusables.length - 1 ? 0 : idx + 1);
  focusables[nextIdx].focus();
}

function addPlace(box, text) {
  if (!text) return;
  box.style.position = "relative";
  box.append(element("span", "place on-image", text));
}

/// Where a moment sits in a recording: a track with the matched stretch lit (and where playback is).
function momentBar(start, end, duration, playhead) {
  const bar = element("div", "moment-bar");
  const from = Math.max(0, Math.min(1, start / duration)), to = Math.max(from, Math.min(1, end / duration));
  const lit = element("div", "lit");
  lit.style.left = `${from * 100}%`;
  lit.style.width = `${(to - from) * 100}%`;
  bar.append(lit);
  const head = element("div", "head");
  if (playhead != null) {
    head.style.left = `${Math.max(0, Math.min(1, playhead / duration)) * 100}%`;
  } else {
    head.hidden = true;
  }
  bar.append(head);
  bar.title = `At ${clock(start)} of ${clock(duration)}`;
  return bar;
}

/// An audio result: the stretch that matched on the file's timeline, and a button to hear it from there.
function audioMoment(hit) {
  const box = element("div", "audio-moment");
  const start = hit.loc ?? 0;
  const duration = Number(hit.info?.duration || 0);
  const rawEnd = hit.loc_end ?? start + 30;
  const end = duration > 0 ? Math.min(duration, Math.max(start, rawEnd)) : rawEnd;
  const defaultLabel = `${clock(start)} - ${clock(end)}` + (duration ? ` of ${clock(duration)}` : "");
  const controls = element("div", "controls");
  const wave = element("div", "wave");
  wave.innerHTML = iconSvg("audio");
  const toggle = element("button", "toggle play-icon");
  toggle.type = "button";
  toggle.innerHTML = iconSvg("play");
  toggle.title = `Play from ${clock(start)}`;
  toggle.setAttribute("aria-label", toggle.title);
  toggle.onmousedown = (e) => e.preventDefault();
  controls.append(wave, toggle);
  const line = element("div", "span", defaultLabel);
  const bar = duration > 0 ? momentBar(start, end, duration) : null;
  const head = bar?.querySelector(".head") ?? null;
  box.append(controls, ...(bar ? [bar] : []), line);
  const showPlaying = () => {
    const on = playing != null && !playing.paused;
    toggle.innerHTML = on ? iconSvg("pause") : iconSvg("play");
    toggle.classList.toggle("play-icon", !on);
    const label = on ? "Pause audio" : `Play from ${clock(start)}`;
    toggle.title = label;
    toggle.setAttribute("aria-label", label);
  };
  toggle.onclick = () => {
    line.classList.remove("error");
    if (!playing) {
      const audio = new Audio(`${fileURL(hit.path)}#t=${start}`);
      audio.ontimeupdate = () => {
        if (playing !== audio || !line.isConnected) return;
        line.textContent = `${clock(audio.currentTime)} (from ${clock(start)})`;
        if (head && duration > 0) {
          head.hidden = false;
          head.style.left = `${Math.max(0, Math.min(1, audio.currentTime / duration)) * 100}%`;
        }
      };
      audio.onplay = audio.onpause = () => { if (playing === audio) showPlaying(); };
      audio.onended = () => {
        if (playing !== audio) return;
        stopPlaying();
        showPlaying();
        line.textContent = defaultLabel;
        if (head) head.hidden = true;
      };
      audio.onerror = () => {
        if (playing !== audio) return;
        stopPlaying();
        showPlaying();
        line.textContent = "This audio file could not be played here (unsupported format or missing file).";
        line.classList.add("error");
        if (head) head.hidden = true;
        if (!box.querySelector(".audio-open-fallback")) {
          const openBtn = element("button", "button audio-open-fallback", "Open file");
          openBtn.type = "button";
          openBtn.style.marginTop = "0";
          openBtn.onmousedown = (e) => e.preventDefault();
          openBtn.onclick = () => open(hit);
          box.append(openBtn);
        }
      };
      playing = audio;
    }
    const current = playing;
    if (current.paused) {
      current.play().catch(() => {
        if (playing !== current || !line.isConnected) return;
        stopPlaying();
        showPlaying();
        line.textContent = "Playback could not start in the preview.";
        line.classList.add("error");
        if (!box.querySelector(".audio-open-fallback")) {
          const openBtn = element("button", "button audio-open-fallback", "Open file");
          openBtn.type = "button";
          openBtn.style.marginTop = "0";
          openBtn.onmousedown = (e) => e.preventDefault();
          openBtn.onclick = () => open(hit);
          box.append(openBtn);
        }
      });
    } else {
      current.pause();
    }
  };
  return box;
}

function stopPlaying() {
  if (playing) {
    playing.pause();
    playing.ontimeupdate = null;
    playing.onplay = null;
    playing.onpause = null;
    playing.onended = null;
    playing.onerror = null;
    playing.removeAttribute("src");
    playing.load();
    playing = null;
  }
  for (const media of $side.querySelectorAll("video, audio")) {
    media.pause();
    media.removeAttribute("src");
    media.load();
  }
}

/// The part of a document that matched, on a page, the words marked.
function passage(hit, { full = false, debounceHeavy = false, forBig = false } = {}) {
  const page = element("div", "passage");
  const found = foundWords(hit.excerpt);
  const show = (text) => {
    currentPreviewText = text;
    const shown = full ? text : passageAround(text, [...found, ...queryWords(state.text)]);
    page.dir = isRightToLeft(shown) ? "rtl" : "ltr";
    page.innerHTML = highlighted(shown, state.text, found);
  };
  show((hit.excerpt ?? "").replace(/[«»]/g, ""));
  if (hit.segment_id != null) {
    const load = () => {
      ask({ op: "text", segment: hit.segment_id, code: false })
        .then((reply) => { if (reply?.text && page.isConnected) show(reply.text); })
        .catch(() => {});
    };
    scheduleHeavy(debounceHeavy && !full, load, forBig);
  }
  page.ondblclick = () => open(hit);
  return page;
}

/// The lines of code that matched, numbered as in the file: renders `hit.excerpt` immediately so preview never blanks,
/// then upgrades with full segment text.
function codeLines(hit, { debounceHeavy = false, forBig = false } = {}) {
  const box = element("div", "code-lines");
  const first = hit.segment === "lines" ? Math.max(1, Math.trunc(hit.loc ?? 1)) : 1;
  const focus = hit.segment === "lines" && hit.focus != null ? Math.trunc(hit.focus) - first : null;
  const found = foundWords(hit.excerpt);
  const show = (text, checkConnected = true) => {
    if (checkConnected && !box.isConnected) return;
    currentPreviewText = text;
    const lines = String(text ?? "").split(/\r?\n/).map((line) => line.replaceAll("\t", "    "));
    const width = String(first + Math.max(lines.length, 1)).length;
    box.replaceChildren();
    let firstMarked = null;
    lines.forEach((line, offset) => {
      const rowEl = element("div", "line" + (offset === focus ? " focus" : ""));
      const number = element("span", "number", String(first + offset));
      number.style.width = `${width}ch`;
      const code = element("span");
      code.innerHTML = highlighted(line || " ", state.text, found, true);
      if (firstMarked == null && code.querySelector("mark")) firstMarked = offset;
      rowEl.append(number, code);
      box.append(rowEl);
    });
    const target = focus ?? firstMarked;
    if (target != null && target > 3) {
      const rowEl = box.children[target - 2];
      if (rowEl) box.scrollTop = Math.max(0, (rowEl.offsetTop || 0) - 8);
    }
  };
  const immediateExcerpt = (hit.excerpt ?? "").replace(/[«»]/g, "");
  if (immediateExcerpt) show(immediateExcerpt, false);
  if (hit.segment_id != null) {
    const load = () => {
      ask({ op: "text", segment: hit.segment_id, code: true })
        .then((reply) => show(reply?.text || immediateExcerpt))
        .catch(() => { if (!box.childElementCount) show(immediateExcerpt); });
    };
    scheduleHeavy(debounceHeavy, load, forBig);
  }
  box.ondblclick = () => open(hit);
  return box;
}

function facts(hit) {
  const box = element("div", "facts");
  const name = titleOf(hit);
  const title = element("div", "title");
  const titleBdi = document.createElement("bdi");
  titleBdi.dir = "auto";
  titleBdi.textContent = name;
  title.append(titleBdi);
  title.title = name;
  const folderText = folderOf(hit);
  if (hit.kind === "setting") {
    box.append(title, folderLine(folderText, "div"), element("div", "details", details(hit)));
  } else {
    const folder = folderLine(folderText, "button");
    folder.title = `Show ${folderText} in ${FILE_MANAGER}`;
    folder.onmousedown = (e) => e.preventDefault();
    folder.onclick = () => reveal(hit);
    box.append(title, folder, element("div", "details", details(hit)));
  }
  return box;
}

/// "Matches the frame at 0:06", and the words it has, if any.
function why(hit) {
  const box = element("div", "why");
  const reason = element("div", "reason" + (matchedMeaning(hit) ? "" : " words"));
  reason.innerHTML = matchedMeaning(hit) ? iconSvg("found") : iconSvg("words");
  reason.append(element("span", "", reasonOf(hit)));
  box.append(reason);
  // Code shows its lines above, the words marked there.
  if (hit.excerpt && hit.kind !== "code") {
    const excerpt = element("div", "excerpt");
    excerpt.dir = "auto";
    excerpt.innerHTML = marked(hit.excerpt);
    box.append(excerpt);
  }
  return box;
}

function actions(hit) {
  const box = element("div", "actions");
  const pdfPage = hit.kind === "pdf" ? activePdfPage(hit) : 1;
  const openButton = element("button", "primary", openLabelOf(hit, pdfPage));
  openButton.type = "button";
  openButton.onmousedown = (e) => e.preventDefault();
  openButton.onclick = () => open(hit);
  box.append(openButton);

  if (hit.kind !== "setting") {
    const revealButton = element("button", "", `Show in ${FILE_MANAGER}`);
    revealButton.type = "button";
    revealButton.onmousedown = (e) => e.preventDefault();
    revealButton.onclick = () => reveal(hit);
    box.append(revealButton);

    const copyPathBtn = element("button", "icon-btn");
    copyPathBtn.type = "button";
    copyPathBtn.innerHTML = iconSvg("copy");
    copyPathBtn.title = `Copy path (${MOD_SHIFT}C)`;
    copyPathBtn.setAttribute("aria-label", "Copy path");
    copyPathBtn.onmousedown = (e) => e.preventDefault();
    copyPathBtn.onclick = () => copyText(hit.path)
      .then(() => flashCopyFeedback(true, "Copied path"), (err) => flashCopyFeedback(false, String(err)));
    box.append(copyPathBtn);

    const hasCopyableText = hit.kind === "doc" || hit.kind === "code" || hit.segment === "ocr" || Boolean(hit.excerpt);
    if (hasCopyableText) {
      const copyTextBtn = element("button", "", "Copy text");
      copyTextBtn.type = "button";
      copyTextBtn.title = "Copy matched text";
      copyTextBtn.onmousedown = (e) => e.preventDefault();
      copyTextBtn.onclick = () => {
        const text = currentPreviewText || (hit.excerpt || "").replace(/[«»]/g, "");
        if (!text) return;
        copyText(text)
          .then(() => flashCopyFeedback(true, "Copied text"), (err) => flashCopyFeedback(false, String(err)));
      };
      box.append(copyTextBtn);
    }

    if (hit.kind !== "app") {
      const similarBtn = element("button", "icon-btn");
      similarBtn.type = "button";
      similarBtn.innerHTML = iconSvg("similar");
      similarBtn.title = `Find similar (${MOD_SHIFT}S)`;
      similarBtn.setAttribute("aria-label", "Find similar files");
      similarBtn.onmousedown = (e) => e.preventDefault();
      similarBtn.onclick = () => startSimilar(hit);
      box.append(similarBtn);
    }

    const pinned = isPinned(hit.path);
    const pinBtn = element("button", "icon-btn" + (pinned ? " pinned" : ""));
    pinBtn.type = "button";
    pinBtn.dataset.action = "pin";
    pinBtn.innerHTML = iconSvg(pinned ? "starFilled" : "star");
    pinBtn.title = `${pinned ? "Unpin" : "Pin"} (${MOD}D)`;
    pinBtn.setAttribute("aria-label", pinned ? "Unpin file" : "Pin file");
    pinBtn.setAttribute("aria-pressed", String(pinned));
    pinBtn.onmousedown = (e) => e.preventDefault();
    pinBtn.onclick = () => togglePin(hit);
    box.append(pinBtn);
  }
  return box;
}

function exactTime(seconds) {
  const n = Number(seconds);
  if (!Number.isFinite(n) || n <= 0) return "";
  const d = new Date(n * 1000);
  if (Number.isNaN(d.getTime())) return "";
  return d.toLocaleString(undefined, { year: "numeric", month: "short", day: "numeric", hour: "2-digit", minute: "2-digit" });
}

/// F3: Collapsible "Details" metadata disclosure backed by `ask({ op: "file_info" })`.
function fileDetailsDisclosure(hit) {
  const detailsEl = element("details", "file-details");
  const dupPaths = duplicatePathsOf(hit);
  const dupText = duplicateBadgeText(hit);
  const summaryEl = element("summary", "", "Details");
  if (dupText) {
    summaryEl.append(element("span", "dup-summary-badge", dupText));
  }
  const bodyEl = element("div", "details-body");
  detailsEl.append(summaryEl, bodyEl);

  const renderMeta = (info) => {
    bodyEl.replaceChildren();
    const rowsData = [
      ["Path", info?.path || hit.path],
      ["Kind", KIND_TITLE[info?.kind || hit.kind] || hit.kind || "File"],
    ];
    const sz = info?.size ?? hit.size;
    if (sz > 0) rowsData.push(["Size", bytes(sz)]);
    const mod = exactTime(info?.modified ?? hit.modified);
    if (mod) rowsData.push(["Modified", mod]);
    const idxAt = exactTime(info?.indexed_at);
    if (idxAt) rowsData.push(["Indexed", idxAt]);
    const meta = info?.info || hit.info || {};
    if (meta.width && meta.height) rowsData.push(["Dimensions", `${meta.width} × ${meta.height}`]);
    if (meta.pages) rowsData.push(["Pages", Number(meta.pages).toLocaleString()]);
    if (meta.duration) rowsData.push(["Duration", clock(Number(meta.duration))]);
    if (meta.lines) rowsData.push(["Lines", Number(meta.lines).toLocaleString()]);
    if (info?.segments != null || info?.vectors != null) {
      const seg = Number(info.segments ?? info.vectors ?? 0);
      rowsData.push(["Index", `${seg.toLocaleString()} indexed ${seg === 1 ? "part" : "parts"}`]);
    }
    for (const [k, v] of rowsData) {
      const r = element("div", "meta-row");
      r.append(element("span", "meta-k", k), element("span", "meta-v", String(v)));
      bodyEl.append(r);
    }
    if (dupPaths.length) {
      const dupRow = element("div", "meta-row dup-row");
      dupRow.append(element("span", "meta-k", "Similar"));
      const list = element("div", "dup-list");
      for (const dupPath of dupPaths) {
        const item = element("div", "dup-item");
        const openBtn = element("button", "dup-open", nameOf(dupPath));
        openBtn.type = "button";
        openBtn.title = dupPath;
        openBtn.onmousedown = (e) => e.preventDefault();
        openBtn.onclick = () => {
          const req = hit.kind === "code"
            ? invoke("open_code", { path: dupPath, line: 1 })
            : invoke("open_path", { path: dupPath });
          req.catch(failed);
        };
        const revealBtn = element("button", "dup-reveal", "Show");
        revealBtn.type = "button";
        revealBtn.title = `Show ${nameOf(dupPath)} in ${FILE_MANAGER}`;
        revealBtn.setAttribute("aria-label", `Show ${nameOf(dupPath)} in ${FILE_MANAGER}`);
        revealBtn.onmousedown = (e) => e.preventDefault();
        revealBtn.onclick = () => invoke("reveal", { path: dupPath }).catch(failed);
        item.append(openBtn, revealBtn);
        list.append(item);
      }
      dupRow.append(list);
      bodyEl.append(dupRow);
    }
  };

  let loaded = false;
  const cacheKey = `${hit.path}|${hit.modified ?? ""}`;
  detailsEl.addEventListener("toggle", () => {
    if (!detailsEl.open || loaded) return;
    loaded = true;
    if (fileInfoCache.has(cacheKey)) {
      renderMeta(fileInfoCache.get(cacheKey));
      return;
    }
    renderMeta(null);
    ask({ op: "file_info", path: hit.path, code: hit.kind === "code" })
      .then((reply) => {
        if (!reply || !reply.path) return;
        fileInfoCache.set(cacheKey, reply);
        if (fileInfoCache.size > 120) fileInfoCache.delete(fileInfoCache.keys().next().value);
        if (detailsEl.isConnected) renderMeta(reply);
      })
      .catch(() => {});
  });
  return detailsEl;
}

// MARK: The status bar

function syncPauseCountdownTimer() {
  const needsTimer = Boolean(state.app.paused && state.app.pausedUntil && typeof setInterval === "function");
  if (needsTimer && !pauseCountdownTimer) {
    pauseCountdownTimer = setInterval(() => {
      if (typeof document !== "undefined" && document.hidden) return;
      if (!state.app.paused || !state.app.pausedUntil) {
        clearInterval(pauseCountdownTimer);
        pauseCountdownTimer = null;
        return;
      }
      renderStatus();
    }, 15000);
  } else if (!needsTimer && pauseCountdownTimer) {
    clearInterval(pauseCountdownTimer);
    pauseCountdownTimer = null;
  }
}

function renderStatus() {
  const app = state.app;
  syncPauseCountdownTimer();
  const countdown = app.paused && app.pausedUntil ? formatPausedCountdown(app.pausedUntil) : null;
  $("status-line").textContent = countdown || app.line || "";
  const ring = $("ring");
  const rawProg = Number(app.progress);
  const hasProg = app.progress != null && Number.isFinite(rawProg);
  ring.hidden = !hasProg;
  if (hasProg) {
    const length = 2 * Math.PI * 4.6;
    const progress = Math.max(0.02, Math.min(1, rawProg));
    ring.innerHTML = `<svg viewBox="0 0 12 12"><circle class="track" cx="6" cy="6" r="4.6"/><circle class="done" cx="6" `
      + `cy="6" r="4.6" stroke-dasharray="${(length * progress).toFixed(2)} ${length.toFixed(2)}"/></svg>`;
  }

  // Keep app.caveat in its own compact badge (and hide file caveat during code search) so count/latency never disappear.
  if ($caveat) {
    const showCav = Boolean(app.caveat && !isCode() && state.hasResults && isSearchActive());
    $caveat.hidden = !showCav;
    $caveat.textContent = showCav ? app.caveat : "";
    $caveat.title = showCav ? app.caveat : "";
  }

  const $count = $("count");
  let nextCls = "";
  let nextTitle = "";
  let nextText = "";
  let nextBadge = "";
  if (copyFeedback) {
    nextText = copyFeedback.text;
    nextCls = copyFeedback.ok ? "copied" : "error";
  } else if (state.searchError) {
    nextText = `Search failed: ${state.searchError}`;
    nextCls = "error";
  } else if (state.hasResults && isSearchActive()) {
    const strong = state.ranked.length, weaker = state.weaker.length;
    const countPart = state.totalMatches != null && state.totalMatches > strong
      ? `${strong} of ${state.totalMatches.toLocaleString()}`
      : `${strong} ${strong === 1 ? "result" : "results"}`;
    const parts = [countPart + (weaker ? ` · ${weaker} weaker` : "")];
    if (state.lastMs) {
      parts.push(state.lastMs.label);
      nextTitle = state.lastMs.tooltip;
    }
    nextText = parts.join(" · ");
    if (!state.meaning) nextBadge = "Keywords only";
  }

  const countSig = JSON.stringify([nextCls, nextTitle, nextText, nextBadge]);
  if (countSig !== lastCountSig) {
    lastCountSig = countSig;
    $count.classList.remove("error", "copied");
    $count.replaceChildren();
    $count.title = nextTitle;
    if (nextCls) $count.classList.add(nextCls);
    if (nextText) {
      if (nextBadge) {
        $count.append(element("span", "", nextText));
        const mode = element("span", "badge-warn", nextBadge);
        if (nextTitle) mode.title = nextTitle;
        $count.append(mode);
      } else {
        $count.textContent = nextText;
      }
    }
  }
  renderUpdate(app.update);
}

/// An update waiting (updates.rs), as on the Mac: a line on the right of the status bar, then its download.
function renderUpdate(update) {
  const button = $("update");
  button.hidden = !update;
  if (!update) return;
  const text = update.state === "downloading"
    ? `Downloading DigUp ${update.version}` + (update.percent != null ? ` ${update.percent}%` : "")
    : update.state === "installing" ? `Installing DigUp ${update.version}` : `DigUp ${update.version} is available`;
  button.innerHTML = iconSvg("download");
  button.append(text);
  button.disabled = update.state !== "available";
}

// MARK: Menus

/// A small menu at (x, y): [title, action, shortcut?, enabled?] items, null for a line between them.
function showMenu(x, y, items, returnFocusTo = document.activeElement) {
  menuReturnFocus = returnFocusTo;
  $menu.replaceChildren();
  for (const item of items) {
    if (!item) {
      $menu.append(element("hr"));
      continue;
    }
    const [title, action, shortcut, enabled = true] = item;
    const button = element("button", "", title);
    button.type = "button";
    button.setAttribute("role", "menuitem");
    button.tabIndex = -1;
    button.disabled = !enabled;
    if (shortcut) button.append(element("span", "shortcut", shortcut));
    button.onmousedown = (event) => event.preventDefault();
    button.onclick = () => {
      hideMenu(true);
      action();
    };
    $menu.append(button);
  }
  // Reset left/top before measuring so previous near-edge positioning never wraps and mismeasures width.
  $menu.style.left = "0px";
  $menu.style.top = "0px";
  $menu.hidden = false;
  $("more").setAttribute("aria-expanded", String(returnFocusTo === $("more")));
  const { width, height } = $menu.getBoundingClientRect();
  $menu.style.left = `${Math.max(4, Math.min(x, innerWidth - width - 4))}px`;
  $menu.style.top = `${Math.max(4, Math.min(y, innerHeight - height - 4))}px`;
  const first = $menu.querySelector("button:not(:disabled)");
  (first || $menu).focus();
}

function hideMenu(restoreFocus = false) {
  if ($menu.hidden) return;
  $menu.hidden = true;
  $("more").setAttribute("aria-expanded", "false");
  if (restoreFocus && menuReturnFocus?.isConnected) menuReturnFocus.focus();
  menuReturnFocus = null;
}

function handleMenuKey(event) {
  const buttons = [...$menu.querySelectorAll("button:not(:disabled)")];
  const current = buttons.indexOf(document.activeElement);
  switch (event.key) {
    case "Escape":
      event.preventDefault();
      hideMenu(true);
      return;
    case "ArrowDown":
      event.preventDefault();
      if (buttons.length) buttons[(current + 1) % buttons.length].focus();
      return;
    case "ArrowUp":
      event.preventDefault();
      if (buttons.length) buttons[(current - 1 + buttons.length) % buttons.length].focus();
      return;
    case "Home":
      event.preventDefault();
      buttons[0]?.focus();
      return;
    case "End":
      event.preventDefault();
      buttons[buttons.length - 1]?.focus();
      return;
    case "Tab":
      hideMenu(false);
      return;
    case "Enter":
    case " ":
      if (current >= 0) {
        event.preventDefault();
        buttons[current].click();
      }
      return;
  }
}

/// More menu: folders, indexing controls, settings, and updates.
function showMainMenu() {
  const button = $("more").getBoundingClientRect();
  const hasAnyFolders = state.info.folders.length > 0 || Boolean(state.info.hasCode);
  const paused = state.app.paused === true;
  const countdown = paused && state.app.pausedUntil ? formatPausedCountdown(state.app.pausedUntil) : null;
  const pauseItems = paused
    ? [[countdown ? `Resume indexing (${countdown.replace(/^Paused · /, "")})` : "Resume indexing",
        () => invoke("pause_indexing", { paused: false }).catch(failed), null, hasAnyFolders]]
    : [
        ["Pause 30 min", () => invoke("pause_indexing", { paused: true, minutes: 30 }).catch(failed), null, hasAnyFolders],
        ["Pause 2 hours", () => invoke("pause_indexing", { paused: true, minutes: 120 }).catch(failed), null, hasAnyFolders],
        ["Pause until resumed", () => invoke("pause_indexing", { paused: true }).catch(failed), null, hasAnyFolders],
      ];

  showMenu(button.right - 220, button.bottom + 4, [
    ["Choose folders", () => invoke("choose_folders").catch(failed)],
    ["Index now", () => invoke("index_now").catch(failed), null, hasAnyFolders && state.app.busy === false],
    ...pauseItems,
    null,
    ["Settings", () => invoke("open_settings").catch(failed), `${MOD},`],
    state.app.update
      ? [`Update to DigUp ${state.app.update.version}`, () => invoke("offer_update").catch(failed), null,
         state.app.update.state === "available"]
      : ["Check for updates", () => invoke("check_for_updates").catch(failed)],
    null,
    ["Quit DigUp", () => invoke("quit_app").catch(failed)],
  ], $("more"));
}

document.addEventListener("mousedown", (event) => {
  if (!$menu.hidden && !$menu.contains(event.target)) hideMenu(false);
  if (!$suggest.hidden && !$suggest.contains(event.target) && event.target !== $query) closeSuggest();
  if (!$helpPopover.hidden && !$helpPopover.contains(event.target) && event.target !== $syntaxHelp) closeHelp();
});
window.addEventListener("blur", () => {
  hideMenu(false);
  closeSuggest();
  closeHelp();
});

// MARK: Keys, Splitter & Events

$query.addEventListener("input", queryChanged);
$query.addEventListener("compositionstart", () => {
  state.composing = true;
  justEndedComposition = false;
  clearTimeout(state.timer);
  ++state.generation;   // replies for the previous query must not interrupt conversion
});
$query.addEventListener("compositionend", () => {
  state.composing = false;
  justEndedComposition = true;
  clearTimeout(compEndTimer);
  compEndTimer = setTimeout(() => { justEndedComposition = false; }, 0);
  queryChanged();
});
// A click or text selection back in the field: ← → and Space belong to the field again.
$query.addEventListener("mousedown", () => { state.navigated = false; });
$query.addEventListener("click", () => {
  state.navigated = false;
  updateSuggestions();
});
$query.addEventListener("select", () => { state.navigated = false; });
$query.addEventListener("keydown", (event) => {
  const modifier = (typeof isMac !== "undefined" && isMac) ? event.metaKey : event.ctrlKey;
  if ((modifier && event.key.toLowerCase() === "a")
      || (event.shiftKey && ["ArrowLeft", "ArrowRight", "Home", "End"].includes(event.key))
      || (!event.altKey && !modifier && ["Home", "End"].includes(event.key))) {
    state.navigated = false;
  }
});
$query.addEventListener("keyup", (event) => {
  if (["ArrowLeft", "ArrowRight", "Home", "End"].includes(event.key)) {
    updateSuggestions();
  }
});

if ($field) {
  $field.addEventListener("mousedown", (event) => {
    if (!event.target.closest?.("button") && event.target !== $query) {
      event.preventDefault();
      $query.focus();
    }
  });
}

$("clear").onmousedown = (event) => event.preventDefault();
$("clear").onclick = () => {
  state.composing = false;
  justEndedComposition = false;
  state.similar = null;
  setQuery("", { immediate: true });
  $query.focus();
};

if ($syntaxHelp) {
  $syntaxHelp.onmousedown = (event) => event.preventDefault();
  $syntaxHelp.onclick = toggleHelp;
}

if ($filterDate) {
  $filterDate.onchange = () => {
    state.filters.date = $filterDate.value;
    const stripped = stripInlineOperators(state.query, ["after", "since", "before", "until"]);
    if (stripped !== state.query.trim()) {
      $query.value = stripped;
      state.query = stripped;
      $("clear").hidden = !state.query;
    }
    state.lastAll = null;
    run({ immediate: true });
  };
}
if ($filterFolder) {
  $filterFolder.onchange = () => {
    state.filters.folder = $filterFolder.value;
    const stripped = stripInlineOperators(state.query, ["in", "folder"]);
    if (stripped !== state.query.trim()) {
      $query.value = stripped;
      state.query = stripped;
      $("clear").hidden = !state.query;
    }
    state.lastAll = null;
    run({ immediate: true });
  };
}
if ($filterSort) {
  $filterSort.onchange = () => {
    state.filters.sort = $filterSort.value || "relevance";
    const stripped = stripInlineOperators(state.query, ["sort"]);
    if (stripped !== state.query.trim()) {
      $query.value = stripped;
      state.query = stripped;
      $("clear").hidden = !state.query;
    }
    state.lastAll = null;
    run({ immediate: true });
  };
}
if ($clearFilters) {
  $clearFilters.onmousedown = (event) => event.preventDefault();
  $clearFilters.onclick = () => clearAllFilters();
}

function togglePreviewPane() {
  state.showsPreview = !state.showsPreview;
  narrowAutoHidden = false;
  narrowManualOverride = window.innerWidth < NARROW_COLLAPSE_WIDTH ? state.showsPreview : false;
  updatePreviewButton();
  renderSide();
  saveWindowPrefs();
}

$("toggle-preview").onmousedown = (event) => event.preventDefault();
$("toggle-preview").onclick = togglePreviewPane;
$("settings").onmousedown = (event) => event.preventDefault();
$("settings").onclick = () => invoke("open_settings").catch(failed);
$("settings").title = `Settings (${MOD},)`;
$("more").onmousedown = (event) => event.preventDefault();
$("more").onclick = () => ($menu.hidden ? showMainMenu() : hideMenu(true));
$("status-line").onclick = () => invoke("choose_folders").catch(failed);
$("update").onclick = () => invoke("offer_update").catch(failed);
$kinds.onmousedown = (event) => event.preventDefault();

if ($splitter) {
  $splitter.addEventListener("mousedown", (event) => {
    if (event.button !== 0) return;
    event.preventDefault();
    const startX = event.clientX;
    const startWidth = state.previewWidth;
    document.body.classList.add("resizing");
    const onMove = (moveEv) => {
      if ((moveEv.buttons & 1) === 0) {
        finish();
        return;
      }
      applyPreviewWidth(startWidth + (startX - moveEv.clientX));
    };
    const finish = () => {
      document.body.classList.remove("resizing");
      window.removeEventListener("mousemove", onMove);
      window.removeEventListener("mouseup", finish);
      window.removeEventListener("blur", finish);
      saveWindowPrefs();
    };
    window.addEventListener("mousemove", onMove);
    window.addEventListener("mouseup", finish);
    window.addEventListener("blur", finish);
  });
  $splitter.addEventListener("dblclick", () => {
    applyPreviewWidth(DEFAULT_PREVIEW_WIDTH);
    saveWindowPrefs();
  });
  $splitter.addEventListener("keydown", (event) => {
    if (event.key === "ArrowLeft") {
      event.preventDefault();
      applyPreviewWidth(state.previewWidth + 20);
      saveWindowPrefs();
    } else if (event.key === "ArrowRight") {
      event.preventDefault();
      applyPreviewWidth(state.previewWidth - 20);
      saveWindowPrefs();
    } else if (event.key === "Home") {
      event.preventDefault();
      applyPreviewWidth(DEFAULT_PREVIEW_WIDTH);
      saveWindowPrefs();
    }
  });
}

function updatePreviewButton() {
  const button = $("toggle-preview");
  button.setAttribute("aria-pressed", String(state.showsPreview));
  const label = state.showsPreview ? "Hide preview" : "Show preview";
  button.title = `${label} (${MOD}\\)`;
  button.setAttribute("aria-label", label);
}

document.addEventListener("keydown", (event) => {
  if (state.composing || event.isComposing || event.key === "Process" || event.keyCode === 229) return;
  if (justEndedComposition && (event.key === "Enter" || event.key === "Escape")) return;

  if (!$menu.hidden) {
    handleMenuKey(event);
    return;
  }

  // Trap Tab inside Big Preview modal so background controls cannot be reached.
  if (!$big.hidden && event.key === "Tab") {
    trapFocusInBig(event);
    return;
  }

  // Keep Tab inside open help dialog.
  if (!$helpPopover.hidden && event.key === "Tab") {
    const focusables = [...$helpPopover.querySelectorAll("button:not(:disabled), [tabindex]:not([tabindex='-1'])")];
    event.preventDefault();
    if (!focusables.length) {
      $helpPopover.focus();
      return;
    }
    const idx = focusables.indexOf(document.activeElement);
    const nextIdx = event.shiftKey
      ? (idx <= 0 ? focusables.length - 1 : idx - 1)
      : (idx < 0 || idx >= focusables.length - 1 ? 0 : idx + 1);
    focusables[nextIdx].focus();
    return;
  }

  // Operator autocomplete popover navigation.
  if (suggestState && !$suggest.hidden) {
    if (event.key === "ArrowDown") {
      event.preventDefault();
      suggestState.active = (suggestState.active + 1) % suggestState.items.length;
      renderSuggest();
      return;
    }
    if (event.key === "ArrowUp") {
      event.preventDefault();
      suggestState.active = (suggestState.active - 1 + suggestState.items.length) % suggestState.items.length;
      renderSuggest();
      return;
    }
    if (event.key === "Tab" || event.key === "Enter") {
      event.preventDefault();
      applySuggest(suggestState.active);
      return;
    }
    if (event.key === "Escape") {
      event.preventDefault();
      closeSuggest();
      return;
    }
  }

  const modifier = isMac ? event.metaKey : event.ctrlKey;
  const plain = !event.altKey && !event.shiftKey && !event.ctrlKey && !event.metaKey;
  const onMedia = isMediaTarget(event.target);
  const onControl = isControlTarget(event.target);

  if (modifier && event.shiftKey && !event.altKey) {
    const lower = event.key.toLowerCase();
    const hit = state.hasResults && isSearchActive() ? selectedHit() : null;
    if (lower === "s" && hit && hit.kind !== "app" && hit.kind !== "setting") {
      event.preventDefault();
      startSimilar(hit);
      return;
    }
    if (lower === "c" && hit) {
      event.preventDefault();
      copyText(hit.path).then(
        () => flashCopyFeedback(true, hit.kind === "setting" ? "Copied URI" : "Copied path"),
        (err) => flashCopyFeedback(false, String(err)),
      );
      return;
    }
  }

  if (modifier && !event.altKey && !event.shiftKey) {
    const number = Number(event.key);
    if (number >= 1 && number <= FILTERS.length + 1) {
      event.preventDefault();
      setFilter(number === 1 ? null : FILTERS[number - 2].key);
      return;
    }
    if (number === FILTERS.length + 2 && state.info.hasCode) {
      event.preventDefault();
      setFilter("code");
      return;
    }
    switch (event.key.toLowerCase()) {
      case ",":
        event.preventDefault();
        invoke("open_settings").catch(failed);
        return;
      case "w":
        event.preventDefault();
        invoke("close_window").catch(() => {});
        return;
      case "\\":
        event.preventDefault();
        togglePreviewPane();
        return;
      case "d": {
        const hit = state.hasResults && isSearchActive() ? selectedHit() : null;
        if (hit && hit.kind !== "setting") {
          event.preventDefault();
          togglePin(hit);
        }
        return;
      }
      case "c":
        copyResult(event, state.hasResults && isSearchActive() ? selectedHit() : null, state.navigated, flashCopyFeedback);
        return;
      case "f":
      case "l":
        event.preventDefault();
        $query.focus();
        $query.select();
        state.navigated = false;
        return;
    }
  }
  switch (event.key) {
    case " ":
      // Let focused buttons and media controls handle Space natively.
      if (onMedia || onControl) return;
      // After the arrows or a click: the big preview. While typing: a space.
      if (!plain || !(state.navigated || !$big.hidden) || !state.hasResults || !isSearchActive() || !selectedHit()) return;
      event.preventDefault();
      toggleBig();
      return;
    case "ArrowDown":
    case "ArrowUp":
      if (onMedia || !plain || !rows().length) return;
      event.preventDefault();
      moveGrid(event.key === "ArrowDown" ? "down" : "up");
      return;
    case "ArrowLeft":
    case "ArrowRight":
      if (onMedia || !plain || !(state.navigated || !$big.hidden) || !rows().length) return;
      event.preventDefault();
      moveGrid(event.key === "ArrowRight" ? "right" : "left");
      return;
    case "[":
    case "]":
      if (plain && !onMedia && !onControl && (!$big.hidden || state.navigated) && selectedHit()?.kind === "pdf") {
        event.preventDefault();
        stepPdfPage(event.key === "]" ? 1 : -1);
        return;
      }
      break;
    case "Enter": {
      // Let focused buttons (Open, Show in Explorer, filter chips, Settings, Close, Retry) and media activate natively.
      if (onMedia || onControl) return;
      const hit = state.hasResults && isSearchActive() ? selectedHit() : null;
      if (!hit) return;
      if (modifier && !event.altKey && !event.shiftKey) reveal(hit);
      else if (plain) open(hit);
      else return;
      closeBig({ restoreFocus: false });
      event.preventDefault();
      return;
    }
    case "Escape":
      if (!$big.hidden) {
        event.preventDefault();
        closeBig();
        return;
      }
      if (!$helpPopover.hidden) {
        event.preventDefault();
        closeHelp({ restoreFocus: true });
        return;
      }
      if (state.similar) {
        event.preventDefault();
        clearSimilar();
        return;
      }
      if (!$query.value) return;
      event.preventDefault();
      setQuery("", { immediate: true });
      return;
  }
  // Typing anywhere goes to the field (except while Big Preview or Help modal is open, or on Space/controls/media).
  if ($big.hidden && $helpPopover.hidden && event.key.length === 1 && event.key !== " " && !onMedia && !onControl
      && !event.ctrlKey && !event.metaKey && !event.altKey
      && document.activeElement !== $query && !window.getSelection()?.toString()) {
    $query.focus();
  }
});

let infoRefreshQueued = false;
async function refreshInfo() {
  if (infoRefreshInFlight) {
    infoRefreshQueued = true;
    return;
  }
  infoRefreshInFlight = true;
  try {
    const info = await invoke("window_info");
    if (!info) return;
    const prevFolders = JSON.stringify(state.info.folders || []);
    const nextFolders = Array.isArray(info.folders) ? info.folders : state.info.folders;
    const foldersChanged = JSON.stringify(nextFolders) !== prevFolders;
    const hadNoFolders = !state.info.folders.length && nextFolders.length > 0;
    const hasCodeChanged = Boolean(info.hasCode) !== Boolean(state.info.hasCode);
    const hotkeyChanged = info.hotkey !== state.info.hotkey || Boolean(info.copilotKey) !== Boolean(state.info.copilotKey);
    state.info = {
      ...state.info,
      folders: nextFolders,
      hotkey: info.hotkey ?? null,
      copilotKey: Boolean(info.copilotKey),
      hasCode: Boolean(info.hasCode),
    };
    if (!state.info.hasCode && state.filter === "code") state.filter = null;
    if (info.search) {
      applySearchHandoff(info.search);
      return;
    }
    if (foldersChanged || hasCodeChanged) {
      state.lastAll = null;
      if (hadNoFolders || foldersChanged) loadIndexed();
      if (isSearchActive() && (hadNoFolders || hasCodeChanged)) run({ immediate: true });
      else render();
    } else if (hotkeyChanged) {
      if (!isSearchActive() && state.info.folders.length) {
        $content.querySelector(".about")?.replaceWith(about());
      }
    }
  } catch {
    // Keep last known window_info on transient errors.
  } finally {
    infoRefreshInFlight = false;
    if (infoRefreshQueued) {
      infoRefreshQueued = false;
      refreshInfo();
    }
  }
}

function applySearchHandoff(handoff) {
  state.composing = false;
  justEndedComposition = false;
  state.navigated = false;
  if (handoff.similarPath) {
    startSimilar({
      path: handoff.similarPath,
      segmentId: handoff.similarSegmentId ?? null,
      code: Boolean(handoff.similarCode),
    });
    return;
  }
  state.similar = null;
  state.filter = handoff.kind || null;
  setQuery(handoff.query || "", { immediate: true });
}

tauri.event.listen("state", ({ payload }) => {
  sawStateEvent = true;
  const before = state.app;
  state.app = payload;
  let infoNeedsRefresh = false;
  const noFoldersLine = (line) => !line || /^no folders chosen yet$/i.test(line.trim());

  if (Array.isArray(payload.folders)) {
    const foldersChanged = JSON.stringify(payload.folders) !== JSON.stringify(state.info.folders || []);
    if (foldersChanged) {
      const hadNoFolders = !state.info.folders.length && payload.folders.length > 0;
      state.info.folders = payload.folders;
      state.lastAll = null;
      syncFolderFilterOptions();
      if (hadNoFolders && isSearchActive()) run({ immediate: true });
      else if (!isSearchActive()) renderContent();
    }
  } else if (!state.info.folders.length && (
    (payload.files || 0) > 0 || (payload.searchable || 0) > 0 || (payload.pending || 0) > 0
    || payload.busy || (payload.activity && payload.activity !== "idle")
    || !noFoldersLine(payload.line)
  )) {
    infoNeedsRefresh = true;
  } else if (state.info.folders.length > 0 && payload.line && noFoldersLine(payload.line)) {
    infoNeedsRefresh = true;
  }

  // Code search turned on or off (Settings): the Code chip, the examples, a code: search.
  if (payload.hasCode != null && payload.hasCode !== state.info.hasCode) {
    state.info.hasCode = payload.hasCode;
    if (!state.info.hasCode && state.filter === "code") state.filter = null;
    state.lastAll = null;
    if (isCode() && isSearchActive()) run({ immediate: true }); else render();
  }
  renderStatus();
  if (payload.searchable !== before.searchable || payload.files !== before.files) {
    state.lastAll = null;
    loadIndexed();
    if (payload.files !== before.files) infoNeedsRefresh = true;
  } else if (payload.activity === "syncing" && before.activity !== "syncing") {
    infoNeedsRefresh = true;
  }
  if (infoNeedsRefresh) refreshInfo();
});

tauri.event.listen("copilot-key", ({ payload }) => {
  const on = Boolean(payload);
  if (state.info.copilotKey === on) return;
  state.info.copilotKey = on;
  if (!isSearchActive() && state.info.folders.length) {
    $content.querySelector(".about")?.replaceWith(about());
  }
});

tauri.event.listen("history-changed", ({ payload }) => {
  sawHistoryEvent = true;
  applyHistory(payload);
});

tauri.event.listen("helper", ({ payload }) => {
  const { from, event } = payload;
  if (from === "search") {
    if (event.event === "ready" || event.event === "exit" || event.event === "ended") {
      clearRenders();
      fileInfoCache.clear();
      state.lastAll = null;
    } else if (event.event === "encoder" && event.state === "ready") {
      // Invalidate any words-only cached reply once the semantic encoder comes online.
      state.lastAll = null;
    }
  }
});

// The panel handed its search (or Find Similar request) over: this window was already open.
tauri.event.listen("window-search", ({ payload }) => {
  if (!payload) return;
  applySearchHandoff(payload);
  $query.focus();
});

window.addEventListener("digup-home-ready", () => {
  if (!state.hasResults || !isSearchActive()) return;
  for (const item of $content.querySelectorAll("[data-path]")) {
    const hit = rows().find((entry) => entry.path === item.dataset.path);
    const bdi = item.querySelector(".folder bdi");
    if (hit && bdi) {
      const shown = folderOf(hit);
      bdi.textContent = shown;
      bdi.parentElement.title = shown;
    }
  }
  const hit = selectedHit();
  const sideBdi = $side.querySelector(".facts .folder bdi");
  if (hit && sideBdi) {
    const shown = folderOf(hit);
    sideBdi.textContent = shown;
    sideBdi.parentElement.title = `Show ${shown} in ${FILE_MANAGER}`;
  }
});

window.addEventListener("focus", () => {
  ask({ op: "prewarm" }).catch(() => {});
  if (started) refreshInfo();
});

window.addEventListener("beforeunload", () => {
  stopPlaying();
  stopBigMedia();
  cancelDwellRecord();
  if (pauseCountdownTimer) clearInterval(pauseCountdownTimer);
});

// Its size, for the next time it opens (the shell keeps it when the window closes), plus narrow preview auto-collapse.
let sizeTimer = null;
function reportSize() {
  invoke("window_resized", { width: window.innerWidth, height: window.innerHeight }).catch(() => {});
}
function checkNarrowPreview({ render = true } = {}) {
  if (window.innerWidth < NARROW_COLLAPSE_WIDTH) {
    if (state.showsPreview && !narrowManualOverride) {
      narrowAutoHidden = true;
      state.showsPreview = false;
      if (render) {
        updatePreviewButton();
        renderSide();
      }
    }
  } else {
    narrowManualOverride = false;
    if (narrowAutoHidden) {
      narrowAutoHidden = false;
      state.showsPreview = true;
      if (render) {
        updatePreviewButton();
        renderSide();
      }
    }
  }
}
window.addEventListener("resize", () => {
  clearTimeout(sizeTimer);
  sizeTimer = setTimeout(reportSize, 300);
  applyPreviewWidth(state.previewWidth);
  checkNarrowPreview();
});
reportSize();

/// What's indexed of each kind under the chosen folders (the home's counts), guarded by monotonic sequence.
let indexedTimer = null;
function loadIndexed() {
  if (indexedTimer) return;
  indexedTimer = setTimeout(async () => {
    indexedTimer = null;
    const seq = ++indexedSeq;
    try {
      const reply = await ask({ op: "summaries" });
      if (seq !== indexedSeq) return;
      const kinds = {};
      for (const root of reply.roots || []) {
        for (const [kind, count] of Object.entries(root.kinds || {})) kinds[kind] = (kinds[kind] || 0) + count;
      }
      state.indexed = kinds;
      if (!isSearchActive() && state.info.folders.length) {
        $content.querySelector(".about")?.replaceWith(about());
      }
    } catch {
      // The home goes without the counts.
    }
  }, state.indexed ? 2000 : 0);
}

async function start() {
  infoRefreshInFlight = true;
  try {
    const [infoRes, historyRes] = await Promise.allSettled([
      invoke("window_info"),
      invoke("get_history"),
    ]);
    if (!sawHistoryEvent && historyRes.status === "fulfilled" && historyRes.value && typeof historyRes.value === "object") {
      const data = historyRes.value;
      state.history = {
        recent: Array.isArray(data.recent) ? data.recent : [],
        pinned: Array.isArray(data.pinned) ? data.pinned : [],
      };
    }
    if (infoRes.status === "fulfilled") {
      const info = infoRes.value;
      if (info) {
        state.info = { ...state.info, ...info };
        if (!sawStateEvent) state.app = info.state || {};
        if (typeof info.showsPreview === "boolean") state.showsPreview = info.showsPreview;
        if (info.previewWidth != null) applyPreviewWidth(info.previewWidth);
        if (info.search) {
          if (info.search.similarPath) {
            state.similar = {
              path: info.search.similarPath,
              title: nameOf(info.search.similarPath),
              kind: info.search.similarCode ? "code" : "doc",
              segmentId: info.search.similarSegmentId ?? null,
              code: Boolean(info.search.similarCode),
            };
            if (state.similar.code) state.filter = "code";
          } else {
            state.filter = info.search.kind || null;
            $query.value = info.search.query || "";
            state.query = $query.value;
            $("clear").hidden = !state.query;
          }
        }
      }
    } else {
      state.actionError = humanizeError(infoRes.reason, "Could not load DigUp status. Try restarting or opening Settings.");
    }
  } finally {
    started = true;
    infoRefreshInFlight = false;
  }
  checkNarrowPreview({ render: false });
  updatePreviewButton();
  render();
  loadIndexed();
  $query.focus();
  if (isSearchActive()) run({ immediate: true });
  ask({ op: "prewarm" }).catch(() => {});
  if (state.info.debugQuery != null) debugSearch(state.info.debugQuery);
}

// Debug runs (--debug-window): type the query in, and once the results and their pictures are in, report what the
// window shows ("" reports the home).
function debugSearch(query) {
  if (!query) {
    setTimeout(report, 1500);
    return;
  }
  debugPending = true;
  setQuery(query);
}

function report() {
  debugPending = false;
  // With --debug-settings, Settings opens as its button opens it, and Settings reports once its page is up.
  if (state.info.debugSettings) {
    setTimeout(() => $("settings").click(), 500);
    return;
  }
  // --debug-copy: the selected result on the clipboard, as Ctrl+C puts it.
  if (state.info.debugCopy && selectedHit()) {
    invoke("copy_file", { path: selectedHit().path })
      .then(() => "copied", (error) => `not copied: ${error}`)
      .then((copied) => invoke("debug_report", { report: { copied, path: selectedHit()?.path } }))
      .catch(() => {});
  }
  // Dev snapshots (window.html?big): the selected result's big preview, as Space shows it.
  if (new URLSearchParams(location.search).has("big")) toggleBig();
  setTimeout(() => {
    const thumbs = [...$content.querySelectorAll(".cell img")];
    const big = $side.querySelector(".frame img, .passage, .code-lines, .audio-moment, .placeholder");
    invoke("debug_report", {
      report: {
        window: true,
        query: $query.value,
        filter: state.filter,
        kinds: [...$kinds.querySelectorAll(".chip")].map((chip) => chip.textContent + (chip.classList.contains("selected") ? " (selected)" : "")),
        results: state.ranked.map((hit) => nameOf(hit.path)),
        weaker: state.weaker.length,
        columns: columns(),
        selected: state.selection && nameOf(state.selection),
        thumbnails: `${thumbs.filter((image) => image.complete && image.naturalWidth > 0).length} of ${thumbs.length} drawn`,
        preview: big && {
          what: big.className || big.tagName.toLowerCase(),
          loaded: big.tagName === "IMG" ? big.complete && big.naturalWidth > 0 : null,
          size: big.tagName === "IMG" ? `${big.naturalWidth}x${big.naturalHeight}` : null,
          text: big.tagName === "IMG" ? null : big.textContent.slice(0, 80),
        },
        facts: [...$side.querySelectorAll(".facts .title, .facts .folder, .facts .details, .why .reason span")].map((node) => node.textContent),
        home: $content.querySelector(".home") && [...$content.querySelectorAll(".about .line")].map((line) => line.textContent),
        status: [$("status-line").textContent, $("count").textContent],
      },
    }).catch(() => {});
  }, 1500);
}

start();
