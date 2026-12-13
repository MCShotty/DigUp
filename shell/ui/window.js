// DigUp's window on Windows and Linux (tried out on the Mac first), for the searches the panel is too small for: kind
// filters with what the query found of each kind, the results as a grid of pictures (code as a list), the selected
// one in a preview pane with why it matched, and a status bar with indexing. Before a search it shows the home:
// examples to try, what's indexed, the shortcut. The Mac app's search window (Sources/DigUpApp/SearchWindow.swift) is
// the reference; the helper (`digup search-service`) does the work, and results.js has what a result says.
"use strict";

const TYPING_PAUSE = 120;      // ms after the last keystroke until the search runs (the query was embedded meanwhile)
const PREVIEW_DEBOUNCE = 45;   // ms debounce for uncached heavy preview IPC during rapid arrow navigation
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
const FILTER_OF_KIND = { app: "apps", setting: "settings", screenshot: "screenshots", image: "images",
                         pdf: "documents", doc: "documents", video: "video", audio: "audio" };
const EXAMPLES = [
  ["a screenshot of an error message", "screenshots"], ["receipt", "documents"], ["whiteboard notes", "images"],
  ["someone laughing", "audio"], ["a dog on the beach", "video"], ["slides about the budget", "documents"],
];
/// What the home counts, in this order: "136 screenshots, 104 images, 25 PDFs…"
const KIND_ORDER = ["screenshot", "image", "pdf", "doc", "audio", "video", "code"];
const COUNTED = { screenshot: ["screenshot", "screenshots"], image: ["image", "images"], pdf: ["PDF", "PDFs"],
                  doc: ["document", "documents"], audio: ["audio file", "audio files"], video: ["video", "videos"],
                  code: ["code file", "code files"] };
const SEARCH_ICON = '<svg viewBox="0 0 24 24"><circle cx="10" cy="10" r="6.5"/><path d="M15 15 L20.5 20.5"/></svg>';
const ALERT_ICON = '<svg viewBox="0 0 24 24"><circle cx="12" cy="12" r="9"/><path d="M12 8 V12.5 M12 16 H12.01"/></svg>';

const $ = (id) => document.getElementById(id);
const $query = $("query"), $content = $("content"), $side = $("side"), $kinds = $("kinds"), $menu = $("menu");

const state = {
  query: "",
  filter: null,         // a FILTERS key, "code", or null for everything
  text: "",             // what was searched (without "code:")
  ranked: [],           // the strong results, best first
  weaker: [],           // below half the best one's score: folded
  counts: {},           // strong results of each filter for the query, whatever the filter (the chips' numbers)
  meaning: true,        // the results matched by meaning too (false: words only)
  hasResults: false,    // the results of the query in the field are in
  codePhase: null,      // "hint": "code:" alone; "off": no code folders
  selection: null,      // a result's path
  showWeaker: false,
  showsPreview: true,
  navigated: false,     // the selection was moved by the arrow keys or a click since the last edit: ← → move it then
  generation: 0,
  timer: null,
  composing: false,
  error: null,
  lastAll: null,        // cached unfiltered reply for { text, code, reply } to avoid redundant RPC on filter switch
  info: { folders: [], hotkey: null, copilotKey: false, hasCode: false },
  app: {},              // indexing and the model, from the shell (status.rs): line, progress, caveat, counts
  indexed: null,        // files indexed of each kind (the home)
};
let debugPending = false;
let previewTimer = null;
let copyFeedback = null;
let copyTimer = null;
let chipsHasCode = null;
let optionSeq = 0;
let menuReturnFocus = null;
let bigReturnFocus = null;
let infoRefreshInFlight = false;

// MARK: Searching

function isCode() {
  return state.filter === "code" || /^code:/i.test(state.query.trim());
}

function effectiveFilter() {
  return isCode() ? "code" : state.filter;
}

/// The query or the filter changed: after a short pause in typing, the search (and the same search of one kind, for a
/// filter), all at once. The query's meaning is embedded on every keystroke, so the pause is the whole wait.
function run({ immediate = false, fromFilter = false } = {}) {
  if (state.composing) return;
  const generation = ++state.generation;
  clearTimeout(state.timer);
  state.navigated = false;
  state.error = null;
  const typed = state.query.trim();
  const code = isCode();
  const text = /^code:/i.test(typed) ? typed.slice(5).trim() : typed;
  state.codePhase = null;
  if (!typed || (code && (!state.info.hasCode || !text))) {
    Object.assign(state, { ranked: [], weaker: [], counts: {}, hasResults: false, selection: null, lastAll: null });
    if (typed) state.codePhase = state.info.hasCode ? "hint" : "off";
    render();
    return;
  }
  const filter = FILTERS.find((item) => item.key === state.filter);
  const reuseAll = Boolean(fromFilter && state.lastAll && state.lastAll.text === text && state.lastAll.code === code);
  if (!reuseAll) ask({ op: "embed_ahead", q: text, code }).catch(() => {});
  // Results of an earlier query stay until these are in; with none to show, a spinner.
  renderBar();
  if (!state.hasResults) renderContent();

  const execute = async () => {
    try {
      let all, shown;
      if (filter && !code) {
        if (reuseAll) {
          all = state.lastAll.reply;
          shown = await ask({ op: "search", q: text, code, meaning: true, limit: LIMIT, kinds: filter.kinds });
        } else {
          [all, shown] = await Promise.all([
            ask({ op: "search", q: text, code, meaning: true, limit: LIMIT }),
            ask({ op: "search", q: text, code, meaning: true, limit: LIMIT, kinds: filter.kinds }),
          ]);
        }
      } else {
        all = await ask({ op: "search", q: text, code, meaning: true, limit: LIMIT });
        shown = all;
      }
      if (generation !== state.generation) return;
      const allHits = all.hits || [];
      const allStrong = Math.min(all.strong ?? allHits.length, allHits.length);
      const shownHits = shown.hits || [];
      const shownStrong = Math.min(shown.strong ?? shownHits.length, shownHits.length);
      const counts = {};
      if (code) {
        counts.code = allStrong;
      } else if (all.counts_by_kind) {
        for (const [kind, n] of Object.entries(all.counts_by_kind)) {
          const key = FILTER_OF_KIND[kind];
          if (key) counts[key] = (counts[key] || 0) + n;
        }
      } else {
        for (const hit of allHits.slice(0, allStrong)) {
          const key = FILTER_OF_KIND[hit.kind];
          if (key) counts[key] = (counts[key] || 0) + 1;
        }
      }
      if (filter && !code) counts[filter.key] = shownStrong;
      state.lastAll = { text, code, reply: all };
      Object.assign(state, {
        counts, text, meaning: shown.meaning, hasResults: true, showWeaker: false,
        ranked: shownHits.slice(0, shownStrong),
        weaker: shownHits.slice(shownStrong),
      });
      if (!rows().some((hit) => hit.path === state.selection)) state.selection = rows()[0]?.path ?? null;
      render();
      if (debugPending) report();
    } catch (error) {
      if (generation !== state.generation) return;
      state.error = String(error);
      renderStatus();
      if (!state.hasResults) renderContent();
    }
  };

  if (immediate) execute();
  else state.timer = setTimeout(execute, TYPING_PAUSE);
}

function setQuery(text) {
  $query.value = text;
  queryChanged();
}

function queryChanged(event) {
  if (state.composing || event?.isComposing) return;
  // compositionend already submitted this value; ignore its trailing input event.
  if (event?.type === "input" && $query.value === state.query) return;
  closeBig();
  state.query = $query.value;
  $("clear").hidden = !state.query;
  run();
}

function setFilter(key) {
  if (key === effectiveFilter()) return;
  const wasCode = isCode();
  state.filter = key;
  if (key !== "code" && /^code:/i.test(state.query.trim())) {
    // Leaving code for files: "code:" goes from the field.
    $query.value = state.query.trim().slice(5).trim();
    state.query = $query.value;
    $("clear").hidden = !state.query;
  }
  run({ immediate: true, fromFilter: !wasCode && key !== "code" });
}

/// Every result shown, in order: the strong ones, then the weaker ones once they're unfolded.
function rows() {
  return [...state.ranked, ...(state.showWeaker ? state.weaker : [])];
}

function selectedHit() {
  const shown = rows();
  return shown.find((hit) => hit.path === state.selection) ?? shown[0] ?? null;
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
  if (icon) button.insertAdjacentHTML("beforeend", ICONS[icon]);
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
  if (count != null && state.query.trim()) {
    if (!num) {
      num = element("span", "number");
      button.append(num);
    }
    num.textContent = count.toLocaleString();
  } else if (num) {
    num.remove();
  }
}

function renderBar() {
  const code = isCode();
  $("glass").innerHTML = code ? ICONS.code : SEARCH_ICON;
  $query.placeholder = state.filter === "code" ? "Describe the code: “retry a request with backoff”, a name in it…"
    : state.info.hasCode ? "Describe it: “zebra in a video”, “code: retry with backoff”…"
    : "Describe it: “receipt from the hardware store”, “zebra in a video”…";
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
}

function renderContent() {
  thumbnails.disconnect();
  $content.replaceChildren();
  $content.scrollTop = 0;
  optionSeq = 0;
  const typed = state.query.trim();
  let hasList = false;
  if (!typed) {
    $content.append(state.info.folders.length ? home() : chooseFolders());
  } else if (state.codePhase) {
    $content.append(codeHintOrOff());
  } else if (state.error && !state.hasResults) {
    $content.append(searchError());
  } else if (!state.hasResults) {
    const spin = element("div", "spinner");
    spin.setAttribute("role", "status");
    spin.setAttribute("aria-label", "Searching");
    $content.append(centered(spin));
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
  syncActiveDescendant();
}

function syncActiveDescendant() {
  const active = $content.querySelector(".selected[data-path]");
  if (active?.id) $query.setAttribute("aria-activedescendant", active.id);
  else $query.removeAttribute("aria-activedescendant");
}

function grid() {
  const box = element("div");
  box.setAttribute("role", "listbox");
  box.setAttribute("aria-label", "Search results");
  box.append(cells(state.ranked, "grid"));
  if (state.weaker.length) {
    const slot = element("div", "weaker-slot");
    box.append(weakerToggle(slot, false), slot);
    if (state.showWeaker) slot.append(cells(state.weaker, "grid weaker-results"));
  }
  return box;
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
  item.setAttribute("aria-label", `${KIND_TITLE[hit.kind] || "File"}, ${titleOf(hit)}, ${reasonOf(hit)}`);
  if (hit.kind === "app" && hit.info?.icon) item.dataset.thumb = hit.info.icon;
  const picture = element("div", "picture");
  picture.append(cellPicture(hit));
  // Only draw a corner kind badge over rendered thumbnails/text cards — not over standalone icon tiles.
  if (hit.kind !== "image" && hit.kind !== "screenshot"
      && hit.kind !== "app" && hit.kind !== "setting" && hit.kind !== "audio") {
    const badge = element("span", "kind-badge");
    badge.setAttribute("aria-hidden", "true");
    badge.innerHTML = ICONS[hit.kind] || ICONS.doc;
    picture.append(badge);
  }
  const place = placeOf(hit);
  if (place) picture.append(element("span", "place on-image", place));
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
    const image = element("img", "app-icon");
    image.alt = "";
    image.decoding = "async";
    image.src = fileURL(hit.info.icon);
    image.onerror = () => image.replaceWith(bigIcon("app", true));
    return image;
  }
  if (hit.kind === "audio") return bigIcon("audio");
  const what = renderOf(hit);
  if (what) {
    const image = element("img", hit.kind === "pdf" ? "page" : "");
    image.alt = "";
    image.decoding = "async";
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
  icon.innerHTML = ICONS[kind] || ICONS.doc;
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
    toggle.innerHTML = ICONS.chevron;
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
      if (isCodeView) {
        for (const hit of state.weaker) slot.append(codeRow(hit, true));
      } else {
        slot.append(cells(state.weaker, "grid weaker-results"));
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
  const box = element("div", "code-list");
  box.setAttribute("role", "listbox");
  box.setAttribute("aria-label", "Code search results");
  for (const hit of state.ranked) box.append(codeRow(hit));
  if (state.weaker.length) {
    const slot = element("div", "weaker-slot");
    box.append(weakerToggle(slot, true), slot);
    if (state.showWeaker) for (const hit of state.weaker) slot.append(codeRow(hit, true));
  }
  return box;
}

function codeRow(hit, weaker) {
  const selected = hit.path === state.selection;
  const item = element("div", "row" + (selected ? " selected" : "") + (weaker ? " weaker-results" : ""));
  item.id = `win-opt-${optionSeq++}`;
  item.dataset.path = hit.path;
  item.setAttribute("role", "option");
  item.setAttribute("aria-selected", String(selected));
  const icon = element("div", "icon");
  icon.innerHTML = ICONS.code;
  const text = element("div", "text");
  const head = element("div", "head");
  const title = element("span", "title");
  const titleBdi = document.createElement("bdi");
  titleBdi.dir = "auto";
  titleBdi.textContent = nameOf(hit.path);
  title.append(titleBdi);
  head.append(title);
  const place = placeOf(hit);
  if (place) head.append(element("span", "place", place));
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

/// A result's clicks: one selects it, two open it, the other button offers what to do with the file. The field keeps
/// the keyboard (as on the Mac: ← → move the selection once you've picked a result).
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
    const items = isSetting
      ? [
          ["Open", () => open(hit)],
          null,
          ["Copy URI", () => navigator.clipboard.writeText(hit.path)
            .then(() => flashCopyFeedback(true, "Copied URI"), (err) => flashCopyFeedback(false, String(err)))],
        ]
      : [
          ["Open", () => open(hit)],
          [`Show in ${FILE_MANAGER}`, () => reveal(hit)],
          null,
          ["Copy", () => invoke("copy_file", { path: hit.path })
            .then(() => flashCopyFeedback(true, "Copied file"), (err) => flashCopyFeedback(false, String(err)))],
          ["Copy Path", () => navigator.clipboard.writeText(hit.path)
            .then(() => flashCopyFeedback(true, "Copied path"), (err) => flashCopyFeedback(false, String(err)))],
        ];
    showMenu(event.clientX, event.clientY, items, $query);
  };
}

function select(path, { debouncePreview = false } = {}) {
  state.selection = path;
  state.navigated = true;
  let active = null;
  for (const item of $content.querySelectorAll("[data-path]")) {
    const picked = item.dataset.path === path;
    item.classList.toggle("selected", picked);
    item.setAttribute("aria-selected", String(picked));
    if (picked) active = item;
  }
  syncActiveDescendant();
  active?.scrollIntoView({ block: "nearest" });
  renderSide({ debounceHeavy: debouncePreview });
  if (!$big.hidden) renderBig();
}

/// Arrows move through the grid: ↑ ↓ by a row, ← → by one.
function move(step) {
  const shown = rows();
  if (!shown.length) return;
  const index = shown.findIndex((hit) => hit.path === state.selection);
  // Pressing Up from the first item returns cleanly to typing mode without trapping Space/Ctrl+C.
  if (step < 0 && index <= 0) {
    state.navigated = false;
    return;
  }
  const next = shown[Math.max(0, Math.min(shown.length - 1, (index < 0 ? -1 : index) + step))];
  select(next.path, { debouncePreview: true });
}

/// The grid's columns right now (↑ ↓ move by a row); a list has one.
function columns() {
  const grid = $content.querySelector(".grid");
  return grid ? getComputedStyle(grid).gridTemplateColumns.split(" ").length : 1;
}

function open(hit) {
  openResult(hit).catch(failed);
}

function reveal(hit) {
  if (hit && hit.kind !== "setting") invoke("reveal", { path: hit.path }).catch(failed);
}

function failed(error) {
  state.error = String(error);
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

/// Nothing typed yet: the app's mark, a pointer to the field above, examples to click (each with the kind it finds),
/// what's indexed, and the shortcut. A click anywhere else puts the cursor in the field.
function home() {
  const box = element("div", "center home");
  const examples = element("div", "examples");
  const shown = [...EXAMPLES, ...(state.info.hasCode ? [["code: where the settings are saved", "code"]] : [])];
  for (const [text, kind] of shown) {
    const example = element("button", "example");
    example.type = "button";
    example.innerHTML = ICONS[FILTERS.find((filter) => filter.key === kind)?.icon ?? kind];
    example.append(text);
    example.title = `Search for “${text}”`;
    example.onmousedown = (event) => event.preventDefault();
    example.onclick = () => setQuery(text);
    examples.append(example);
  }
  box.append(brandMark(), element("h1", "", "Describe it. Dig it up."),
             element("p", "", "Type what you remember in the search field above: what's in it, what it looks or sounds "
                     + "like, or words from it."),
             element("div", "try", "TRY"), examples, about());
  box.onmousedown = (event) => { if (!event.target.closest("button")) event.preventDefault(); };
  box.onclick = (event) => { if (!event.target.closest("button")) $query.focus(); };
  return box;
}

/// What's in the index ("136 screenshots, 104 images… in Pictures and Documents") and the shortcut.
function about() {
  const box = element("div", "about");
  const kinds = state.indexed && KIND_ORDER.filter((kind) => state.indexed[kind] > 0);
  if (kinds?.length) {
    const line = element("div", "line");
    const counts = element("div", "kind-counts");
    for (const kind of kinds) {
      const item = element("span");
      item.innerHTML = ICONS[kind];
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

/// "Ctrl+Shift+Space" as keys; a Mac's "⇧⌘Space" too.
function keysOf(hotkey) {
  if (hotkey.includes("+")) return hotkey.split("+").filter(Boolean);
  const signs = [...hotkey.replace(/[^⌃⌥⇧⌘]/g, "")];
  return [...signs, hotkey.replace(/[⌃⌥⇧⌘]/g, "")].filter(Boolean);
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
  const button = element("button", "button primary", "Choose Folders…");
  button.type = "button";
  button.onclick = () => invoke("choose_folders").catch(failed);
  return centered(brandMark(), element("h2", "", "Choose folders to search"),
                  element("p", "", "DigUp only looks where you tell it to."), button);
}

function searchError() {
  const icon = element("div", "danger-icon");
  icon.innerHTML = ALERT_ICON;
  const retry = element("button", "button primary", "Try Again");
  retry.type = "button";
  retry.onclick = () => run({ immediate: true });
  return centered(icon, element("h3", "", "Couldn't complete search"),
                  element("p", "error-detail", state.error || "DigUp's search helper didn't respond."), retry);
}

function nothingFound() {
  const icon = element("div", "quiet-icon");
  icon.innerHTML = isCode() ? ICONS.code : SEARCH_ICON;
  return centered(icon, element("h3", "", `No good matches for “${state.query.trim()}”`),
                  element("p", "", isCode() ? "Try saying what the code does, or a name that's in it."
                    : "Try describing what's in it: what you'd see or hear, or words you remember."));
}

/// "code:" with nothing after it (what to type), or without code folders (what code search is).
function codeHintOrOff() {
  const icon = element("div", "brand-icon");
  icon.innerHTML = ICONS.code;
  if (state.codePhase === "off") {
    const actions = element("div", "actions");
    const choose = element("button", "primary", "Choose Code Folders…");
    choose.type = "button";
    choose.onclick = () => invoke("choose_code_folders").catch(failed);
    actions.append(choose);
    return centered(icon, element("h3", "", "Code search is off"),
                    element("p", "", "DigUp can find code by what it does, in folders you choose for it. Code gets an "
                            + "index of its own and never shows up in other searches."), actions);
  }
  return centered(icon, element("h3", "", "Search your code"),
                  element("p", "", "Say what the code does, or type a name that's in it."));
}

function centered(...children) {
  const box = element("div", "center");
  box.append(...children);
  return box;
}

// MARK: The preview pane

let playing = null;   // the audio of the selected result, while it plays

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

function renderSide({ debounceHeavy = false } = {}) {
  clearTimeout(previewTimer);
  previewTimer = null;
  stopPlaying();
  const hit = state.hasResults && !state.codePhase && state.query.trim() ? selectedHit() : null;
  $side.hidden = !state.showsPreview || !hit;
  $side.replaceChildren();
  if (!hit) return;
  $side.append(previewPicture(hit, { debounceHeavy }), facts(hit), why(hit), actions(hit));
}

function kindPlaceholder(kind) {
  const placeholder = element("div", "placeholder");
  placeholder.innerHTML = ICONS[kind] || ICONS.doc;
  return placeholder;
}

/// The big picture: the photo or screenshot, the frame at the moment (it plays from there), the page, the moment in a
/// recording, the passage that matched, or the lines of code.
function previewPicture(hit, { debounceHeavy = false } = {}) {
  const box = element("div", "preview-picture");
  if (hit.kind === "audio") {
    box.append(audioMoment(hit));
    box.style.height = "150px";
    return box;
  }
  if (hit.kind === "code") {
    box.append(codeLines(hit, { debounceHeavy }));
    addPlace(box, span(hit));
    return box;
  }
  if (hit.segment === "chunk") {
    box.append(passage(hit, { debounceHeavy }));
    const parts = Number(hit.info?.chunks || 0);
    if (hit.loc != null && parts > 1) addPlace(box, `Part ${Math.trunc(hit.loc)} of ${parts}`);
    return box;
  }
  if (hit.kind === "app" && hit.info?.icon) {
    const placeholder = element("div", "placeholder");
    const img = element("img", "app-icon");
    img.alt = "";
    img.decoding = "async";
    img.src = fileURL(hit.info.icon);
    img.onerror = () => { if (placeholder.isConnected) placeholder.innerHTML = ICONS.app; };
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
  const frame = element("div", "frame");
  const image = element("img");
  image.alt = "";
  image.decoding = "async";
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
  image.onerror = showFallback;
  frame.append(image);
  // The cell's picture first (already drawn), then the bigger one.
  const dpr = window.devicePixelRatio || 1;
  const small = peekRender(hit.path, what[0], what[1], Math.round(240 * dpr), hit.modified);
  small?.then((file) => { if (image.isConnected && !image.dataset.big) image.src = fileURL(file); }).catch(() => {});
  const bigPixels = Math.round(300 * dpr);
  const cachedBig = peekRender(hit.path, what[0], what[1], bigPixels, hit.modified);
  const loadBig = () => {
    rendered(hit.path, what[0], what[1], bigPixels, hit.modified)
      .then((file) => { if (image.isConnected) { image.dataset.big = "1"; image.src = fileURL(file); } })
      .catch(() => { if (!image.src) showFallback(); });
  };
  scheduleHeavy(debounceHeavy && !cachedBig, loadBig);
  image.ondblclick = () => open(hit);
  const place = placeOf(hit);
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
    // ▶ plays it here from the moment that matched.
    const play = element("button", "play");
    play.type = "button";
    play.innerHTML = ICONS.play;
    play.title = `Play from ${clock(hit.loc ?? 0)}`;
    play.setAttribute("aria-label", play.title);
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
  return box;
}

// MARK: The big preview (Space, as Quick Look on the Mac)

const $big = element("div", "big");
$big.hidden = true;
$big.setAttribute("role", "dialog");
$big.setAttribute("aria-modal", "true");
$big.setAttribute("aria-label", "Preview");
$big.onclick = (event) => { if (event.target === $big) closeBig(); };
document.body.append($big);

/// Space shows the selected result over the window, big; Space, Esc or a click beside it puts it away. The arrows move
/// through the results under it, and ↩ opens the one shown.
function toggleBig() {
  if (!$big.hidden) return closeBig();
  bigReturnFocus = document.activeElement;
  stopPlaying();
  $big.hidden = false;
  renderBig();
}

function closeBig() {
  if ($big.hidden) return;
  for (const media of $big.querySelectorAll("video, audio")) {
    media.pause();
    media.removeAttribute("src");
    media.load();
  }
  const hadFocus = $big.contains(document.activeElement);
  $big.hidden = true;
  $big.replaceChildren();   // its video or sound stops with it
  if (hadFocus && bigReturnFocus?.isConnected) bigReturnFocus.focus();
  bigReturnFocus = null;
}

function renderBig() {
  const hit = state.hasResults && state.query.trim() ? selectedHit() : null;
  if (!hit) return closeBig();
  const sheet = element("div", "sheet");
  const head = element("div", "head");
  const title = element("div", "title");
  const name = element("span", "name", titleOf(hit));
  name.id = "big-preview-title";
  name.dir = "auto";
  $big.setAttribute("aria-labelledby", name.id);
  title.append(name);
  const place = placeOf(hit);
  if (place) title.append(element("span", "place", place));
  const opening = element("button", "primary", "Open");
  opening.type = "button";
  opening.onclick = () => { closeBig(); open(hit); };
  const close = element("button", "close", "×");
  close.type = "button";
  close.title = "Close (Space or Esc)";
  close.setAttribute("aria-label", "Close preview");
  close.onclick = closeBig;
  head.append(title, opening, close);
  sheet.append(head, bigView(hit));
  $big.replaceChildren(sheet);
}

/// The result as big as the window allows: the picture or the page, the video or the recording from the moment, the
/// passage or the lines of code.
function bigView(hit) {
  const view = element("div", "view");
  if (hit.kind === "app" && hit.info?.icon) {
    const placeholder = element("div", "placeholder");
    const img = element("img", "app-icon");
    img.alt = "";
    img.decoding = "async";
    img.src = fileURL(hit.info.icon);
    img.onerror = () => { if (placeholder.isConnected) placeholder.innerHTML = ICONS.app; };
    placeholder.append(img);
    view.append(placeholder);
    return view;
  }
  if (hit.kind === "code" || hit.segment === "chunk") {
    view.classList.add("text");
    view.append(hit.kind === "code" ? codeLines(hit) : passage(hit, { full: true }));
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
  const image = element("img");
  image.alt = "";
  image.decoding = "async";
  image.onerror = () => { if (image.isConnected) image.replaceWith(kindPlaceholder(hit.kind)); };
  const extension = extensionOf(hit.path);
  if (what[0] === "image" && SHOWN_AS_IS.has(extension)) {
    image.src = fileURL(hit.path);
  } else {
    const pixels = Math.round(Math.max(innerWidth, innerHeight) * (window.devicePixelRatio || 1));
    rendered(hit.path, what[0], what[1], pixels, hit.modified)
      .then((file) => { if (image.isConnected) image.src = fileURL(file); })
      .catch(() => { if (image.isConnected) image.replaceWith(kindPlaceholder(hit.kind)); });
  }
  image.ondblclick = () => { closeBig(); open(hit); };
  view.append(image);
  return view;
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

/// An audio result: the stretch that matched on the file's timeline, and ▶ to hear it from there.
function audioMoment(hit) {
  const box = element("div", "audio-moment");
  const start = hit.loc ?? 0;
  const duration = Number(hit.info?.duration || 0);
  const rawEnd = hit.loc_end ?? start + 30;
  const end = duration > 0 ? Math.min(duration, Math.max(start, rawEnd)) : rawEnd;
  const defaultLabel = `${clock(start)} – ${clock(end)}` + (duration ? ` of ${clock(duration)}` : "");
  const controls = element("div", "controls");
  const wave = element("div", "wave");
  wave.innerHTML = ICONS.audio;
  const toggle = element("button", "toggle play-icon");
  toggle.type = "button";
  toggle.innerHTML = ICONS.play;
  toggle.title = `Play from ${clock(start)}`;
  toggle.setAttribute("aria-label", toggle.title);
  controls.append(wave, toggle);
  const line = element("div", "span", defaultLabel);
  const bar = duration > 0 ? momentBar(start, end, duration) : null;
  const head = bar?.querySelector(".head") ?? null;
  box.append(controls, ...(bar ? [bar] : []), line);
  const showPlaying = () => {
    const on = playing != null && !playing.paused;
    toggle.innerHTML = on ? ICONS.pause : ICONS.play;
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
        if (!line.isConnected) return;
        line.textContent = `${clock(audio.currentTime)} – playing from ${clock(start)}`;
        if (head && duration > 0) {
          head.hidden = false;
          head.style.left = `${Math.max(0, Math.min(1, audio.currentTime / duration)) * 100}%`;
        }
      };
      audio.onplay = audio.onpause = showPlaying;
      audio.onended = () => {
        stopPlaying();
        showPlaying();
        line.textContent = defaultLabel;
        if (head) head.hidden = true;
      };
      audio.onerror = () => {
        stopPlaying();
        showPlaying();
        line.textContent = "Couldn't play audio";
        line.classList.add("error");
        if (head) head.hidden = true;
      };
      playing = audio;
    }
    if (playing.paused) {
      playing.play().catch(() => {
        stopPlaying();
        showPlaying();
        line.textContent = "Couldn't play audio";
        line.classList.add("error");
      });
    } else {
      playing.pause();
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
function passage(hit, { full = false, debounceHeavy = false } = {}) {
  const page = element("div", "passage");
  const found = foundWords(hit.excerpt);
  const show = (text) => {
    const shown = full ? text : passageAround(text, [...found, ...queryWords(state.text)]);
    page.dir = isRightToLeft(shown) ? "rtl" : "ltr";
    page.innerHTML = highlighted(shown, state.text, found);
  };
  show((hit.excerpt ?? "").replace(/[«»]/g, ""));
  const load = () => {
    ask({ op: "text", segment: hit.segment_id, code: false })
      .then((reply) => { if (reply?.text && page.isConnected) show(reply.text); })
      .catch(() => {});
  };
  scheduleHeavy(debounceHeavy && !full, load);
  page.ondblclick = () => open(hit);
  return page;
}

/// The lines of code that matched, numbered as in the file: the query's words marked, the line it opens at lit, and
/// scrolled to it. A notebook's cells have no line numbers of their own, so theirs count from 1.
function codeLines(hit, { debounceHeavy = false } = {}) {
  const box = element("div", "code-lines");
  const first = hit.segment === "lines" ? Math.max(1, Math.trunc(hit.loc ?? 1)) : 1;
  const focus = hit.segment === "lines" && hit.focus != null ? Math.trunc(hit.focus) - first : null;
  const found = foundWords(hit.excerpt);
  const show = (text) => {
    if (!box.isConnected) return;
    const lines = text.split(/\r?\n/).map((line) => line.replaceAll("\t", "    "));
    const width = String(first + Math.max(lines.length, 1)).length;
    box.replaceChildren();
    let firstMarked = null;
    lines.forEach((line, offset) => {
      const row = element("div", "line" + (offset === focus ? " focus" : ""));
      const number = element("span", "number", String(first + offset));
      number.style.width = `${width}ch`;
      const code = element("span");
      code.innerHTML = highlighted(line || " ", state.text, found);
      if (firstMarked == null && code.querySelector("mark")) firstMarked = offset;
      row.append(number, code);
      box.append(row);
    });
    const target = focus ?? firstMarked;
    if (target != null && target > 3) {
      const rowEl = box.children[target - 2];
      if (rowEl) box.scrollTop = Math.max(0, rowEl.offsetTop - 8);
    }
  };
  const load = () => {
    ask({ op: "text", segment: hit.segment_id, code: true })
      .then((reply) => show(reply?.text || (hit.excerpt ?? "").replace(/[«»]/g, "")))
      .catch(() => show((hit.excerpt ?? "").replace(/[«»]/g, "")));
  };
  scheduleHeavy(debounceHeavy, load);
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
  if (hit.kind === "setting") {
    box.append(title, folderLine(folderOf(hit), "div"), element("div", "details", details(hit)));
  } else {
    const folder = folderLine(folderOf(hit), "button");
    folder.title = `Show in ${FILE_MANAGER}`;
    folder.onclick = () => reveal(hit);
    box.append(title, folder, element("div", "details", details(hit)));
  }
  return box;
}

/// "Matches the frame at 0:06", and the words it has, if any.
function why(hit) {
  const box = element("div", "why");
  const reason = element("div", "reason" + (matchedMeaning(hit) ? "" : " words"));
  reason.innerHTML = matchedMeaning(hit) ? ICONS.found : ICONS.words;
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
  const openButton = element("button", "primary", "Open");
  openButton.type = "button";
  openButton.onclick = () => open(hit);
  box.append(openButton);
  if (hit.kind !== "setting") {
    const revealButton = element("button", "", `Show in ${FILE_MANAGER}`);
    revealButton.type = "button";
    revealButton.onclick = () => reveal(hit);
    box.append(revealButton);
  }
  return box;
}

// MARK: The status bar

function renderStatus() {
  const app = state.app;
  $("status-line").textContent = app.line || "";
  const ring = $("ring");
  ring.hidden = app.progress == null;
  if (app.progress != null) {
    const length = 2 * Math.PI * 4.6;
    const progress = Math.max(0.02, Math.min(1, app.progress));
    ring.innerHTML = `<svg viewBox="0 0 12 12"><circle class="track" cx="6" cy="6" r="4.6"/><circle class="done" cx="6" `
      + `cy="6" r="4.6" stroke-dasharray="${(length * progress).toFixed(2)} ${length.toFixed(2)}"/></svg>`;
  }
  const $count = $("count");
  $count.classList.remove("error", "copied");
  let count = "";
  if (copyFeedback) {
    count = copyFeedback.text;
    $count.classList.add(copyFeedback.ok ? "copied" : "error");
  } else if (state.error) {
    count = `DigUp's helper: ${state.error}`;
    $count.classList.add("error");
  } else if (state.hasResults && state.query.trim()) {
    const strong = state.ranked.length, weaker = state.weaker.length;
    count = app.caveat || (!state.meaning ? "Words only: meaning search isn't available"
      : `${strong} ${strong === 1 ? "result" : "results"}` + (weaker ? ` · ${weaker} weaker` : ""));
  }
  $count.textContent = count;
  renderUpdate(app.update);
}

/// An update waiting (updates.rs), as on the Mac: a line on the right of the status bar, then its download.
function renderUpdate(update) {
  const button = $("update");
  button.hidden = !update;
  if (!update) return;
  const text = update.state === "downloading"
    ? `Downloading DigUp ${update.version}…` + (update.percent != null ? ` ${update.percent}%` : "")
    : update.state === "installing" ? `Installing DigUp ${update.version}…` : `DigUp ${update.version} is available`;
  button.innerHTML = '<svg viewBox="0 0 12 12" aria-hidden="true"><circle cx="6" cy="6" r="6" fill="currentColor"/>'
    + '<path d="M6 3v5M3.8 6l2.2 2.2L8.2 6" fill="none" stroke="white" stroke-width="1.4" stroke-linecap="round" '
    + 'stroke-linejoin="round"/></svg>';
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

/// ⋯: what the tray's menu has, for desktops without a tray.
function showMainMenu() {
  const button = $("more").getBoundingClientRect();
  const folders = state.info.folders.length > 0, paused = state.app.paused === true;
  showMenu(button.right - 200, button.bottom + 4, [
    ["Choose Folders…", () => invoke("choose_folders").catch(failed)],
    ["Index Now", () => invoke("index_now").catch(failed), null, folders && state.app.busy === false],
    [paused ? "Resume Indexing" : "Pause Indexing", () => invoke("pause_indexing", { paused: !paused }).catch(failed),
     null, folders],
    null,
    ["Settings…", () => invoke("open_settings").catch(failed), `${MOD},`],
    state.app.update
      ? [`Update to DigUp ${state.app.update.version}…`, () => invoke("offer_update").catch(failed), null,
         state.app.update.state === "available"]
      : ["Check for Updates…", () => invoke("check_for_updates").catch(failed)],
    null,
    ["Quit DigUp", () => invoke("quit_app").catch(failed)],
  ], $("more"));
}

document.addEventListener("mousedown", (event) => {
  if (!$menu.hidden && !$menu.contains(event.target)) hideMenu(false);
});
window.addEventListener("blur", () => hideMenu(false));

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
// A click or text selection back in the field: ← → and Space belong to the field again.
$query.addEventListener("mousedown", () => { state.navigated = false; });
$query.addEventListener("select", () => { state.navigated = false; });
$query.addEventListener("keydown", (event) => {
  const modifier = (typeof isMac !== "undefined" && isMac) ? event.metaKey : event.ctrlKey;
  if ((modifier && event.key.toLowerCase() === "a")
      || (event.shiftKey && ["ArrowLeft", "ArrowRight", "Home", "End"].includes(event.key))
      || (!event.altKey && !modifier && ["Home", "End"].includes(event.key))) {
    state.navigated = false;
  }
});
$("clear").onmousedown = (event) => event.preventDefault();
$("clear").onclick = () => setQuery("");
$("toggle-preview").onmousedown = (event) => event.preventDefault();
$("toggle-preview").onclick = () => {
  state.showsPreview = !state.showsPreview;
  updatePreviewButton();
  renderSide();
};
$("settings").onmousedown = (event) => event.preventDefault();
$("settings").onclick = () => invoke("open_settings").catch(failed);
$("settings").title = `Settings (${MOD},)`;
$("more").onmousedown = (event) => event.preventDefault();
$("more").onclick = () => ($menu.hidden ? showMainMenu() : hideMenu(true));
$("status-line").onclick = () => invoke("choose_folders").catch(failed);
$("update").onclick = () => invoke("offer_update").catch(failed);
$kinds.onmousedown = (event) => event.preventDefault();

function updatePreviewButton() {
  const button = $("toggle-preview");
  button.setAttribute("aria-pressed", String(state.showsPreview));
  button.title = state.showsPreview ? "Hide Preview" : "Show Preview";
  button.setAttribute("aria-label", button.title);
}

document.addEventListener("keydown", (event) => {
  if (state.composing || event.isComposing) return;   // an input method is composing: its keys
  if (!$menu.hidden) {
    handleMenuKey(event);
    return;
  }
  const modifier = isMac ? event.metaKey : event.ctrlKey;
  const plain = !event.altKey && !event.shiftKey && !event.ctrlKey && !event.metaKey;
  const onMedia = isMediaTarget(event.target);
  const onControl = isControlTarget(event.target);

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
      case "c":
        copyResult(event, state.hasResults && state.query.trim() ? selectedHit() : null, state.navigated, flashCopyFeedback);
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
      if (!plain || !(state.navigated || !$big.hidden) || !state.hasResults || !state.query.trim() || !selectedHit()) return;
      event.preventDefault();
      toggleBig();
      return;
    case "ArrowDown":
    case "ArrowUp":
      if (onMedia || !plain || !rows().length) return;
      event.preventDefault();
      move(event.key === "ArrowDown" ? columns() : -columns());
      return;
    case "ArrowLeft":
    case "ArrowRight":
      if (onMedia || !plain || !state.navigated || !rows().length) return;
      event.preventDefault();
      move(event.key === "ArrowRight" ? 1 : -1);
      return;
    case "Enter": {
      // Let focused buttons (Open, Show in Explorer, filter chips, Settings, Close, Retry) and media activate natively.
      if (onMedia || onControl) return;
      const hit = state.hasResults && state.query.trim() ? selectedHit() : null;
      if (!hit) return;
      if (modifier && !event.altKey && !event.shiftKey) reveal(hit);
      else if (plain) open(hit);
      else return;
      closeBig();
      event.preventDefault();
      return;
    }
    case "Escape":
      if (!$big.hidden) {
        event.preventDefault();
        closeBig();
        return;
      }
      if (!$query.value) return;
      event.preventDefault();
      setQuery("");
      return;
  }
  // Typing anywhere goes to the field (except Space/controls/media).
  if (event.key.length === 1 && event.key !== " " && !onMedia && !event.ctrlKey && !event.metaKey && !event.altKey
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
      state.composing = false;
      state.filter = info.search.kind || null;
      setQuery(info.search.query || "");
      return;
    }
    if (foldersChanged || hasCodeChanged) {
      state.lastAll = null;
      if (hadNoFolders || foldersChanged) loadIndexed();
      if (state.query.trim() && (hadNoFolders || hasCodeChanged)) run({ immediate: true });
      else render();
    } else if (hotkeyChanged) {
      if (!state.query.trim() && state.info.folders.length) {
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

tauri.event.listen("state", ({ payload }) => {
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
      if (hadNoFolders && state.query.trim()) run({ immediate: true });
      else if (!state.query.trim()) renderContent();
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
    if (isCode() && state.query.trim()) run({ immediate: true }); else render();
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
  if (!state.query.trim() && state.info.folders.length) {
    $content.querySelector(".about")?.replaceWith(about());
  }
});

tauri.event.listen("helper", ({ payload }) => {
  const { from, event } = payload;
  if (from === "search" && (event.event === "ready" || event.event === "exit" || event.event === "ended")) {
    clearRenders();
    state.lastAll = null;
  }
});

// The panel handed its search over (Ctrl+O, "Show all…"): this window was already open.
tauri.event.listen("window-search", ({ payload }) => {
  state.composing = false;
  state.navigated = false;
  state.filter = payload.kind || null;
  setQuery(payload.query || "");
  $query.focus();
});

window.addEventListener("digup-home-ready", () => {
  if (!state.hasResults || !state.query.trim()) return;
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
  }
});

window.addEventListener("focus", () => {
  ask({ op: "prewarm" }).catch(() => {});
  refreshInfo();
});

// Its size, for the next time it opens (the shell keeps it when the window closes).
let sizeTimer = null;
function reportSize() {
  invoke("window_resized", { width: window.innerWidth, height: window.innerHeight }).catch(() => {});
}
window.addEventListener("resize", () => {
  clearTimeout(sizeTimer);
  sizeTimer = setTimeout(reportSize, 300);
});
reportSize();

/// What's indexed of each kind under the chosen folders (the home's counts), at most every two seconds while indexing.
let indexedTimer = null;
function loadIndexed() {
  if (indexedTimer) return;
  indexedTimer = setTimeout(async () => {
    indexedTimer = null;
    try {
      const reply = await ask({ op: "summaries" });
      const kinds = {};
      for (const root of reply.roots || []) {
        for (const [kind, count] of Object.entries(root.kinds || {})) kinds[kind] = (kinds[kind] || 0) + count;
      }
      state.indexed = kinds;
      if (!state.query.trim() && state.info.folders.length) {
        $content.querySelector(".about")?.replaceWith(about());
      }
    } catch {
      // The home goes without the counts.
    }
  }, state.indexed ? 2000 : 0);
}

async function start() {
  try {
    const info = await invoke("window_info");
    state.info = { ...state.info, ...info };
    state.app = info.state || {};
    if (info.search) {
      state.filter = info.search.kind || null;
      $query.value = info.search.query || "";
      state.query = $query.value;
      $("clear").hidden = !state.query;
    }
  } catch (error) {
    state.error = String(error);
  }
  updatePreviewButton();
  render();
  loadIndexed();
  $query.focus();
  if (state.query) run({ immediate: true });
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
      .then((copied) => invoke("debug_report", { report: { copied, path: selectedHit()?.path } }));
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
