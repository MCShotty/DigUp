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
const BIG_HEIGHT = 640;   // the panel at its tallest, for the big preview
const WEAKER = "\u0000weaker";     // the selectable row that folds and unfolds the weaker matches
// Wayland: the window fills the screen and this page places the panel (the shell's wayland.rs).
const fillsScreen = new URLSearchParams(location.search).has("fills");
// A group's name in the window's kind filters.
const FILTER_OF = { Apps: "apps", "Windows Settings": "settings", Screenshots: "screenshots", Images: "images",
                    Documents: "documents", Video: "video", Audio: "audio" };

const $ = (id) => document.getElementById(id);
const $panel = $("panel"), $query = $("query"), $body = $("body"), $list = $("list"), $preview = $("preview");
const $footer = $("footer"), $summary = $("summary"), $keys = $("keys"), $activity = $("activity");

const state = {
  generation: 0,
  finalGeneration: -1,   // the generation whose meaning results are showing: late keyword results don't replace them
  timer: null,
  composing: false,
  input: "",              // last submitted field value: the input after compositionend is redundant
  phase: "empty",        // empty | words | meaning | wordsOnly | codeHint | error
  hasCode: true,         // code search has folders (the state's hasCode)
  text: "",              // what was searched (without "code:")
  isCode: false,
  strong: [],
  weaker: [],
  groups: [],
  showWeaker: false,
  selection: null,       // a result's path, or WEAKER
  navigated: false,      // the arrow keys or a click moved the selection since the last edit
  encoder: "stopped",
  height: FIELD_HEIGHT,
  error: null,
  indexing: null,        // {done, total} while the index helper works through new files
  caveat: null,          // why results may be incomplete right now (the shell's status.rs)
};
let debugPending = false;
let previewTimer = null;
let copyFeedback = null;
let copyTimer = null;
let optionSeq = 0;

// MARK: Searching

function queryChanged(event) {
  if (state.composing || event?.isComposing) return;
  if (event?.type === "input" && $query.value === state.input) return;
  state.input = $query.value;
  closeBig();
  const generation = ++state.generation;
  clearTimeout(state.timer);
  state.navigated = false;
  state.error = null;
  const typed = $query.value.trim();
  const code = /^code:/i.test(typed);
  const text = code ? typed.slice(5).trim() : typed;
  state.isCode = code;
  if (!typed || (code && !text)) {
    show({ hits: [], strong: 0 }, text, typed ? "codeHint" : "empty");
    return;
  }
  // Words now. The last word is probably half-typed, so it matches as a prefix.
  ask({ op: "search", q: text, code, meaning: false, prefix_last: true, limit: 40 })
    .then((reply) => {
      if (generation === state.generation && state.finalGeneration !== generation) show(reply, text, "words");
    })
    .catch((error) => {
      if (generation === state.generation && state.finalGeneration !== generation) failed(error, true);
    });
  // The meaning is embedded now, so its vector is ready when typing pauses: the pause is the whole wait.
  ask({ op: "embed_ahead", q: text, code }).catch(() => {});
  state.timer = setTimeout(() => {
    ask({ op: "search", q: text, code, meaning: true, limit: 40 })
      .then((reply) => {
        if (generation !== state.generation) return;
        state.finalGeneration = generation;
        show(reply, text, reply.meaning ? "meaning" : "wordsOnly");
        if (debugPending) report();
      })
      .catch((error) => { if (generation === state.generation) failed(error, true); });
  }, TYPING_PAUSE);
}

function show(reply, text, phase) {
  const hits = reply.hits || [];
  const strong = Math.min(reply.strong ?? hits.length, hits.length);
  state.text = text;
  state.phase = phase;
  state.error = null;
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
  if (!state.navigated || !ids.includes(state.selection)) state.selection = ids[0] ?? null;
  render();
}

function failed(error, isSearch = false) {
  state.error = String(error);
  const noHits = !state.strong.length && !state.weaker.length;
  if (isSearch && noHits) {
    state.phase = "error";
    render();
    return;
  }
  if (state.phase === "empty") {
    render();
    return;
  }
  renderFooter();
}

function retrySearch() {
  state.input = "";
  queryChanged();
}

function rowIDs() {
  return [
    ...state.groups.flatMap((group) => group.rows.map((hit) => hit.path)),
    ...(state.weaker.length ? [WEAKER] : []),
    ...(state.showWeaker ? state.weaker.map((hit) => hit.path) : []),
  ];
}

function selectedHit() {
  return [...state.strong, ...state.weaker].find((hit) => hit.path === state.selection) ?? null;
}

/// In-place selection update: toggles `.selected` and `aria-selected` without rebuilding `$list`, so double-click
/// always fires on the same DOM node and keyboard navigation stays 60fps.
function select(id, { debouncePreview = false } = {}) {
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
  renderPreview({ debounceHeavy: debouncePreview });
  renderFooter();
  if (!$big.hidden) {
    if (state.selection === WEAKER) closeBig();
    else renderBig();
  }
}

function move(step) {
  const ids = rowIDs();
  if (!ids.length) return;
  const index = ids.indexOf(state.selection);
  // Pressing Up at the very first result returns to typing mode instead of trapping Space/Ctrl+C.
  if (step < 0 && index <= 0) {
    state.navigated = false;
    return;
  }
  const next = ids[Math.max(0, Math.min(ids.length - 1, (index < 0 ? -1 : index) + step))];
  state.navigated = true;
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
    fold.setAttribute("aria-expanded", String(state.showWeaker));
    fold.innerHTML = ICONS.chevron;
    fold.append(state.showWeaker ? "Weaker matches" : `${count} weaker ${count === 1 ? "match" : "matches"}`);
    slot.replaceChildren();
    if (state.showWeaker) {
      for (const hit of state.weaker) slot.append(row(hit));
    }
    select(WEAKER);
    return;
  }
  render();
}

function openSelected() {
  const hit = selectedHit();
  if (hit) openResult(hit).catch(failed);
}

function revealSelected() {
  const hit = selectedHit();
  if (hit && hit.kind !== "setting") invoke("reveal", { path: hit.path }).catch(failed);
}

/// The same search in the window, for a bigger look (only one kind, if given).
function openInWindow(kind) {
  invoke("open_window", { query: $query.value.trim(), kind: kind ?? null }).catch(failed);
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

// MARK: Drawing

function targetHeight() {
  const empty = state.phase === "empty" && !state.error;
  return empty ? FIELD_HEIGHT : $big.hidden ? PANEL_HEIGHT : BIG_HEIGHT;
}

/// The panel's height: the window's, or in a window that fills the screen the panel's own, whose place the shell is
/// told so that only the panel takes the pointer.
function fit() {
  const height = targetHeight();
  state.height = height;
  if (!fillsScreen) {
    invoke("panel_height", { height }).catch(() => {});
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

function render() {
  const empty = state.phase === "empty" && !state.error;
  syncHeight();
  $body.hidden = empty;
  $footer.hidden = empty;
  $query.setAttribute("aria-expanded", String(!empty));
  if (empty) {
    stopPreviewMedia();
    $query.removeAttribute("aria-activedescendant");
    return;
  }
  renderList();
  renderPreview();
  renderFooter();
}

function renderList() {
  $list.replaceChildren();
  optionSeq = 0;
  const nothing = !state.strong.length && !state.weaker.length;
  $list.hidden = nothing;
  if (nothing) {
    $query.removeAttribute("aria-activedescendant");
    return;
  }
  for (const group of state.groups) {
    $list.append(element("div", "group-title", group.title));
    for (const hit of group.rows) $list.append(row(hit));
    // More of this kind than the panel has room for: all of them in the window.
    if (group.total > group.rows.length && FILTER_OF[group.title]) {
      const more = element("button", "more", `Show all ${group.total} ${group.title.toLowerCase()}…`);
      more.type = "button";
      more.title = `Open them in the DigUp window (${MOD}O shows everything)`;
      more.onmousedown = (event) => event.preventDefault();
      more.onclick = () => openInWindow(FILTER_OF[group.title]);
      $list.append(more);
    }
  }
  if (state.weaker.length) {
    const fold = element("button", "weaker" + (state.showWeaker ? " open" : "") + (state.selection === WEAKER ? " selected" : ""));
    fold.type = "button";
    fold.id = "panel-opt-weaker";
    fold.dataset.id = WEAKER;
    fold.setAttribute("role", "option");
    fold.setAttribute("aria-selected", String(state.selection === WEAKER));
    fold.setAttribute("aria-expanded", String(state.showWeaker));
    fold.innerHTML = ICONS.chevron;
    const count = state.weaker.length;
    fold.append(state.showWeaker ? "Weaker matches" : `${count} weaker ${count === 1 ? "match" : "matches"}`);
    fold.onmousedown = (event) => event.preventDefault();
    fold.onclick = toggleWeaker;
    $list.append(fold);
    const slot = element("div", "weaker-items");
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
  const place = placeOf(hit);
  if (place) title.append(element("span", "badge", place));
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
    const image = element("img", "thumb app-icon");
    image.alt = "";
    image.decoding = "async";
    image.loading = "lazy";
    image.src = fileURL(hit.info.icon);
    image.onerror = () => image.replaceWith(kindIcon("app"));
    return image;
  }
  const pixels = Math.round(36 * (window.devicePixelRatio || 1));
  const what = renderOf(hit);
  if (!what) return kindIcon(hit.kind);
  const image = element("img", "thumb");
  image.alt = "";
  image.decoding = "async";
  image.loading = "lazy";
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
  icon.innerHTML = ICONS[kind] || ICONS.doc;
  return icon;
}

function renderPreview({ debounceHeavy = false } = {}) {
  stopPreviewMedia();
  $preview.replaceChildren();
  if (!state.strong.length && !state.weaker.length) {
    if (state.phase === "error" || state.error) {
      const box = element("div", "message");
      box.append(
        element("strong", "", "Couldn't search right now"),
        element("span", "error-detail", state.error || "DigUp's search helper didn't respond."),
      );
      const retry = element("button", "primary", "Try Again");
      retry.type = "button";
      retry.onclick = retrySearch;
      box.append(retry);
      $preview.append(box);
    } else if (state.isCode && !state.hasCode) {
      $preview.append(message("Code search is off", "Choose folders with code in Settings → Code, and DigUp finds "
        + "code by what it does."));
    } else if (state.phase === "codeHint") {
      $preview.append(message("Search your code", "Say what the code does, or type a name that's in it."));
    } else if (state.phase === "words") {
      // The words are in and the meaning results on their way (as on the Mac): no verdict yet.
      const box = element("div", "message");
      box.append(element("span", "", "Searching…"));
      $preview.append(box);
    } else if (state.indexing) {
      const { done, total } = state.indexing;
      $preview.append(message("Nothing yet", `Still indexing (${done} of ${total} files). Until a file is read, `
        + "DigUp finds it only by its name."));
    } else if (state.isCode) {
      $preview.append(message("No good matches in your code", "Try saying what the code does, or a name that's in it."));
    } else {
      $preview.append(message("No good matches", "Try what you'd see or hear in it, or words you remember from it."));
    }
    return;
  }
  if (state.selection === WEAKER) {
    const count = state.weaker.length;
    $preview.append(message(state.showWeaker ? "Weaker matches" : `${count} weaker ${count === 1 ? "match" : "matches"}`,
      "They match much less well than the results above. Press Return to " + (state.showWeaker ? "fold them away." : "show them.")));
    return;
  }
  const hit = selectedHit();
  if (!hit) return;
  $preview.append(picture(hit, { debounceHeavy }), facts(hit));
}

function scheduleHeavy(debounce, fn) {
  if (!debounce) {
    fn();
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
  const image = element("img");
  image.alt = "";
  image.decoding = "async";
  frame.append(image);
  switch (hit.kind) {
    case "app": {
      if (hit.info?.icon) {
        image.className = "app-icon";
        image.src = fileURL(hit.info.icon);
        image.onerror = () => { if (frame.isConnected) frame.replaceChildren(kindPlaceholder("app")); };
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
        const cached = peekRender(hit.path, "image", null, 1024, hit.modified);
        const load = () => {
          rendered(hit.path, "image", null, 1024, hit.modified)
            .then((path) => { if (image.isConnected) image.src = fileURL(path); })
            .catch(() => { if (frame.isConnected) frame.replaceChildren(kindPlaceholder(hit.kind, true)); });
        };
        scheduleHeavy(debounceHeavy && !cached, load);
      }
      return frame;
    }
    case "pdf": {
      const page = hit.loc ?? 1;
      image.onerror = () => { if (frame.isConnected) frame.replaceChildren(kindPlaceholder("pdf", true)); };
      const cached = peekRender(hit.path, "pdf", page, 1024, hit.modified);
      const load = () => {
        rendered(hit.path, "pdf", page, 1024, hit.modified)
          .then((path) => { if (image.isConnected) image.src = fileURL(path); })
          .catch(() => { if (frame.isConnected) frame.replaceChildren(kindPlaceholder("pdf", true)); });
      };
      scheduleHeavy(debounceHeavy && !cached, load);
      return frame;
    }
    case "video": {
      // The frame at the moment, its time on it; a click plays the video from there.
      const at = hit.loc ?? 0;
      const moment = element("div", "moment");
      const play = element("div", "play");
      play.innerHTML = ICONS.play;
      const showFallback = () => {
        if (!moment.isConnected) return;
        moment.classList.add("fallback-shown");
        image.remove();
        if (!moment.querySelector(".kind-placeholder")) moment.prepend(kindPlaceholder("video", true));
      };
      image.onerror = showFallback;
      moment.append(image, play, element("span", "at", clock(at)));
      frame.replaceChildren(moment);
      const cached = peekRender(hit.path, "video", at, 1024, hit.modified);
      const load = () => {
        rendered(hit.path, "video", at, 1024, hit.modified)
          .then((path) => { if (image.isConnected) image.src = fileURL(path); })
          .catch(showFallback);
      };
      scheduleHeavy(debounceHeavy && !cached, load);
      moment.onclick = () => {
        const video = element("video");
        video.src = `${fileURL(hit.path)}#t=${at}`;
        video.controls = true;
        video.autoplay = true;
        frame.replaceChildren(video);
      };
      return frame;
    }
    case "audio": {
      const audio = element("div", "audio-picture");
      audio.innerHTML = ICONS.audio;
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
        const shown = full || hit.kind === "code" ? raw : passageAround(raw, [...found, ...queryWords(state.text)]);
        passage.dir = hit.kind === "code" ? "ltr" : (isRightToLeft(shown) ? "rtl" : "ltr");
        passage.innerHTML = highlighted(shown, state.text, found);
      };
      renderPassage((hit.excerpt ?? "").replace(/[«»]/g, ""));
      const load = () => {
        ask({ op: "text", segment: hit.segment_id, code: state.isCode })
          .then((reply) => { if (reply?.text && passage.isConnected) renderPassage(reply.text); })
          .catch(() => {});
      };
      scheduleHeavy(debounceHeavy, load);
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
  const reason = element("div", "reason");
  reason.innerHTML = matchedMeaning(hit) ? ICONS.found : ICONS.words;
  reason.append(element("span", "", reasonOf(hit)));
  box.append(reason);
  if (hit.excerpt && hit.excerpt.includes("«") && hit.kind !== "doc" && hit.kind !== "code") {
    const words = element("div", "reason-text");
    words.dir = "auto";
    words.innerHTML = marked(hit.excerpt);
    box.append(words);
  }
  const buttons = element("div", "buttons");
  const open = element("button", "primary", "Open");
  open.type = "button";
  open.onclick = openSelected;
  buttons.append(open);
  if (hit.kind !== "setting") {
    const reveal = element("button", "", `Show in ${FILE_MANAGER}`);
    reveal.type = "button";
    reveal.onclick = revealSelected;
    buttons.append(reveal);
  }
  box.append(buttons);
  return box;
}

function renderFooter() {
  const strong = state.strong.length, weaker = state.weaker.length;
  let summary;
  $summary.classList.remove("error", "copied");
  if (copyFeedback) {
    summary = copyFeedback.text;
    $summary.classList.add(copyFeedback.ok ? "copied" : "error");
  } else if (state.error) {
    summary = `DigUp's helper: ${state.error}`;
    $summary.classList.add("error");
  } else if (state.phase === "words") {
    summary = state.encoder === "starting" ? "Matching words; meaning search is warming up…" : "Matching words…";
  } else if (state.phase === "wordsOnly") summary = "Words only: meaning search isn't available";
  else if (state.phase === "codeHint") summary = "Searching your code";
  // Results while indexing (or before the model is in) may be missing some: that, where they're counted.
  else if (state.caveat && !state.isCode) summary = state.caveat;
  else summary = `${strong} ${strong === 1 ? "result" : "results"}` + (weaker ? ` · ${weaker} weaker` : "");
  $summary.textContent = summary;

  const hit = selectedHit();
  if (state.selection === WEAKER) {
    $keys.textContent = `↩ Toggle   ␣ Toggle   ${MOD}O Window`;
  } else if (!hit) {
    $keys.textContent = `${MOD}O Open in Window   Esc Close`;
  } else if (hit.kind === "setting") {
    $keys.textContent = `↩ Open   ${MOD}C Copy URI   ${MOD}O Window`;
  } else {
    $keys.textContent = `↩ Open   ${MOD}↩ Show in ${FILE_MANAGER}   ␣ Preview   ${MOD}O Window`;
  }
}

// MARK: The big preview (Space, as Quick Look on the Mac)

const $big = element("div", "big");
$big.hidden = true;
$big.setAttribute("role", "dialog");
$big.setAttribute("aria-modal", "true");
$big.setAttribute("aria-label", "Preview");
document.getElementById("panel").append($big);

/// Space, once a result is chosen with the arrows or a click: the panel at its tallest with the result over all of
/// it, a video playing from its moment. Space or Esc puts it away; the arrows go on through the results under it.
function toggleBig() {
  if (!$big.hidden) return closeBig();
  stopPreviewMedia();
  $big.hidden = false;
  renderBig();
  syncHeight();
}

function closeBig() {
  if ($big.hidden) return;
  for (const media of $big.querySelectorAll("video, audio")) {
    media.pause();
    media.removeAttribute("src");
    media.load();
  }
  $big.hidden = true;
  $big.replaceChildren();   // its video or sound stops with it
  syncHeight();
}

function renderBig() {
  const hit = selectedHit();
  if (!hit) return closeBig();
  const head = element("div", "head");
  const title = element("div", "title");
  const name = element("span", "name", titleOf(hit));
  name.dir = "auto";
  title.append(name);
  const place = placeOf(hit);
  if (place) title.append(element("span", "place", place));
  const opening = element("button", "primary", "Open");
  opening.type = "button";
  opening.onclick = () => { closeBig(); openSelected(); };
  const close = element("button", "close", "×");
  close.type = "button";
  close.title = "Close (Space or Esc)";
  close.setAttribute("aria-label", "Close preview");
  close.onclick = closeBig;
  head.append(title, opening, close);

  let view;
  const isText = hit.kind === "doc" || hit.kind === "code" || hit.segment === "chunk";
  if (hit.kind === "video") {
    view = element("video");
    view.src = `${fileURL(hit.path)}#t=${hit.loc ?? 0}`;
    view.controls = true;
    view.autoplay = true;
  } else {
    view = picture(hit, { full: true });
  }
  const box = element("div", "view" + (isText ? " text" : ""));
  box.append(view);
  $big.replaceChildren(head, box);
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
  clearTimeout(state.timer);
  ++state.generation;   // replies for the previous query must not interrupt conversion
});
$query.addEventListener("compositionend", () => {
  state.composing = false;
  queryChanged();
});
$query.addEventListener("mousedown", () => { state.navigated = false; });
$query.addEventListener("select", () => { state.navigated = false; });
$query.addEventListener("keydown", (event) => {
  const modifier = isMac ? event.metaKey : event.ctrlKey;
  if ((modifier && event.key.toLowerCase() === "a")
      || (event.shiftKey && ["ArrowLeft", "ArrowRight", "Home", "End"].includes(event.key))
      || (!event.altKey && !modifier && ["ArrowLeft", "ArrowRight", "Home", "End"].includes(event.key))) {
    state.navigated = false;
  }
});

document.addEventListener("keydown", (event) => {
  if (state.composing || event.isComposing) return; // an input method is composing: its keys
  const modifier = isMac ? event.metaKey : event.ctrlKey;
  const onMedia = isMediaTarget(event.target);
  const onControl = isControlTarget(event.target);
  switch (event.key) {
    case "Escape":
      event.preventDefault();
      if (!$big.hidden) closeBig();
      else invoke("hide_panel").catch(() => {});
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
    case "Enter":
      // Let focused buttons (Open, Show in Explorer, Retry, Close) and media controls activate natively.
      if (onMedia || onControl) return;
      if (!state.selection) return;
      event.preventDefault();
      closeBig();
      if (modifier) revealSelected();
      else if (state.selection === WEAKER) toggleWeaker();
      else openSelected();
      break;
    case "c":
    case "C":
      if (!modifier || event.altKey || event.shiftKey || state.selection === WEAKER) return;
      copyResult(event, selectedHit(), state.navigated, flashCopyFeedback);
      break;
    case "o":
    case "O":
      if (!modifier || event.altKey || event.shiftKey) return;
      event.preventDefault();
      openInWindow();
      break;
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
  closeBig();
  state.navigated = false;
  // Like Spotlight: the last query, selected.
  $query.focus();
  $query.select();
  ask({ op: "prewarm" }).catch(() => {});
});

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
  state.indexing = app.indexing || null;
  state.hasCode = app.hasCode !== false;
  state.caveat = app.caveat || null;
  $activity.hidden = !app.badge;
  if (app.badge) {
    const length = 2 * Math.PI * 4.6, done = Math.max(0.02, Math.min(1, app.progress ?? 0));
    $activity.innerHTML = app.progress == null ? "" : `<svg viewBox="0 0 12 12"><circle class="track" cx="6" cy="6" `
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

// Debug runs (--debug-query): type the query in, and once the meaning results and their pictures are in, report
// what the panel shows.
function debugSearch(query) {
  if (typeof query !== "string" || !query) return;
  debugPending = true;
  $query.value = query;
  queryChanged();
}
invoke("debug_query").then(debugSearch);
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
