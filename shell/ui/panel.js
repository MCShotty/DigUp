// The search panel of DigUp's Windows and Linux shell (tried out on the Mac first). Every keystroke shows keyword
// results at once (the last word as a prefix); once typing pauses for 120 ms the meaning results replace them (the
// query was embedded while you typed). Results far weaker than the best are folded under "N weaker matches". The
// helper (`digup search-service`) does the work; the Mac app's panel (Sources/DigUpApp/SearchPanel.swift) is the
// reference for how it behaves. results.js has what a result says.
"use strict";

const TYPING_PAUSE = 120;          // ms after the last keystroke until the meaning results show
const PREVIEW_DEBOUNCE = 45;       // ms debounce for heavy preview IPC during held arrow-key navigation
const ROWS_PER_GROUP = 6;
const FIELD_HEIGHT = 56;
const PANEL_HEIGHT = 480;
const BIG_HEIGHT = 640;            // the panel at its tallest, for the big preview
const WEAKER = "\u0000weaker";     // the selectable row that folds and unfolds the weaker matches
const LAUNCH_PIN_PREFIX = "\u0001pin:";
const LAUNCH_REC_PREFIX = "\u0001rec:";
// Wayland: the window fills the screen and this page places the panel (the shell's wayland.rs).
const fillsScreen = new URLSearchParams(location.search).has("fills");
// A group's name in the window's kind filters.
const FILTER_OF = {
  Apps: "apps", "Windows Settings": "settings", Screenshots: "screenshots", Images: "images",
  Documents: "documents", Video: "video", Audio: "audio", Code: "code",
};

const $ = (id) => document.getElementById(id);
const $panel = $("panel"), $query = $("query"), $body = $("body"), $list = $("list"), $preview = $("preview");
const $footer = $("footer"), $summary = $("summary"), $keys = $("keys"), $activity = $("activity");
const $loadingBar = $("loading-bar");

const state = {
  generation: 0,
  finalGeneration: -1,   // the generation whose meaning results are showing: late keyword results don't replace them
  timer: null,
  composing: false,
  input: "",             // last submitted field value: the input after compositionend is redundant
  phase: "empty",        // empty | launchpad | words | meaning | wordsOnly | codeHint | error
  loading: false,
  hasCode: true,         // code search has folders (the state's hasCode)
  roots: [],             // indexed roots for in:<folder> resolution & operator autocomplete
  text: "",              // what was searched (clean query without operators/code:)
  isCode: false,
  strong: [],
  weaker: [],
  groups: [],
  showWeaker: false,
  selection: null,       // a result's path, WEAKER, or launchpad item id
  navigated: false,      // the arrow keys or a click moved the selection since the last edit
  encoder: "stopped",
  height: FIELD_HEIGHT,
  searchError: null,
  actionError: null,
  warning: null,
  warningDismissed: false,
  totalMatches: null,
  lastMs: null,
  indexing: null,        // {done, total} while the index helper works through new files
  caveat: null,          // why results may be incomplete right now (the shell's status.rs)
  history: { recent: [], pinned: [] },
  launchpad: false,
  pdfPage: null,         // scrubbed PDF page for currently selected PDF hit
};
let debugPending = false;
let previewTimer = null;
let bigPreviewTimer = null;
let compEndTimer = null;
let justEndedComposition = false;
let copyFeedback = null;
let copyTimer = null;
let optionSeq = 0;
let currentPreviewText = null;

// Dynamic popovers & banners inside #panel (keeps minimal test DOMs compatible)
const $warningBanner = element("div", "warning-banner");
$warningBanner.hidden = true;
const $suggest = element("div", "suggest");
$suggest.hidden = true;
$suggest.setAttribute("role", "listbox");
$suggest.setAttribute("aria-label", "Search operator suggestions");
let suggestState = null; // { start, end, items, active }

if ($panel) {
  if (typeof $panel.insertBefore === "function" && $body && $body.parentNode === $panel) {
    $panel.insertBefore($warningBanner, $body);
    $panel.append($suggest);
  } else {
    $panel.append($warningBanner, $suggest);
  }
}

function setLoading(on) {
  state.loading = Boolean(on);
  if ($loadingBar) $loadingBar.hidden = !state.loading;
}

function isPinned(path) {
  return state.history.pinned.some((item) => sameFilePath(item.path, path));
}

function applyHistory(data) {
  if (!data || typeof data !== "object") return;
  const recent = Array.isArray(data.recent) ? data.recent : [];
  const pinned = Array.isArray(data.pinned) ? data.pinned : [];
  state.history = { recent, pinned };
  if (state.launchpad) {
    if (!recent.length && !pinned.length) closeLaunchpad();
    else render();
  } else if (state.phase !== "empty" && !state.searchError) {
    // Refresh pin badges in place without wiping selection.
    syncPinBadges();
  }
}

function syncPinBadges() {
  for (const rowEl of $list.querySelectorAll(".row[data-id]")) {
    const pinned = isPinned(rowEl.dataset.id);
    const titleEl = rowEl.querySelector(".row-title");
    if (!titleEl) continue;
    let star = titleEl.querySelector(".pin-star");
    if (pinned && !star) {
      star = element("span", "pin-star");
      star.innerHTML = iconSvg("starFilled");
      star.setAttribute("aria-label", "Pinned");
      titleEl.append(star);
    } else if (!pinned && star) {
      star.remove();
    }
  }
  const pinBtn = $preview.querySelector("[data-action='pin']");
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

function buildSearchRequest(parsed, { meaning, prefixLast = false }) {
  const req = {
    op: "search",
    q: parsed.cleanQuery,
    code: parsed.isCode,
    meaning,
    limit: 40,
  };
  if (prefixLast) req.prefix_last = true;
  if (!parsed.isCode && parsed.filter.kinds) req.kinds = parsed.filter.kinds;
  if (!parsed.isCode && parsed.filter.excluded_kinds) req.excluded_kinds = parsed.filter.excluded_kinds;
  if (parsed.filter.ext) req.ext = parsed.filter.ext;
  if (parsed.filter.excluded_ext) req.excluded_ext = parsed.filter.excluded_ext;
  if (parsed.filter.folder) req.folder = parsed.filter.folder;
  if (parsed.filter.excluded_folders) req.excluded_folders = parsed.filter.excluded_folders;
  if (parsed.filter.modified_after != null) req.modified_after = parsed.filter.modified_after;
  if (parsed.filter.modified_before != null) req.modified_before = parsed.filter.modified_before;
  if (parsed.filter.min_size != null) req.min_size = parsed.filter.min_size;
  if (parsed.filter.max_size != null) req.max_size = parsed.filter.max_size;
  if (parsed.sort) req.sort = parsed.sort;
  return req;
}

function queryChanged(event) {
  if (state.composing || event?.isComposing) return;
  if (event?.type === "input" && $query.value === state.input) return;
  state.input = $query.value;
  closeBig({ restoreFocus: false });
  const generation = ++state.generation;
  clearTimeout(state.timer);
  state.navigated = false;
  state.searchError = null;
  state.actionError = null;
  state.warning = null;
  state.warningDismissed = false;
  state.launchpad = false;
  state.pdfPage = null;

  updateSuggestions();

  const typed = $query.value.trim();
  const parsed = parseQueryOperators(typed, state.roots);
  const code = parsed.isCode;
  const text = parsed.cleanQuery;
  const filterOnly = !text && Boolean(
    parsed.filter.ext || parsed.filter.excluded_ext || parsed.filter.folder || parsed.filter.excluded_folders
    || parsed.filter.modified_after != null || parsed.filter.modified_before != null
    || parsed.filter.min_size != null || parsed.filter.max_size != null
    || (!code && (parsed.filter.kinds || parsed.filter.excluded_kinds)),
  );
  state.isCode = code;

  if (!typed || (code && !text && !filterOnly)) {
    setLoading(false);
    show({ hits: [], strong: 0 }, text, typed ? "codeHint" : "empty");
    return;
  }

  setLoading(true);
  if (filterOnly) {
    // Filter-only browse (e.g. `ext:pdf after:7d`): single query, no embed_ahead needed.
    ask(buildSearchRequest(parsed, { meaning: false }))
      .then((reply) => {
        if (generation !== state.generation) return;
        state.finalGeneration = generation;
        setLoading(false);
        show(reply, text, "meaning");
        if (debugPending) report();
      })
      .catch((error) => {
        if (generation === state.generation) {
          setLoading(false);
          failed(error, true);
        }
      });
    return;
  }

  // Words now. The last word is probably half-typed, so it matches as a prefix.
  ask(buildSearchRequest(parsed, { meaning: false, prefixLast: true }))
    .then((reply) => {
      if (generation === state.generation && state.finalGeneration !== generation) show(reply, text, "words");
    })
    .catch((error) => {
      if (generation === state.generation && state.finalGeneration !== generation) {
        clearTimeout(state.timer);
        setLoading(false);
        failed(error, true);
      }
    });
  // The meaning is embedded now, so its vector is ready when typing pauses: the pause is the whole wait.
  ask({ op: "embed_ahead", q: text, code }).catch(() => {});
  state.timer = setTimeout(() => {
    ask(buildSearchRequest(parsed, { meaning: true }))
      .then((reply) => {
        if (generation !== state.generation) return;
        state.finalGeneration = generation;
        setLoading(false);
        show(reply, text, reply.meaning ? "meaning" : "wordsOnly");
        if (debugPending) report();
      })
      .catch((error) => {
        if (generation === state.generation) {
          setLoading(false);
          failed(error, true);
        }
      });
  }, TYPING_PAUSE);
}

function show(reply, text, phase) {
  const hits = reply.hits || [];
  const strong = Math.min(reply.strong ?? hits.length, hits.length);
  state.text = text;
  state.phase = phase;
  state.searchError = null;
  state.warning = reply.warning || null;
  state.totalMatches = reply.total_matches ?? null;
  state.lastMs = formatSearchTiming(reply);
  state.strong = hits.slice(0, strong);
  state.weaker = hits.slice(strong);
  // Grouped by kind, the best hit's group first; code is one group with the room of all of them.
  const groups = new Map();
  for (const hit of state.strong) {
    const title = GROUP_OF[hit.kind] || "Files";
    if (!groups.has(title)) groups.set(title, []);
    groups.get(title).push(hit);
  }
  const perGroup = state.isCode ? ROWS_PER_GROUP * 3 : ROWS_PER_GROUP;
  state.groups = [...groups].map(([title, rows]) => ({ title, rows: rows.slice(0, perGroup), total: rows.length }));
  if (!state.navigated) state.showWeaker = false;
  // Follow the top hit until you pick something with the arrow keys.
  const ids = rowIDs();
  if (!state.navigated || !ids.includes(state.selection)) {
    state.selection = ids[0] ?? null;
    state.pdfPage = null;
  }
  render();
}

function failed(error, isSearch = false) {
  const message = humanizeError(error, isSearch
    ? "Search did not respond. Click Retry search to try again."
    : "That action could not be completed. Try again.");
  setLoading(false);
  if (isSearch) {
    state.searchError = message;
    // Clear stale results from an earlier query so the error + Retry CTA always surfaces for this query.
    state.strong = [];
    state.weaker = [];
    state.groups = [];
    state.selection = null;
    state.phase = "error";
    render();
    return;
  }
  state.actionError = message;
  renderWarning();
  renderFooter();
}

function retrySearch() {
  state.input = "";
  queryChanged();
  $query.focus();
}

function launchpadIDs() {
  return [
    ...state.history.pinned.slice(0, 8).map((_, idx) => `${LAUNCH_PIN_PREFIX}${idx}`),
    ...state.history.recent.slice(0, 8).map((_, idx) => `${LAUNCH_REC_PREFIX}${idx}`),
  ];
}

function rowIDs() {
  if (state.launchpad) return launchpadIDs();
  return [
    ...state.groups.flatMap((group) => group.rows.map((hit) => hit.path)),
    ...(state.weaker.length ? [WEAKER] : []),
    ...(state.showWeaker ? state.weaker.map((hit) => hit.path) : []),
  ];
}

function selectedHit() {
  if (state.launchpad) {
    if (typeof state.selection === "string" && state.selection.startsWith(LAUNCH_PIN_PREFIX)) {
      const idx = Number(state.selection.slice(LAUNCH_PIN_PREFIX.length));
      const pin = state.history.pinned[idx];
      if (pin) return { path: pin.path, kind: pin.kind || "doc", title: pin.title, segment_id: pin.segmentId, loc: pin.loc };
    }
    return null;
  }
  return [...state.strong, ...state.weaker].find((hit) => hit.path === state.selection) ?? null;
}

function selectedRecent() {
  if (!state.launchpad || typeof state.selection !== "string" || !state.selection.startsWith(LAUNCH_REC_PREFIX)) return null;
  const idx = Number(state.selection.slice(LAUNCH_REC_PREFIX.length));
  return state.history.recent[idx] || null;
}

/// In-place selection update: toggles `.selected` and `aria-selected` without rebuilding `$list`, so double-click
/// always fires on the same DOM node and keyboard navigation stays 60fps.
function select(id, { debouncePreview = false } = {}) {
  if (state.selection !== id) state.pdfPage = null;
  state.selection = id;
  let activeEl = null;
  for (const item of $list.querySelectorAll("[data-id]")) {
    const picked = item.dataset.id === id;
    item.classList.toggle("selected", picked);
    item.setAttribute("aria-selected", String(picked));
    if (picked) activeEl = item;
  }
  if (activeEl?.id) $query.setAttribute("aria-activedescendant", activeEl.id);
  else $query.removeAttribute("aria-activedescendant");
  activeEl?.scrollIntoView({ block: "nearest" });
  if ($big.hidden) {
    renderPreview({ debounceHeavy: debouncePreview });
  } else if (state.selection === WEAKER || !selectedHit()) {
    closeBig();
  } else {
    renderBig({ debounceHeavy: debouncePreview });
  }
  renderFooter();
}

function openLaunchpad() {
  const ids = launchpadIDs();
  if (!ids.length) return false;
  state.launchpad = true;
  state.phase = "launchpad";
  state.navigated = true;
  state.selection = ids[0];
  render();
  return true;
}

function closeLaunchpad() {
  if (!state.launchpad) return;
  state.launchpad = false;
  state.phase = "empty";
  state.navigated = false;
  state.selection = null;
  render();
}

function move(step) {
  if (state.phase === "empty" && !state.launchpad && step > 0) {
    openLaunchpad();
    return;
  }
  const ids = rowIDs();
  if (!ids.length) return;
  const index = ids.indexOf(state.selection);
  // Pressing Up at the very first result returns to typing mode instead of trapping Space/Ctrl+C.
  if (step < 0 && index <= 0) {
    if (state.launchpad) closeLaunchpad();
    else state.navigated = false;
    return;
  }
  const next = ids[Math.max(0, Math.min(ids.length - 1, (index < 0 ? -1 : index) + step))];
  state.navigated = true;
  collapseQuerySelection();
  select(next, { debouncePreview: true });
}

function toggleWeaker() {
  state.showWeaker = !state.showWeaker;
  state.navigated = true;
  state.selection = WEAKER;
  const fold = $list.querySelector(".weaker");
  const slot = $list.querySelector(".weaker-items");
  if (fold && slot) {
    const count = state.weaker.length;
    fold.classList.toggle("open", state.showWeaker);
    const label = state.showWeaker ? "Weaker matches" : `${count} weaker ${count === 1 ? "match" : "matches"}`;
    fold.setAttribute("aria-label", state.showWeaker ? "Hide weaker matches" : `Show ${label}`);
    fold.innerHTML = iconSvg("chevron");
    fold.append(label);
    slot.replaceChildren();
    if (state.showWeaker) {
      for (const hit of state.weaker) slot.append(row(hit));
    }
    select(WEAKER);
    return;
  }
  render();
}

function stopAllMedia() {
  stopPreviewMedia();
  closeBig({ restoreFocus: false });
}

function recordCurrentSearch() {
  const q = $query.value.trim();
  if (!q || state.launchpad) return;
  invoke("record_recent_search", { query: q, filter: null, code: state.isCode }).catch(() => {});
}

function openSelected() {
  const recent = selectedRecent();
  if (recent) {
    state.launchpad = false;
    const prefix = recent.code && !/^code:/i.test(recent.query) ? "code: " : "";
    $query.value = prefix + recent.query;
    state.input = "";
    queryChanged();
    return;
  }
  const hit = selectedHit();
  if (!hit) return;
  recordCurrentSearch();
  const overrides = hit.kind === "pdf" && state.pdfPage != null ? { page: state.pdfPage } : null;
  stopAllMedia();
  openResult(hit, overrides).catch(failed);
}

function revealSelected() {
  const hit = selectedHit();
  if (hit && hit.kind !== "setting") {
    stopAllMedia();
    invoke("reveal", { path: hit.path }).catch(failed);
  }
}

function findSimilarSelected() {
  const hit = selectedHit();
  if (!hit || hit.kind === "app" || hit.kind === "setting") return;
  openInWindow(null, {
    similarPath: hit.path,
    similarSegmentId: hit.segment_id ?? null,
    similarCode: hit.kind === "code",
  });
}

function togglePinSelected() {
  const hit = selectedHit();
  if (!hit || hit.kind === "setting") return;
  invoke("toggle_pin_file", {
    path: hit.path,
    kind: hit.kind,
    title: titleOf(hit),
    segmentId: hit.segment_id ?? null,
    loc: hit.loc ?? null,
  })
    .then((res) => {
      if (res?.history) applyHistory(res.history);
    })
    .catch((err) => flashCopyFeedback(false, humanizeError(err, "Could not update pin.")));
}

function copySelectedPath() {
  const hit = selectedHit();
  if (!hit) return;
  copyText(hit.path).then(
    () => flashCopyFeedback(true, hit.kind === "setting" ? "Copied URI" : "Copied path"),
    (err) => flashCopyFeedback(false, String(err)),
  );
}

function copySelectedText() {
  const hit = selectedHit();
  if (!hit) return;
  const text = currentPreviewText || (hit.excerpt || "").replace(/[«»]/g, "");
  if (!text) return;
  copyText(text).then(
    () => flashCopyFeedback(true, "Copied text"),
    (err) => flashCopyFeedback(false, String(err)),
  );
}

/// The same search in the window, for a bigger look (only one kind, or similar search handoff).
function openInWindow(kind, similar = null) {
  stopAllMedia();
  const args = { query: similar ? "" : $query.value.trim(), kind: kind ?? null };
  if (similar?.similarPath) {
    args.similarPath = similar.similarPath;
    args.similarSegmentId = similar.similarSegmentId ?? null;
    args.similarCode = Boolean(similar.similarCode);
  }
  invoke("open_window", args).catch(failed);
}

function flashCopyFeedback(ok, text) {
  clearTimeout(copyTimer);
  copyFeedback = { ok, text };
  renderFooter();
  copyTimer = setTimeout(() => {
    copyFeedback = null;
    renderFooter();
  }, 1800);
}

// MARK: Operator Autocomplete Popover (F1)

function updateSuggestions() {
  const cursor = $query.selectionStart ?? $query.value.length;
  const next = operatorSuggestions($query.value, cursor, state.roots, state.hasCode);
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
  state.input = "";
  queryChanged();
  $query.focus();
}

// MARK: Drawing

function targetHeight() {
  const empty = state.phase === "empty" && !state.searchError && !state.actionError && !state.launchpad;
  return empty ? FIELD_HEIGHT : $big.hidden ? PANEL_HEIGHT : BIG_HEIGHT;
}

/// The panel's height: the window's, or in a window that fills the screen the panel's own, whose place the shell is
/// told so that only the panel takes the pointer. Clamps on non-Wayland displays too so Big Preview never clips taskbar.
function fit() {
  const height = targetHeight();
  state.height = height;
  if (!fillsScreen) {
    const avail = (typeof screen !== "undefined" && screen?.availHeight) ? screen.availHeight : 720;
    const maxHeight = Math.max(FIELD_HEIGHT, avail - 180);
    invoke("panel_height", { height: Math.min(height, maxHeight) }).catch(() => {});
    return;
  }
  const maxHeight = Math.max(FIELD_HEIGHT, window.innerHeight - 32);
  const clamped = Math.min(height, maxHeight);
  const preferredTop = Math.max(16, Math.min(window.innerHeight * 0.16, 140));
  const top = Math.max(16, Math.min(preferredTop, window.innerHeight - clamped - 16));
  $panel.style.top = `${Math.round(top)}px`;
  $panel.style.height = `${Math.round(clamped)}px`;
  const rect = $panel.getBoundingClientRect();
  invoke("panel_area", { x: rect.left, y: rect.top, width: rect.width, height: rect.height }).catch(() => {});
}

if (fillsScreen) {
  document.documentElement.classList.add("fills-screen");
  window.addEventListener("resize", fit);
  fit();
}

function syncHeight() {
  const next = targetHeight();
  if (next !== state.height || fillsScreen) fit();
}

function renderWarning() {
  const showActionError = Boolean(state.actionError);
  const showWarn = showActionError || Boolean(state.warning && !state.warningDismissed && state.phase !== "empty");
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
    renderWarning();
    syncHeight();
  };
  $warningBanner.append(dismiss);
}

function render() {
  const empty = state.phase === "empty" && !state.searchError && !state.actionError && !state.launchpad;
  syncHeight();
  $body.hidden = empty;
  $footer.hidden = empty;
  $query.setAttribute("aria-expanded", String(!empty));
  renderWarning();
  if (empty) {
    stopPreviewMedia();
    $query.removeAttribute("aria-activedescendant");
    return;
  }
  renderList();
  if ($big.hidden) renderPreview();
  else renderBig();
  renderFooter();
}

function renderListSkeleton() {
  const wrap = element("div", "skeleton-list");
  wrap.setAttribute("role", "status");
  wrap.setAttribute("aria-label", "Searching");
  const widths = [
    ["66%", "42%"],
    ["58%", "52%"],
    ["74%", "38%"],
    ["62%", "48%"],
    ["54%", "40%"],
  ];
  for (const [wTitle, wSub] of widths) {
    const skRow = element("div", "skeleton-row");
    const thumb = element("div", "skeleton skeleton-thumb");
    const lines = element("div", "skeleton-lines");
    const line1 = element("div", "skeleton skeleton-line-title");
    line1.style.width = wTitle;
    const line2 = element("div", "skeleton skeleton-line-sub");
    line2.style.width = wSub;
    lines.append(line1, line2);
    skRow.append(thumb, lines);
    wrap.append(skRow);
  }
  return wrap;
}

function renderPreviewSkeleton() {
  const wrap = element("div", "skeleton-preview");
  wrap.setAttribute("aria-hidden", "true");
  const media = element("div", "skeleton skeleton-media");
  const factsSk = element("div", "skeleton-facts");
  factsSk.append(
    element("div", "skeleton skeleton-fact-title"),
    element("div", "skeleton skeleton-fact-line"),
  );
  wrap.append(media, factsSk);
  return wrap;
}

function renderLaunchpadList() {
  $list.replaceChildren();
  optionSeq = 0;
  const pinned = state.history.pinned.slice(0, 8);
  const recent = state.history.recent.slice(0, 8);
  $list.hidden = !pinned.length && !recent.length;
  if ($list.hidden) {
    $query.removeAttribute("aria-activedescendant");
    return;
  }
  if (pinned.length) {
    const grp = element("div");
    grp.setAttribute("role", "group");
    const hdr = element("div", "group-title", "Pinned files");
    hdr.id = "panel-grp-pinned";
    hdr.setAttribute("role", "presentation");
    grp.setAttribute("aria-labelledby", hdr.id);
    grp.append(hdr);
    pinned.forEach((pin, idx) => {
      const id = `${LAUNCH_PIN_PREFIX}${idx}`;
      const selected = state.selection === id;
      const item = element("div", "row" + (selected ? " selected" : ""));
      item.id = `panel-opt-${optionSeq++}`;
      item.dataset.id = id;
      item.setAttribute("role", "option");
      item.setAttribute("aria-selected", String(selected));
      item.append(kindIcon(pin.kind || "doc"));
      const text = element("div", "row-text");
      const title = element("div", "row-title");
      const name = element("span", "name", pin.title || nameOf(pin.path));
      name.dir = "auto";
      const star = element("span", "pin-star");
      star.innerHTML = iconSvg("starFilled");
      title.append(name, star);
      const sub = element("div", "row-sub", pin.exists === false ? "Missing file" : folderOf({ path: pin.path, kind: pin.kind || "doc" }));
      text.append(title, sub);
      item.append(text);
      item.onmousedown = (e) => e.preventDefault();
      item.onclick = () => { state.navigated = true; select(id); };
      item.ondblclick = () => { state.selection = id; openSelected(); };
      grp.append(item);
    });
    $list.append(grp);
  }
  if (recent.length) {
    const grp = element("div");
    grp.setAttribute("role", "group");
    const hdr = element("div", "group-title", "Recent searches");
    hdr.id = "panel-grp-recent";
    hdr.setAttribute("role", "presentation");
    grp.setAttribute("aria-labelledby", hdr.id);
    grp.append(hdr);
    recent.forEach((rec, idx) => {
      const id = `${LAUNCH_REC_PREFIX}${idx}`;
      const selected = state.selection === id;
      const item = element("div", "row" + (selected ? " selected" : ""));
      item.id = `panel-opt-${optionSeq++}`;
      item.dataset.id = id;
      item.setAttribute("role", "option");
      item.setAttribute("aria-selected", String(selected));
      const icon = element("div", "thumb icon");
      icon.innerHTML = iconSvg("clock");
      item.append(icon);
      const text = element("div", "row-text");
      const title = element("div", "row-title");
      const name = element("span", "name", rec.query);
      name.dir = "auto";
      title.append(name);
      if (rec.code) title.append(element("span", "badge", "code"));
      else if (rec.filter) title.append(element("span", "badge", rec.filter));
      text.append(title);
      item.append(text);
      item.onmousedown = (e) => e.preventDefault();
      item.onclick = () => { state.navigated = true; select(id); };
      item.ondblclick = () => { state.selection = id; openSelected(); };
      grp.append(item);
    });
    $list.append(grp);
  }
  const active = $list.querySelector(".selected");
  if (active?.id) $query.setAttribute("aria-activedescendant", active.id);
  else $query.removeAttribute("aria-activedescendant");
  active?.scrollIntoView({ block: "nearest" });
}

function renderList() {
  if (state.launchpad) {
    renderLaunchpadList();
    return;
  }
  $list.replaceChildren();
  optionSeq = 0;
  const nothing = !state.strong.length && !state.weaker.length;
  if (nothing) {
    $query.removeAttribute("aria-activedescendant");
    if (state.phase === "words") {
      $list.hidden = false;
      $list.append(renderListSkeleton());
    } else {
      $list.hidden = true;
    }
    return;
  }
  $list.hidden = false;
  state.groups.forEach((group, groupIdx) => {
    const grp = element("div");
    grp.setAttribute("role", "group");
    const hdr = element("div", "group-title", group.title);
    hdr.id = `panel-grp-${groupIdx}`;
    hdr.setAttribute("role", "presentation");
    grp.setAttribute("aria-labelledby", hdr.id);
    grp.append(hdr);
    for (const hit of group.rows) grp.append(row(hit));
    // More of this kind than the panel has room for: all of them in the window.
    if (group.total > group.rows.length && FILTER_OF[group.title]) {
      const moreWrap = element("div");
      moreWrap.setAttribute("role", "presentation");
      const more = element("button", "more", `Show all ${group.total} ${group.title.toLowerCase()}`);
      more.type = "button";
      more.tabIndex = -1;
      more.title = `Open in DigUp window (${MOD}O)`;
      more.onmousedown = (event) => event.preventDefault();
      more.onclick = () => openInWindow(FILTER_OF[group.title]);
      moreWrap.append(more);
      grp.append(moreWrap);
    }
    $list.append(grp);
  });
  if (state.weaker.length) {
    const count = state.weaker.length;
    const label = state.showWeaker ? "Weaker matches" : `${count} weaker ${count === 1 ? "match" : "matches"}`;
    const fold = element("div", "weaker" + (state.showWeaker ? " open" : "") + (state.selection === WEAKER ? " selected" : ""));
    fold.id = "panel-opt-weaker";
    fold.dataset.id = WEAKER;
    fold.setAttribute("role", "option");
    fold.setAttribute("aria-selected", String(state.selection === WEAKER));
    fold.setAttribute("aria-label", state.showWeaker ? "Hide weaker matches" : `Show ${label}`);
    fold.innerHTML = iconSvg("chevron");
    fold.append(label);
    fold.onmousedown = (event) => event.preventDefault();
    fold.onclick = toggleWeaker;
    $list.append(fold);
    const slot = element("div", "weaker-items");
    slot.setAttribute("role", "group");
    slot.setAttribute("aria-label", "Weaker matches");
    if (state.showWeaker) for (const hit of state.weaker) slot.append(row(hit));
    $list.append(slot);
  }
  const active = $list.querySelector(".selected");
  if (active?.id) $query.setAttribute("aria-activedescendant", active.id);
  else $query.removeAttribute("aria-activedescendant");
  active?.scrollIntoView({ block: "nearest" });
}

function row(hit) {
  const selected = state.selection === hit.path;
  const item = element("div", "row" + (selected ? " selected" : ""));
  item.id = `panel-opt-${optionSeq++}`;
  item.dataset.id = hit.path;
  item.setAttribute("role", "option");
  item.setAttribute("aria-selected", String(selected));
  item.append(thumbnail(hit));
  const text = element("div", "row-text");
  const title = element("div", "row-title");
  const name = element("span", "name", titleOf(hit));
  name.dir = "auto";
  title.append(name);
  if (isPinned(hit.path)) {
    const star = element("span", "pin-star");
    star.innerHTML = iconSvg("starFilled");
    star.setAttribute("aria-label", "Pinned");
    title.append(star);
  }
  const place = placeOf(hit);
  if (place) title.append(element("span", "badge", place));
  const dupText = duplicateBadgeText(hit);
  if (dupText) {
    const dupCount = duplicateCountOf(hit);
    const dup = element("span", "badge dup-badge", dupText);
    dup.title = `${dupCount} similar ${dupCount === 1 ? "file" : "files"} folded`;
    title.append(dup);
  }
  const sub = element("div", "row-sub");
  // The words found, where keyword search found them; else where the file is.
  if (hit.excerpt && hit.excerpt.includes("«")) {
    sub.dir = "auto";
    sub.innerHTML = marked(hit.excerpt);
  } else {
    sub.dataset.folderRow = "1";
    sub.textContent = folderOf(hit);
  }
  text.append(title, sub);
  item.append(text);
  item.onmousedown = (event) => event.preventDefault();
  item.onclick = () => {
    state.navigated = true;
    collapseQuerySelection();
    select(hit.path);
  };
  item.ondblclick = () => {
    state.selection = hit.path;
    openSelected();
  };
  return item;
}

/// A picture of the file for its row: the picture itself, a video's frame at the moment, a PDF's page; else its
/// kind's icon. All come small from the helper (a full-size photo per row would cost the web view hundreds of MB).
function thumbnail(hit) {
  if (hit.kind === "app" && hit.info?.icon) {
    const image = element("img", "thumb app-icon is-loading");
    image.alt = "";
    image.decoding = "async";
    image.loading = "lazy";
    image.onload = () => image.classList.remove("is-loading");
    image.onerror = () => image.replaceWith(kindIcon("app"));
    image.src = fileURL(hit.info.icon);
    return image;
  }
  const pixels = Math.round(36 * (window.devicePixelRatio || 1));
  const what = renderOf(hit);
  if (!what) return kindIcon(hit.kind);
  const image = element("img", "thumb is-loading");
  image.alt = "";
  image.decoding = "async";
  image.loading = "lazy";
  image.onload = () => image.classList.remove("is-loading");
  image.onerror = () => { if (image.isConnected) image.replaceWith(kindIcon(hit.kind)); };
  rendered(hit.path, what[0], what[1], pixels, hit.modified)
    .then((path) => { if (image.isConnected) image.src = fileURL(path); })
    .catch(() => { if (image.isConnected) image.replaceWith(kindIcon(hit.kind)); });
  return image;
}

function stopPreviewMedia() {
  clearTimeout(previewTimer);
  previewTimer = null;
  for (const media of $preview.querySelectorAll("video, audio")) {
    media.pause();
    media.removeAttribute("src");
    media.load();
  }
}

function kindPlaceholder(kind, muted = false) {
  const icon = element("div", "kind-placeholder" + (muted ? " muted" : ""));
  icon.innerHTML = iconSvg(kind);
  return icon;
}

function activePdfPage(hit) {
  if (!hit || hit.kind !== "pdf") return 1;
  return state.pdfPage ?? Math.max(1, Math.trunc(hit.loc ?? 1));
}

function pdfTotalPages(hit) {
  const n = Number(hit?.info?.pages || 0);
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
  else renderPreview();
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

function renderPreview({ debounceHeavy = false } = {}) {
  stopPreviewMedia();
  currentPreviewText = null;
  $preview.replaceChildren();
  if (state.launchpad) {
    const recent = selectedRecent();
    if (recent) {
      $preview.append(message(recent.query, "Recent search"));
      return;
    }
    const pinHit = selectedHit();
    if (pinHit) {
      $preview.append(picture(pinHit, { debounceHeavy }), facts(pinHit));
      return;
    }
    $preview.append(message("Pinned and recent", "Select an item to open or search."));
    return;
  }
  if (!state.strong.length && !state.weaker.length) {
    if (state.phase === "error" || state.searchError) {
      const box = element("div", "message");
      box.append(
        element("strong", "", "Search failed"),
        element("span", "error-detail", state.searchError || "Search did not respond. Click Retry search to try again."),
      );
      const retry = element("button", "primary", "Retry search");
      retry.type = "button";
      retry.onmousedown = (e) => e.preventDefault();
      retry.onclick = retrySearch;
      box.append(retry);
      $preview.append(box);
    } else if (state.isCode && !state.hasCode) {
      $preview.append(message("Code search is off", "Choose code folders in Settings to search code."));
    } else if (state.phase === "codeHint") {
      $preview.append(message("Search code", "Describe what the code does or type a symbol name."));
    } else if (state.phase === "words") {
      $preview.append(renderPreviewSkeleton());
    } else if (state.indexing) {
      const { done, total } = state.indexing;
      $preview.append(message("No matches", `Still indexing (${done} of ${total} files).`));
    } else if (state.isCode) {
      $preview.append(message("No matches", "Try describing what the code does or a symbol name."));
    } else {
      $preview.append(message("No matches", "Try different words or describe what is in the file."));
    }
    return;
  }
  if (state.selection === WEAKER) {
    const count = state.weaker.length;
    $preview.append(message(state.showWeaker ? "Weaker matches" : `${count} weaker ${count === 1 ? "match" : "matches"}`,
      "Lower relevance than the matches above."));
    return;
  }
  const hit = selectedHit();
  if (!hit) return;
  $preview.append(picture(hit, { debounceHeavy }), facts(hit));
}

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

/// The big picture: the photo or screenshot, the frame at the moment (it plays from there), the page, what's heard
/// at the moment, or the passage that matched.
function picture(hit, { full = false, debounceHeavy = false } = {}) {
  const frame = element("div", "picture");
  const image = element("img", "is-loading");
  image.alt = "";
  image.decoding = "async";
  image.onload = () => image.classList.remove("is-loading");
  frame.append(image);
  switch (hit.kind) {
    case "app": {
      if (hit.info?.icon) {
        image.classList.add("app-icon");
        image.onerror = () => { if (frame.isConnected) frame.replaceChildren(kindPlaceholder("app")); };
        image.src = fileURL(hit.info.icon);
        return frame;
      }
      frame.replaceChildren(kindPlaceholder("app"));
      return frame;
    }
    case "setting": {
      frame.replaceChildren(kindPlaceholder("setting"));
      return frame;
    }
    case "image":
    case "screenshot": {
      image.onerror = () => { if (frame.isConnected) frame.replaceChildren(kindPlaceholder(hit.kind, true)); };
      if (SHOWN_AS_IS.has(extensionOf(hit.path))) {
        image.src = fileURL(hit.path);
      } else {
        const pixels = full ? 1600 : 1024;
        const cached = peekRender(hit.path, "image", null, pixels, hit.modified);
        const load = () => {
          rendered(hit.path, "image", null, pixels, hit.modified)
            .then((path) => { if (image.isConnected) image.src = fileURL(path); })
            .catch(() => { if (frame.isConnected) frame.replaceChildren(kindPlaceholder(hit.kind, true)); });
        };
        scheduleHeavy(debounceHeavy && !cached, load, full);
      }
      return frame;
    }
    case "pdf": {
      const page = activePdfPage(hit);
      const pixels = full ? 1600 : 1024;
      image.onerror = () => { if (frame.isConnected) frame.replaceChildren(kindPlaceholder("pdf", true)); };
      const cached = peekRender(hit.path, "pdf", page, pixels, hit.modified);
      const load = () => {
        rendered(hit.path, "pdf", page, pixels, hit.modified)
          .then((path) => { if (image.isConnected) image.src = fileURL(path); })
          .catch(() => { if (frame.isConnected) frame.replaceChildren(kindPlaceholder("pdf", true)); });
      };
      scheduleHeavy(debounceHeavy && !cached, load, full);
      if (!full) {
        const scrubber = makePdfScrubber(hit);
        if (scrubber) frame.append(scrubber);
      }
      return frame;
    }
    case "video": {
      // The frame at the moment, its time on it; activating plays the video from there.
      // Use hit.loc ?? 0.5 for thumbnail render (matches renderOf cache key & avoids black frame 0), hit.loc ?? 0 for playback.
      const thumbAt = hit.loc ?? 0.5;
      const playAt = hit.loc ?? 0;
      const moment = element("button", "moment");
      moment.type = "button";
      moment.title = `Play from ${clock(playAt)}`;
      moment.setAttribute("aria-label", moment.title);
      moment.onmousedown = (e) => e.preventDefault();
      const play = element("span", "play");
      play.setAttribute("aria-hidden", "true");
      play.innerHTML = iconSvg("play");
      const showFallback = () => {
        if (!moment.isConnected) return;
        moment.classList.add("fallback-shown");
        image.remove();
        if (!moment.querySelector(".kind-placeholder")) moment.prepend(kindPlaceholder("video", true));
      };
      image.onerror = showFallback;
      moment.append(image, play, element("span", "at", clock(playAt)));
      frame.replaceChildren(moment);
      const cached = peekRender(hit.path, "video", thumbAt, 1024, hit.modified);
      const load = () => {
        rendered(hit.path, "video", thumbAt, 1024, hit.modified)
          .then((path) => { if (image.isConnected) image.src = fileURL(path); })
          .catch(showFallback);
      };
      scheduleHeavy(debounceHeavy && !cached, load, full);
      moment.onclick = () => {
        const video = element("video");
        video.src = `${fileURL(hit.path)}#t=${playAt}`;
        video.controls = true;
        video.autoplay = true;
        frame.replaceChildren(video);
      };
      return frame;
    }
    case "audio": {
      const audio = element("div", "audio-picture");
      audio.innerHTML = iconSvg("audio");
      const player = element("audio");
      player.src = `${fileURL(hit.path)}#t=${hit.loc ?? 0}`;
      player.controls = true;
      player.preload = "metadata";
      audio.append(player);
      frame.replaceChildren(audio);
      return frame;
    }
    default: {
      const passage = element("div", "passage" + (hit.kind === "code" ? " code" : ""));
      const found = foundWords(hit.excerpt);
      const renderPassage = (raw) => {
        currentPreviewText = raw;
        const codeMode = hit.kind === "code" || state.isCode;
        const shown = full || hit.kind === "code" ? raw : passageAround(raw, [...found, ...queryWords(state.text, codeMode)]);
        passage.dir = hit.kind === "code" ? "ltr" : (isRightToLeft(shown) ? "rtl" : "ltr");
        passage.innerHTML = highlighted(shown, state.text, found, codeMode);
      };
      renderPassage((hit.excerpt ?? "").replace(/[«»]/g, ""));
      if (hit.segment_id != null) {
        const load = () => {
          ask({ op: "text", segment: hit.segment_id, code: hit.kind === "code" || state.isCode })
            .then((reply) => { if (reply?.text && passage.isConnected) renderPassage(reply.text); })
            .catch(() => {});
        };
        scheduleHeavy(debounceHeavy, load, full);
      }
      return passage;
    }
  }
}

function facts(hit) {
  const box = element("div", "facts");
  const title = element("div", "title", titleOf(hit));
  title.dir = "auto";
  title.title = titleOf(hit);
  const folder = element("div", "line", folderOf(hit));
  folder.title = folderOf(hit);
  box.append(title, folder, element("div", "line", details(hit)));
  if (!state.launchpad) {
    const reason = element("div", "reason");
    reason.innerHTML = matchedMeaning(hit) ? iconSvg("found") : iconSvg("words");
    reason.append(element("span", "", reasonOf(hit)));
    box.append(reason);
    if (hit.excerpt && hit.excerpt.includes("«") && hit.kind !== "doc" && hit.kind !== "code") {
      const words = element("div", "reason-text");
      words.dir = "auto";
      words.innerHTML = marked(hit.excerpt);
      box.append(words);
    }
  }
  const buttons = element("div", "buttons");
  const pdfPage = hit.kind === "pdf" ? activePdfPage(hit) : 1;
  const open = element("button", "primary", openLabelOf(hit, pdfPage));
  open.type = "button";
  open.onmousedown = (e) => e.preventDefault();
  open.onclick = openSelected;
  buttons.append(open);
  if (hit.kind !== "setting") {
    const reveal = element("button", "", `Show in ${FILE_MANAGER}`);
    reveal.type = "button";
    reveal.onmousedown = (e) => e.preventDefault();
    reveal.onclick = revealSelected;
    buttons.append(reveal);

    const copyPathBtn = element("button", "icon-btn");
    copyPathBtn.type = "button";
    copyPathBtn.innerHTML = iconSvg("copy");
    copyPathBtn.title = `Copy path (${MOD_SHIFT}C)`;
    copyPathBtn.setAttribute("aria-label", "Copy path");
    copyPathBtn.onmousedown = (e) => e.preventDefault();
    copyPathBtn.onclick = copySelectedPath;
    buttons.append(copyPathBtn);

    const hasCopyableText = hit.kind === "doc" || hit.kind === "code" || hit.segment === "ocr" || Boolean(hit.excerpt);
    if (hasCopyableText) {
      const copyTextBtn = element("button", "", "Copy text");
      copyTextBtn.type = "button";
      copyTextBtn.title = "Copy matched text";
      copyTextBtn.onmousedown = (e) => e.preventDefault();
      copyTextBtn.onclick = copySelectedText;
      buttons.append(copyTextBtn);
    }

    if (hit.kind !== "app") {
      const similarBtn = element("button", "icon-btn");
      similarBtn.type = "button";
      similarBtn.innerHTML = iconSvg("similar");
      similarBtn.title = `Find similar (${MOD_SHIFT}S)`;
      similarBtn.setAttribute("aria-label", "Find similar files");
      similarBtn.onmousedown = (e) => e.preventDefault();
      similarBtn.onclick = findSimilarSelected;
      buttons.append(similarBtn);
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
    pinBtn.onclick = togglePinSelected;
    buttons.append(pinBtn);
  }
  box.append(buttons);
  const dupPaths = duplicatePathsOf(hit);
  if (dupPaths.length) {
    const dupDetails = element("details", "dup-details");
    const dupCount = duplicateCountOf(hit) || dupPaths.length;
    dupDetails.append(element("summary", "", `${dupCount} similar ${dupCount === 1 ? "file" : "files"} folded`));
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
    dupDetails.append(list);
    box.append(dupDetails);
  }
  return box;
}

function renderFooter() {
  const strong = state.strong.length, weaker = state.weaker.length;
  $summary.classList.remove("error", "copied");
  $summary.replaceChildren();
  $summary.title = "";
  if (copyFeedback) {
    $summary.textContent = copyFeedback.text;
    $summary.classList.add(copyFeedback.ok ? "copied" : "error");
  } else if (state.searchError) {
    $summary.textContent = `Search failed: ${state.searchError}`;
    $summary.classList.add("error");
  } else if (state.launchpad) {
    const total = state.history.pinned.length + state.history.recent.length;
    $summary.textContent = `${total} saved ${total === 1 ? "item" : "items"}`;
  } else if (state.phase === "words") {
    const mode = element("span", "badge-warn warming");
    mode.append(element("span", "live-dot"), "Keywords only");
    const txt = element("span", "summary-text",
      state.encoder === "starting" ? "Getting search by meaning ready" : "Searching by meaning");
    $summary.append(mode, txt);
  } else if (state.phase === "wordsOnly") {
    const mode = element("span", "badge-warn", "Keywords only");
    $summary.append(mode, element("span", "summary-text", "Search by meaning unavailable"));
  } else if (state.phase === "codeHint") {
    $summary.textContent = "Search code";
  } else {
    const countPart = state.totalMatches != null && state.totalMatches > strong
      ? `${strong} of ${state.totalMatches.toLocaleString()}`
      : `${strong} ${strong === 1 ? "result" : "results"}`;
    const parts = [countPart + (weaker ? ` · ${weaker} weaker` : "")];
    if (state.lastMs) {
      parts.push(state.lastMs.label);
      $summary.title = state.lastMs.tooltip;
    }
    $summary.append(element("span", "summary-text", parts.join(" · ")));
    if (state.caveat && !state.isCode) {
      const cav = element("span", "badge-warn caveat-pill", state.caveat);
      cav.title = state.caveat;
      $summary.append(cav);
    }
  }

  const hit = selectedHit();
  if (state.launchpad) {
    $keys.textContent = `${ENTER_KEY} Open   Esc Close`;
  } else if (state.selection === WEAKER) {
    $keys.textContent = `${ENTER_KEY} Toggle   ${MOD}O Window`;
  } else if (!hit) {
    $keys.textContent = `${MOD}O Window   Esc Close`;
  } else if (hit.kind === "setting") {
    $keys.textContent = `${ENTER_KEY} Open   ${MOD}C Copy URI`;
  } else {
    $keys.textContent = `${ENTER_KEY} Open   ${MOD}${ENTER_KEY} ${FILE_MANAGER}   Space Preview`;
  }
}

// MARK: The big preview (Space, as Quick Look on the Mac)

const $big = element("div", "big");
$big.hidden = true;
$big.tabIndex = -1;
$big.setAttribute("role", "dialog");
$big.setAttribute("aria-modal", "true");
$big.setAttribute("aria-label", "Preview");
$panel.append($big);

function stopBigMedia() {
  clearTimeout(bigPreviewTimer);
  bigPreviewTimer = null;
  for (const media of $big.querySelectorAll("video, audio")) {
    media.pause();
    media.removeAttribute("src");
    media.load();
  }
}

/// Space, once a result is chosen with the arrows or a click: the panel at its tallest with the result over all of
/// it, a video playing from its moment. Space or Esc puts it away; the arrows go on through the results under it.
function toggleBig() {
  if (!$big.hidden) return closeBig();
  if (!selectedHit()) return;
  closeSuggest();
  stopPreviewMedia();
  $big.hidden = false;
  renderBig();
  syncHeight();
  $big.focus();
}

function closeBig({ restoreFocus = true } = {}) {
  if ($big.hidden) return;
  stopBigMedia();
  $big.hidden = true;
  $big.replaceChildren();   // its video or sound stops with it
  syncHeight();
  if (state.phase !== "empty" && !state.searchError) renderPreview();
  if (restoreFocus) $query.focus();
}

function renderBig({ debounceHeavy = false } = {}) {
  stopBigMedia();
  const hit = selectedHit();
  if (!hit) return closeBig();
  const hadFocus = document.activeElement === $big || $big.contains(document.activeElement);
  const head = element("div", "head");
  const title = element("div", "title");
  const name = element("span", "name", titleOf(hit));
  name.id = "panel-big-title";
  name.dir = "auto";
  $big.setAttribute("aria-labelledby", name.id);
  title.append(name);
  const place = hit.kind === "pdf" ? `p. ${activePdfPage(hit)}` : placeOf(hit);
  if (place) title.append(element("span", "place", place));
  head.append(title);
  if (hit.kind === "pdf") {
    const scrubber = makePdfScrubber(hit);
    if (scrubber) head.append(scrubber);
  }
  const pdfPage = hit.kind === "pdf" ? activePdfPage(hit) : 1;
  const opening = element("button", "primary", openLabelOf(hit, pdfPage));
  opening.type = "button";
  opening.onmousedown = (e) => e.preventDefault();
  opening.onclick = () => { closeBig({ restoreFocus: false }); openSelected(); };
  const close = element("button", "close");
  close.type = "button";
  close.innerHTML = iconSvg("close");
  close.title = "Close (Space or Esc)";
  close.setAttribute("aria-label", "Close preview");
  close.onmousedown = (e) => e.preventDefault();
  close.onclick = () => closeBig();
  head.append(opening, close);

  let view;
  const isText = hit.kind === "doc" || hit.kind === "code" || hit.segment === "chunk";
  if (hit.kind === "video") {
    view = element("video");
    view.src = `${fileURL(hit.path)}#t=${hit.loc ?? 0}`;
    view.controls = true;
    view.autoplay = true;
  } else {
    view = picture(hit, { full: true, debounceHeavy });
  }
  const box = element("div", "view" + (isText ? " text" : ""));
  box.append(view);
  $big.replaceChildren(head, box);
  if (hadFocus) $big.focus();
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

function message(title, text) {
  const box = element("div", "message");
  box.append(element("strong", "", title), element("span", "", text));
  return box;
}

// MARK: Keys and events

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
$query.addEventListener("mousedown", () => { state.navigated = false; });
$query.addEventListener("click", () => {
  state.navigated = false;
  updateSuggestions();
});
$query.addEventListener("select", () => { state.navigated = false; });
$query.addEventListener("keydown", (event) => {
  const modifier = isMac ? event.metaKey : event.ctrlKey;
  if ((modifier && event.key.toLowerCase() === "a")
      || (event.shiftKey && ["ArrowLeft", "ArrowRight", "Home", "End"].includes(event.key))
      || (!event.altKey && !modifier && ["ArrowLeft", "ArrowRight", "Home", "End"].includes(event.key))) {
    state.navigated = false;
  }
});
$query.addEventListener("keyup", (event) => {
  if (["ArrowLeft", "ArrowRight", "Home", "End"].includes(event.key)) {
    updateSuggestions();
  }
});

document.addEventListener("keydown", (event) => {
  if (state.composing || event.isComposing || event.key === "Process" || event.keyCode === 229) return;
  if (justEndedComposition && (event.key === "Enter" || event.key === "Escape")) return;

  // Trap Tab inside Big Preview dialog so background UI stays unreachable.
  if (!$big.hidden && event.key === "Tab") {
    trapFocusInBig(event);
    return;
  }

  // Operator autocomplete popover navigation when visible.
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
  const onMedia = isMediaTarget(event.target);
  const onControl = isControlTarget(event.target);
  const plain = !event.altKey && !event.shiftKey && !event.ctrlKey && !event.metaKey;

  if (modifier && event.shiftKey && !event.altKey) {
    const lower = event.key.toLowerCase();
    if (lower === "s" && selectedHit()) {
      event.preventDefault();
      findSimilarSelected();
      return;
    }
    if (lower === "c" && selectedHit()) {
      event.preventDefault();
      copySelectedPath();
      return;
    }
  }

  switch (event.key) {
    case "Escape":
      event.preventDefault();
      if (!$big.hidden) closeBig();
      else if (state.launchpad) closeLaunchpad();
      else {
        stopAllMedia();
        closeSuggest();
        invoke("hide_panel").catch(() => {});
      }
      break;
    case " ":
      // Let focused buttons and media players handle Space natively.
      if (onMedia || onControl) return;
      // After the arrows or a click: the big preview (or the weaker matches' fold). While typing: a space.
      if (event.altKey || event.shiftKey || modifier || !(state.navigated || !$big.hidden) || !state.selection) return;
      event.preventDefault();
      if (state.selection === WEAKER) toggleWeaker();
      else toggleBig();
      break;
    case "ArrowDown":
    case "ArrowUp":
      if (onMedia || event.altKey || event.shiftKey || modifier) return;
      event.preventDefault();
      move(event.key === "ArrowDown" ? 1 : -1);
      break;
    case "[":
    case "]":
      if (plain && !onMedia && !onControl && (!$big.hidden || state.navigated) && selectedHit()?.kind === "pdf") {
        event.preventDefault();
        stepPdfPage(event.key === "]" ? 1 : -1);
        return;
      }
      break;
    case "Enter":
      // Let focused buttons (Open, Show in Explorer, Retry, Close) and media controls activate natively.
      if (onMedia || onControl) return;
      if (!state.selection) return;
      event.preventDefault();
      closeBig({ restoreFocus: false });
      if (modifier) revealSelected();
      else if (state.selection === WEAKER) toggleWeaker();
      else openSelected();
      break;
    case "c":
    case "C":
      if (!modifier || event.altKey || event.shiftKey || state.selection === WEAKER) return;
      copyResult(event, selectedHit(), state.navigated, flashCopyFeedback);
      break;
    case "d":
    case "D":
      if (!modifier || event.altKey || event.shiftKey || state.selection === WEAKER) return;
      if (!selectedHit()) return;
      event.preventDefault();
      togglePinSelected();
      break;
    case "o":
    case "O":
      if (!modifier || event.altKey || event.shiftKey) return;
      event.preventDefault();
      openInWindow();
      break;
  }

  // Typing anywhere redirects to #query when Big Preview is closed (never mutate query behind modal).
  if ($big.hidden && event.key.length === 1 && event.key !== " " && !onMedia && !onControl
      && !event.ctrlKey && !event.metaKey && !event.altKey
      && document.activeElement !== $query && !window.getSelection()?.toString()) {
    $query.focus();
  }
});

window.addEventListener("blur", () => {
  stopAllMedia();
  closeSuggest();
  state.composing = false;
  justEndedComposition = false;
});

document.addEventListener("visibilitychange", () => {
  if (document.hidden) {
    stopAllMedia();
    closeSuggest();
  }
});

window.addEventListener("digup-home-ready", () => {
  if (state.phase === "empty") return;
  for (const rowEl of $list.querySelectorAll("[data-id]")) {
    const hit = [...state.strong, ...state.weaker].find((item) => item.path === rowEl.dataset.id);
    const sub = rowEl.querySelector("[data-folder-row]");
    if (hit && sub) sub.textContent = folderOf(hit);
  }
  const hit = selectedHit();
  const factLine = $preview.querySelector(".facts .line");
  if (hit && factLine) {
    factLine.textContent = folderOf(hit);
    factLine.title = folderOf(hit);
  }
});

tauri.event.listen("panel-shown", () => {
  closeBig({ restoreFocus: false });
  closeSuggest();
  state.composing = false;
  justEndedComposition = false;
  state.navigated = false;
  // Like Spotlight: the last query, selected.
  $query.focus();
  $query.select();
  ask({ op: "prewarm" }).catch(() => {});
});

tauri.event.listen("panel-hidden", () => {
  stopAllMedia();
  closeSuggest();
  state.composing = false;
  justEndedComposition = false;
});

tauri.event.listen("history-changed", ({ payload }) => applyHistory(payload));

tauri.event.listen("helper", ({ payload }) => {
  const { from, event } = payload;
  if (from === "search") {
    if (event.event === "ready" || event.event === "exit" || event.event === "ended") {
      clearRenders();
    }
    if (event.event === "encoder") {
      state.encoder = event.state;
      if (state.phase !== "empty") renderFooter();
    }
  }
});

/// Indexing and the model, from the shell: a badge beside the field while results may be incomplete ("Indexing 42%"),
/// as the Mac's panel has, with its progress as a ring.
function showState(app) {
  if (!app || typeof app !== "object") return;
  state.indexing = app.indexing || null;
  state.hasCode = app.hasCode !== false;
  state.caveat = app.caveat || null;
  if (Array.isArray(app.folders)) state.roots = app.folders;
  $activity.hidden = !app.badge;
  if (app.badge) {
    const rawProg = Number(app.progress);
    const hasProg = app.progress != null && Number.isFinite(rawProg);
    const length = 2 * Math.PI * 4.6, done = hasProg ? Math.max(0.02, Math.min(1, rawProg)) : 0;
    $activity.innerHTML = !hasProg ? "" : `<svg viewBox="0 0 12 12"><circle class="track" cx="6" cy="6" `
      + `r="4.6"/><circle class="done" cx="6" cy="6" r="4.6" stroke-dasharray="${(length * done).toFixed(2)} ${length.toFixed(2)}"/></svg>`;
    $activity.append(app.badge);
    $activity.title = app.line || "";
  }
  if (state.phase === "empty") return;
  renderFooter();
  if (!state.strong.length && !state.weaker.length) renderPreview();   // "Nothing yet": still indexing
}

tauri.event.listen("state", ({ payload }) => showState(payload));
invoke("app_state").then(showState).catch(() => {});
invoke("get_history").then(applyHistory).catch(() => {});

// Debug runs (--debug-query): type the query in, and once the meaning results and their pictures are in, report
// what the panel shows.
function debugSearch(query) {
  if (typeof query !== "string" || !query) return;
  debugPending = true;
  $query.value = query;
  queryChanged();
}
invoke("debug_query").then(debugSearch).catch(() => {});
tauri.event.listen("debug-query", ({ payload }) => debugSearch(payload));   // after setup's first index

function report() {
  debugPending = false;
  // Dev snapshots (index.html?big): the selected result's big preview, as Space shows it.
  if (new URLSearchParams(location.search).has("big")) toggleBig();
  setTimeout(async () => {
    const big = $preview.querySelector("img, video, audio, .passage");
    const media = big && (big.tagName === "AUDIO" || big.tagName === "VIDEO");
    // A sound or a video plays through GStreamer on Linux: wait until it has read the file's metadata, or failed.
    if (media && big.readyState < 1 && !big.error) {
      await new Promise((resolve) => {
        big.addEventListener("loadedmetadata", resolve, { once: true });
        big.addEventListener("error", resolve, { once: true });
        setTimeout(resolve, 30000);
      });
    }
    const thumbs = [...$list.querySelectorAll("img.thumb")];
    invoke("debug_report", {
      report: {
        query: $query.value,
        phase: state.phase,
        groups: state.groups.map((group) => ({ title: group.title, rows: group.rows.map((hit) => nameOf(hit.path)) })),
        weaker: state.weaker.length,
        selected: state.selection && nameOf(state.selection),
        preview: big && {
          tag: big.tagName.toLowerCase(),
          loaded: big.tagName === "IMG" ? big.complete && big.naturalWidth > 0 : media ? big.readyState >= 1 : null,
          error: media && big.error ? big.error.code : null,
          size: big.tagName === "IMG" ? `${big.naturalWidth}x${big.naturalHeight}` : null,
          text: big.classList.contains("passage") ? big.textContent.slice(0, 80) : null,
        },
        thumbnails: `${thumbs.filter((image) => image.complete && image.naturalWidth > 0).length} of ${thumbs.length} drawn`,
        facts: [...$preview.querySelectorAll(".facts .title, .facts .line, .reason span")].map((node) => node.textContent),
        footer: [$summary.textContent, $keys.textContent],
      },
    }).catch(() => {});
  }, 1500);
}
