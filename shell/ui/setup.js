// DigUp's setup window: what to search and the shortcut, with the model downloading in the background from the moment
// it opens (the shell starts that), as the Mac app's onboarding does. Folders show what's in them and how long their
// first pass takes (`digup estimate`; the times once the helper has timed this computer with the model), and open to
// their subfolders. Indexing starts as the folders step is left; the last step shows it going (the download, then the
// files, with the time left) until Open DigUp opens the window. Choose Folders later is the folders step alone, with Save folders.
// `?code`: the folders step for code search (Settings > Code > Add code folders): folders with code, each with the time
// its code takes to read and its index's size, open to their repositories.
"use strict";

const tauri = window.__TAURI__;
const invoke = (command, args) => tauri.core.invoke(command, args);
const isMac = /Mac/.test(navigator.platform);
const isWindows = /Win/.test(navigator.platform);
// A first launch that finds code in the home folder also asks about code search, after the folders (`code`).
let PAGES = ["welcome", "folders", "shortcut", "ready"];
const PAGE_TITLES = {
  welcome: "Welcome",
  folders: "Folders",
  code: "Code",
  shortcut: "Shortcut",
  ready: "Ready",
};
const SHORT_LIST = 6;   // subfolders shown before "Show N more"

// Local stroke SVG icon helper (16px/18px, viewBox="0 0 24 24", stroke-width="1.75", DOM-constructed).
const SVG_NS = "http://www.w3.org/2000/svg";
const ICON_PATHS = {
  chevronRight: "M9 6l6 6-6 6",
};

function iconSvg(name, size = 16) {
  const svg = document.createElementNS(SVG_NS, "svg");
  svg.setAttribute("viewBox", "0 0 24 24");
  svg.setAttribute("width", String(size));
  svg.setAttribute("height", String(size));
  svg.setAttribute("fill", "none");
  svg.setAttribute("stroke", "currentColor");
  svg.setAttribute("stroke-width", "1.75");
  svg.setAttribute("stroke-linecap", "round");
  svg.setAttribute("stroke-linejoin", "round");
  svg.setAttribute("aria-hidden", "true");
  svg.setAttribute("focusable", "false");
  const path = document.createElementNS(SVG_NS, "path");
  path.setAttribute("d", ICON_PATHS[name] || "");
  svg.append(path);
  return svg;
}

function openVinoTargetLabel(model) {
  if (model && typeof model.hardware === "string" && model.hardware.trim()) {
    return model.hardware.trim();
  }
  if (info.hasIntelNpu && info.hasIntelGpu) return "Intel NPU and GPU";
  if (info.hasIntelGpu) return "Intel GPU";
  if (info.hasIntelNpu) return "Intel NPU";
  return "OpenVINO";
}

function getOpenVinoStage(stageKey, hwLabel) {
  const target = hwLabel || "OpenVINO";
  const stages = {
    downloading_uv: {
      step: 1,
      short: "Downloading installer (1/4)",
      label: "Downloading OpenVINO runtime installer",
      note: "Step 1 of 4: Downloading the uv runtime tool once (verified by SHA-256).",
    },
    installing_python: {
      step: 2,
      short: "Installing Python (2/4)",
      label: "Installing OpenVINO Python runtime",
      note: `Step 2 of 4: Setting up an isolated Python environment for ${target}.`,
    },
    installing_packages: {
      step: 3,
      short: "Installing OpenVINO (3/4)",
      label: `Installing OpenVINO for ${target}`,
      note: "Step 3 of 4: Installing OpenVINO and tokenizer packages. This may take a couple of minutes.",
    },
    probing: {
      step: 4,
      short: "Checking hardware (4/4)",
      label: `Checking ${target} hardware`,
      note: `Step 4 of 4: Verifying OpenVINO access to ${target}.`,
    },
  };
  return stages[stageKey] || null;
}

function isOpenVinoSetupState(state) {
  return state === "npu_setup" || state === "openvino_setup";
}

const $ = (id) => document.getElementById(id);
let page = 0;
let lastRenderedPage = -1;
let firstTime = true;
// Each step's estimates start when its page shows, so a first launch looks at nothing before the Welcome page said
// it would (Choose Folders later opens on the folders page, and starts at once).
let estimatesStarted = false;
let codeEstimatesStarted = false;
let codeEstimating = 0;
let codeSaved = false;
let saving = false;
let loadFailed = false;
let loadingInfo = true;
let retryingModel = false;
let retryingIndex = false;
let resumingIndex = false;
let cancelShortcut = null;
let readyTimer = null;
let copyCmdTimer = null;
let gotLiveState = false;
let gotLiveModel = false;
let pendingEstimateRerun = false;
let pendingCodeEstimateRerun = false;
let info = { offered: [], chosen: [], skipped: [], hotkey: "", model: { state: "checking" }, state: {}, auto: false };
const codeMode = new URLSearchParams(location.search).has("code");

// MARK: Paths
// The helper reports folders with forward slashes; on Windows the shell gives them with backslashes, and case doesn't
// matter. Folders are kept as the helper spells them and handed back as the system does.

function canon(path) {
  const s = (path || "").replaceAll("\\", "/");
  if (/^[A-Za-z]:\/+$/.test(s)) return s.slice(0, 2) + "/";
  if (/^\/+$/.test(s)) return "/";
  return s.replace(/\/+$/, "");
}
function key(path) { return isWindows ? canon(path).toLowerCase() : canon(path); }
function same(a, b) { return key(a) === key(b); }
function inside(path, folder) {
  const p = key(path), f = key(folder);
  if (!p || !f || p === f) return false;
  return f.endsWith("/") ? p.startsWith(f) : p.startsWith(f + "/");
}
function parentOf(path) {
  const c = canon(path);
  if (c === "/" || /^[A-Za-z]:\/$/.test(c)) return c;
  const idx = c.lastIndexOf("/");
  if (idx < 0) return c;
  if (idx === 0) return "/";
  const head = c.slice(0, idx);
  return /^[A-Za-z]:$/.test(head) ? head + "/" : head;
}
function native(path) { return isWindows ? canon(path).replaceAll("/", "\\") : canon(path); }
function nameOf(path) {
  const c = canon(path);
  if (c === "/") return "/";
  if (/^[A-Za-z]:\/$/.test(c)) return isWindows ? c.replace("/", "\\") : c;
  return c.split("/").filter(Boolean).pop() || path;
}
function unique(paths) { return paths.filter((path, index) => paths.findIndex((other) => same(other, path)) === index); }
// Folders the crawl never enters from above (the engine's Rules.skippedFolderNames), with hidden and .noindex ones.
const UNWALKED = new Set(["node_modules", "bower_components", "venv", "site-packages", "__pycache__", "DerivedData", "Pods", "Carthage"]);
/// Whether a walk of `folder` gets to `path`: inside it, with no hidden, .noindex or developer folder on the way. Chosen
/// on their own those are read whole, so a choice of one inside a chosen folder stands (the engine's FolderSelection).
function reaches(path, folder) {
  if (!inside(path, folder)) return false;
  const base = canon(folder);
  const start = base.endsWith("/") ? base.length : base.length + 1;
  return !canon(path).slice(start).split("/")
    .some((part) => part.startsWith(".") || part.endsWith(".noindex") || UNWALKED.has(part));
}

function hasTextSelection() {
  const sel = window.getSelection();
  return Boolean(sel && !sel.isCollapsed);
}

// MARK: Errors & Focus helpers

function showPageError(message, withRetry = false) {
  const el = $("page-error");
  const textEl = $("page-error-text");
  const retryBtn = $("page-error-retry");
  if (!el || !textEl) return;
  textEl.textContent = String(message || "");
  el.hidden = !message;
  if (retryBtn) retryBtn.hidden = !withRetry;
}

function clearPageError() {
  const el = $("page-error");
  const textEl = $("page-error-text");
  const retryBtn = $("page-error-retry");
  if (!el || !textEl) return;
  textEl.textContent = "";
  el.hidden = true;
  if (retryBtn) retryBtn.hidden = true;
}

$("page-error-retry")?.addEventListener("click", () => {
  if (loadingInfo) return;
  start();
});

function captureFocusId(container) {
  const active = document.activeElement;
  if (active && container && container.contains(active) && active.dataset?.focusId) {
    return active.dataset.focusId;
  }
  return null;
}

function restoreFocusId(container, focusId) {
  if (!focusId || !container) return;
  for (const el of container.querySelectorAll("[data-focus-id]")) {
    if (el.dataset.focusId === focusId) {
      el.focus({ preventScroll: true });
      return;
    }
  }
}

// MARK: The selection (the engine's FolderSelection): chosen folders, minus the folders skipped inside them

const selection = {
  chosen: [],
  skipped: [],
  isSearched(path) {
    return this.chosen.some((folder) => (same(path, folder) || reaches(path, folder))
      && !this.skipped.some((skip) => inside(skip, folder) && (same(path, skip) || inside(path, skip))));
  },
  /// A folder's checkbox: mixed when any descendant subfolder is skipped (it's searched) or chosen (it isn't).
  mark(folder) {
    if (this.isSearched(folder)) {
      return this.skipped.some((skip) => inside(skip, folder) && !this.isSearched(skip)) ? "mixed" : "on";
    }
    return this.chosen.some((chosen) => inside(chosen, folder)) ? "mixed" : "off";
  },
  /// A folder and all its descendants: all of it, or none of it.
  setFolder(folder, on) {
    this.skipped = this.skipped.filter((skip) => !inside(skip, folder));
    this.chosen = this.chosen.filter((chosen) => !inside(chosen, folder));
    this.setSubfolder(folder, on);
  },
  setSubfolder(folder, on) {
    if (on) {
      this.skipped = this.skipped.filter((skip) => !same(skip, folder));
      if (!this.isSearched(folder)) this.chosen.push(folder);
    } else {
      this.chosen = this.chosen.filter((chosen) => !same(chosen, folder));
      if (this.isSearched(folder)) this.skipped.push(folder);
    }
  },
  /// What the indexer gets: the chosen folders, without those another one already searches whole.
  folders() {
    const all = unique(this.chosen);
    return all.filter((folder) => !all.some((other) => !same(other, folder) && reaches(folder, other)
      && !this.skipped.some((skip) => inside(skip, other) && (same(folder, skip) || inside(folder, skip)))));
  },
  /// The skips that leave something out (inside a folder that's searched).
  skips() {
    const folders = this.folders();
    return unique(this.skipped).filter((skip) => folders.some((folder) => inside(skip, folder)));
  },
};

// MARK: Folders

const rows = [];                 // the folders listed, as the helper spells them
const estimates = new Map();     // key(folder) -> the helper's estimate of it
const open = new Set();          // key(folder) of folders showing their subfolders
const showAll = new Set();       // folders showing all of their subfolders
let calibrated = false;          // the times are this computer's (timed with the model, or measured by indexing)
let estimating = 0;

function addRow(path) {
  if (rows.some((row) => same(row, path))) return false;
  rows.push(canon(path));
  return true;
}

/// Promotes any chosen subfolder whose parent has been estimated without listing it in `answer.subfolders`
/// (e.g. hidden or empty folders chosen explicitly) so it never becomes invisible/unremovable.
function promoteUnlistedChosenSubfolders() {
  const promoted = [];
  for (const chosen of selection.chosen) {
    if (rows.some((row) => same(row, chosen))) continue;
    const parentRow = rows.find((row) => same(parentOf(chosen), row));
    if (!parentRow) {
      if (addRow(chosen)) promoted.push(chosen);
      continue;
    }
    const parentAns = estimates.get(key(parentRow));
    if (!parentAns) continue; // still estimating parent
    const subs = parentAns.subfolders || [];
    if (!subs.some((sub) => same(sub.folder, chosen))) {
      if (addRow(chosen)) promoted.push(chosen);
    }
  }
  return promoted;
}

/// The helper's look at these folders (one answer per folder, with its subfolders), or again for all of them once
/// this computer has been timed.
async function estimate(paths) {
  if (!paths.length) return;
  estimating += 1;
  renderFolders();
  let promoted = [];
  try {
    const answers = await invoke("estimate", { folders: paths.map(native), code: codeMode });
    const list = Array.isArray(answers) ? answers : [];
    const matchedKeys = new Set();
    for (const answer of list) {
      if (answer && answer.folder) {
        const ak = key(answer.folder);
        estimates.set(ak, answer);
        matchedKeys.add(ak);
        if (answer.readable !== false && answer.calibrated !== false) calibrated = true;
      }
    }
    // Positional fallback when the helper canonicalizes a symlinked path so `answer.folder` differs from `paths[i]`.
    for (let i = 0; i < paths.length; i += 1) {
      const pk = key(paths[i]);
      if (!matchedKeys.has(pk) && list.length === paths.length && list[i]) {
        estimates.set(pk, list[i]);
        if (list[i].readable !== false && list[i].calibrated !== false) calibrated = true;
      } else if (!estimates.has(pk)) {
        estimates.set(pk, { folder: paths[i], failed: true, files: {}, seconds: 0 });
      }
    }
    promoted = promoteUnlistedChosenSubfolders();
  } catch {
    for (const path of paths) {
      if (!estimates.has(key(path))) estimates.set(key(path), { folder: path, failed: true, files: {}, seconds: 0 });
    }
  } finally {
    estimating = Math.max(0, estimating - 1);
  }
  renderFolders();
  if (promoted.length) {
    estimate(promoted);
  } else if (pendingEstimateRerun && estimating === 0) {
    pendingEstimateRerun = false;
    if (rows.length) estimate([...rows]);
  }
}

/// What a folder adds as checked now: all of it but its unchecked subfolders, or just its checked ones.
function partOf(row) {
  const answer = estimates.get(key(row));
  const part = { seconds: 0, later: 0, bytes: 0, files: {}, kinds: {} };
  if (!answer) return null;
  const add = (est, sign) => {
    part.seconds += sign * (est.seconds || 0);
    part.bytes += sign * (est.bytes || 0);
    part.later += sign * (est.later_seconds || 0);
    for (const [kind, count] of Object.entries(est.files || {})) part.files[kind] = (part.files[kind] || 0) + sign * count;
    for (const [kind, seconds] of Object.entries(est.kind_seconds || {})) {
      part.kinds[kind] = (part.kinds[kind] || 0) + sign * seconds;
    }
  };
  const subfolders = answer.subfolders || [];
  if (!selection.isSearched(row)) {
    for (const subfolder of subfolders) if (selection.isSearched(subfolder.folder)) add(subfolder, 1);
    return part;
  }
  // Inside another listed folder that searches it: counted there.
  if (rows.some((other) => !same(other, row) && inside(row, other) && selection.isSearched(other))) return part;
  add(answer, 1);
  for (const subfolder of subfolders) if (!selection.isSearched(subfolder.folder)) add(subfolder, -1);
  return part;
}

/// The whole selection: files and seconds by kind, and the first pass and the rest of long files.
function selectionPart() {
  const total = { seconds: 0, later: 0, bytes: 0, files: {}, kinds: {} };
  for (const row of rows) {
    const part = partOf(row);
    if (!part) continue;
    total.seconds += Math.max(0, part.seconds);
    total.bytes += Math.max(0, part.bytes);
    total.later += Math.max(0, part.later);
    for (const [kind, count] of Object.entries(part.files)) total.files[kind] = (total.files[kind] || 0) + Math.max(0, count);
    for (const [kind, seconds] of Object.entries(part.kinds)) total.kinds[kind] = (total.kinds[kind] || 0) + Math.max(0, seconds);
  }
  return total;
}

function renderFolders() {
  const list = $("folder-list");
  const mainEl = list.closest("main");
  const scroll = mainEl.scrollTop;
  const focusId = captureFocusId(list);
  list.replaceChildren(...rows.map(folderBox));
  if (codeMode && !rows.length) {
    list.append(element("p", "note", "No code folders found in your home folder. Add folders that hold your repositories."));
  }
  mainEl.scrollTop = scroll;
  restoreFocusId(list, focusId);
  renderFooter();
}

function folderBox(row) {
  const rowKey = key(row);
  const label = nameOf(row);
  const answer = estimates.get(rowKey);
  const mark = selection.mark(row);
  const subfolders = answer?.subfolders || [];
  const isOpen = open.has(rowKey) && subfolders.length > 0;
  const box = element("div", "folder-box" + (mark === "off" ? " off" : ""));
  const header = element("div", "folder");
  const disclosure = element("button", "disclosure" + (isOpen ? " open" : ""));
  disclosure.type = "button";
  disclosure.append(iconSvg("chevronRight", 16));
  disclosure.disabled = !subfolders.length;
  disclosure.setAttribute("aria-expanded", String(isOpen));
  disclosure.setAttribute("aria-label", isOpen ? `Hide subfolders of ${label}` : `Show subfolders of ${label}`);
  disclosure.title = isOpen ? "Hide subfolders" : "Show subfolders";
  disclosure.dataset.focusId = `open:${rowKey}`;
  disclosure.onclick = (event) => {
    event.stopPropagation();
    if (open.has(rowKey)) open.delete(rowKey); else open.add(rowKey);
    renderFolders();
  };
  const check = checkbox(mark, () => {
    clearPageError();
    selection.setFolder(row, mark !== "on");
    renderFolders();
  }, `Include ${label}`, `check:${rowKey}`);
  const text = element("div", "text");
  text.append(element("div", "name", label));
  // Unchecked, a folder shows all it holds (what checking it would take); else what's searched of it.
  const part = mark === "off" ? wholePart(answer) : partOf(row);
  if (answer?.failed) text.append(element("div", "counts", "Could not inspect folder. It can still be indexed."));
  else if (answer?.readable === false) text.append(element("div", "counts problem", "Cannot read folder"));
  else if (part && Object.values(part.files).some((count) => count > 0)) text.append(element("div", "counts", countsText(part.files)));
  else text.append(element("div", "path", answer ? (Object.keys(answer.files || {}).length ? "No supported files in selected subfolders" : codeMode ? "No code files" : "No supported files") : native(row)));
  header.append(disclosure, check, text);
  if (answer && !answer.failed && answer.readable !== false && calibrated) header.append(timeOf(part, mark === "off"));
  else if (!answer) header.append(element("div", "time quiet", "Checking"));
  header.onclick = (event) => {
    if (event.target.closest("button, input") || hasTextSelection()) return;
    clearPageError();
    selection.setFolder(row, mark !== "on");
    renderFolders();
  };
  box.append(header);
  if (isOpen) {
    const list = element("div", "subfolders");
    const all = showAll.has(rowKey);
    for (const subfolder of all ? subfolders : subfolders.slice(0, SHORT_LIST)) list.append(subfolderRow(subfolder));
    if (!all && subfolders.length > SHORT_LIST) {
      const more = element("button", "more", `Show ${subfolders.length - SHORT_LIST} more`);
      more.type = "button";
      more.dataset.focusId = `more:${rowKey}`;
      more.onclick = () => { showAll.add(rowKey); renderFolders(); };
      list.append(more);
    }
    box.append(list);
  }
  return box;
}

function wholePart(answer) {
  return answer ? { seconds: answer.seconds || 0, later: answer.later_seconds || 0, bytes: answer.bytes || 0,
                    files: answer.files || {} } : null;
}

function subfolderRow(subfolder) {
  const on = selection.isSearched(subfolder.folder);
  const label = nameOf(subfolder.folder);
  const subKey = key(subfolder.folder);
  const item = element("div", "subfolder" + (on ? "" : " off"));
  const toggle = () => {
    clearPageError();
    selection.setSubfolder(subfolder.folder, !on);
    renderFolders();
  };
  const counts = countsText(subfolder.files || {}) + (codeMode && subfolder.bytes ? `, ${roughBytes(subfolder.bytes)}` : "");
  item.append(
    checkbox(on ? "on" : "off", toggle, `Include subfolder ${label}`, `sub:${subKey}`),
    element("span", "name", label),
    element("span", "counts", counts),
  );
  if (calibrated) item.append(timeOf({ seconds: subfolder.seconds, later: subfolder.later_seconds }, !on, true));
  item.onclick = (event) => { if (!event.target.closest("input") && !hasTextSelection()) toggle(); };
  return item;
}

function checkbox(mark, action, ariaLabel, focusId) {
  const box = document.createElement("input");
  box.type = "checkbox";
  box.checked = mark === "on";
  box.indeterminate = mark === "mixed";
  box.setAttribute("aria-checked", mark === "mixed" ? "mixed" : mark === "on" ? "true" : "false");
  if (ariaLabel) box.setAttribute("aria-label", ariaLabel);
  if (focusId) box.dataset.focusId = focusId;
  box.onclick = (event) => {
    event.preventDefault();   // the selection decides what it shows
    action();
  };
  return box;
}

/// "about 4 min" (and "+ 2 min later" for the rest of long files).
function timeOf(part, quiet, small) {
  const time = element("div", "time");
  const seconds = part?.seconds || 0;
  time.textContent = seconds < 1 ? (small ? "" : "-") : `about ${roughDuration(seconds)}`;
  if (codeMode) {
    if (!small && (part?.bytes || 0) > 0) time.append(element("small", "", roughBytes(part.bytes)));
    time.title = "Estimated first-pass indexing time and index size. Later updates only read changed files.";
  } else {
    if (!small && (part?.later || 0) >= 30) time.append(element("small", "", `+ ${roughDuration(part.later)} later`));
    time.title = "Estimated first-pass indexing time on this computer. Long PDFs and documents finish remaining pages afterward.";
  }
  if (quiet) time.classList.add("quiet");
  return time;
}

/// "1,204 pictures, 37 PDFs, 12 documents, 3 videos"
function countsText(files) {
  const part = (count, one, many) => (count > 0 ? `${count.toLocaleString()} ${count === 1 ? one : many}` : null);
  if (codeMode) return part(files.code, "code file", "code files") || "No code files";
  return [
    part((files.image || 0) + (files.screenshot || 0), "picture", "pictures"),
    part(files.pdf, "PDF", "PDFs"),
    part(files.doc, "document", "documents"),
    part(files.audio, "recording", "recordings"),
    part(files.video, "video", "videos"),
  ].filter(Boolean).join(", ") || "No supported files";
}

/// Formats a byte count into a rough human-readable unit (KB, MB, GB).
function roughBytes(count) {
  if (count < 1e6) return `${Math.max(1, Math.round(count / 1e3))} KB`;
  if (count < 1e9) return `${Math.round(count / 1e6)} MB`;
  return `${(count / 1e9).toFixed(1)} GB`;
}

/// "45 s", "4 min", "1.5 h": the precision an estimate deserves (the Mac app's roughDuration).
function roughDuration(seconds) {
  if (seconds < 90) return `${Math.round(seconds)} s`;
  if (seconds < 5400) return `${Math.round(seconds / 60)} min`;
  return `${(seconds / 3600).toFixed(1)} h`;
}

$("add-folder").addEventListener("click", async () => {
  const button = $("add-folder");
  clearPageError();
  button.disabled = true;
  try {
    const picked = (await invoke("pick_folders")).map(canon);
    const added = [];
    for (const path of picked) {
      // A visible subfolder of a folder listed opens there, checked; otherwise list it as its own row so it's visible.
      const listed = rows.find((row) => inside(path, row) && same(parentOf(path), row));
      const listedSubs = listed ? (estimates.get(key(listed))?.subfolders || []) : [];
      if (listed && listedSubs.some((sub) => same(sub.folder, path))) {
        open.add(key(listed));
        showAll.add(key(listed));
      } else if (!rows.some((row) => same(row, path))) {
        if (addRow(path)) added.push(path);
      }
      selection.setSubfolder(path, true);
    }
    renderFolders();
    if (added.length) estimate(added);
  } catch (error) {
    showPageError(error);
  } finally {
    button.disabled = false;
  }
});

// MARK: The code step (a first launch that finds folders with code)

const codeRows = [];
const codeChosen = new Set();
const codeEstimates = new Map();
let codeCalibrated = false;

function addCodeRow(path) {
  if (codeRows.some((row) => same(row, path))) return false;
  codeRows.push(canon(path));
  return true;
}

function renderCode() {
  const list = $("code-list");
  const focusId = captureFocusId(list);
  const timesReady = calibrated || codeCalibrated;
  list.replaceChildren(...codeRows.map((folder) => {
    const fKey = key(folder);
    const label = nameOf(folder);
    const on = codeChosen.has(fKey);
    const box = element("div", "folder-box" + (on ? "" : " off"));
    const row = element("div", "folder");
    const toggle = () => {
      clearPageError();
      if (on) codeChosen.delete(fKey); else codeChosen.add(fKey);
      renderCode();
    };
    const text = element("div", "text");
    text.append(element("div", "name", label));
    const answer = codeEstimates.get(fKey);
    const codeCount = answer?.files?.code || 0;
    let subtitle = native(folder);
    if (answer?.failed) subtitle = "Could not estimate. It can still be indexed.";
    else if (answer?.readable === false) subtitle = "Cannot read folder";
    else if (answer) subtitle = codeCount ? `${codeCount.toLocaleString()} ${codeCount === 1 ? "code file" : "code files"}` : "No code files";
    text.append(element("div", answer?.readable === false ? "counts problem" : (answer ? "counts" : "path"), subtitle));
    row.append(checkbox(on ? "on" : "off", toggle, `Include code folder ${label}`, `code:${fKey}`), text);
    if (answer && !answer.failed && answer.readable !== false && codeCount && timesReady) {
      const time = element("div", "time" + (on ? "" : " quiet"),
                           answer.seconds < 1 ? "under a second" : `about ${roughDuration(answer.seconds)}`);
      if (answer.bytes > 0) time.append(element("small", "", roughBytes(answer.bytes)));
      row.append(time);
    } else if (!answer) {
      row.append(element("div", "time quiet", "Checking"));
    }
    row.onclick = (event) => { if (!event.target.closest("input") && !hasTextSelection()) toggle(); };
    box.append(row);
    return box;
  }));
  restoreFocusId(list, focusId);
  renderFooter();
}

async function estimateCode(paths = null) {
  const targets = (paths && paths.length) ? paths : [...codeRows];
  if (!targets.length) return;
  codeEstimating += 1;
  renderFooter();
  try {
    const answers = await invoke("estimate", { folders: targets.map(native), code: true });
    const list = Array.isArray(answers) ? answers : [];
    const matchedKeys = new Set();
    for (const answer of list) {
      if (answer && answer.folder) {
        const ak = key(answer.folder);
        codeEstimates.set(ak, answer);
        matchedKeys.add(ak);
        if (answer.readable !== false && answer.calibrated !== false) codeCalibrated = true;
      }
    }
    // Positional fallback when the helper canonicalizes symlinked paths.
    for (let i = 0; i < targets.length; i += 1) {
      const pk = key(targets[i]);
      if (!matchedKeys.has(pk) && list.length === targets.length && list[i]) {
        codeEstimates.set(pk, list[i]);
        if (list[i].readable !== false && list[i].calibrated !== false) codeCalibrated = true;
      } else if (!codeEstimates.has(pk)) {
        codeEstimates.set(pk, { folder: targets[i], failed: true, files: {}, seconds: 0, bytes: 0 });
      }
    }
  } catch {
    for (const folder of targets) {
      if (!codeEstimates.has(key(folder))) {
        codeEstimates.set(key(folder), { folder, failed: true, files: {}, seconds: 0, bytes: 0 });
      }
    }
  } finally {
    codeEstimating = Math.max(0, codeEstimating - 1);
  }
  if (PAGES[page] === "code") renderCode();
  else renderFooter();
  if (pendingCodeEstimateRerun && codeEstimating === 0) {
    pendingCodeEstimateRerun = false;
    if (codeRows.length) estimateCode([...codeRows]);
  }
}

$("add-code-folder")?.addEventListener("click", async () => {
  const button = $("add-code-folder");
  clearPageError();
  button.disabled = true;
  try {
    const picked = (await invoke("pick_folders")).map(canon);
    const added = [];
    for (const path of picked) {
      if (addCodeRow(path)) added.push(path);
      codeChosen.add(key(path));
    }
    renderCode();
    if (added.length) estimateCode(added);
  } catch (error) {
    showPageError(error);
  } finally {
    button.disabled = false;
  }
});

// MARK: Pages

function renderStepHeader() {
  const header = $("setup-header");
  if (!header) return;
  if (!firstTime || loadingInfo || loadFailed) {
    header.hidden = true;
    return;
  }
  header.hidden = false;
  $("setup-step-label").textContent = `Step ${page + 1} of ${PAGES.length}`;
  const crumbs = $("setup-breadcrumbs");
  if (crumbs) {
    crumbs.replaceChildren(...PAGES.map((name, index) => {
      const li = element("li", "setup-crumb" + (index < page ? " done" : index === page ? " current" : ""));
      if (index === page) li.setAttribute("aria-current", "step");
      li.textContent = PAGE_TITLES[name] || name;
      return li;
    }));
  }
}

function render(focusHeading = false) {
  const pageChanged = page !== lastRenderedPage;
  lastRenderedPage = page;
  if (PAGES[page] !== "shortcut") stopShortcutRecording(false);
  if (!loadFailed) clearPageError();
  const loadingEl = $("setup-loading");
  if (loadingEl) loadingEl.hidden = true;
  for (const name of ["welcome", "folders", "code", "shortcut", "ready"]) {
    const sec = $(name);
    if (sec) sec.hidden = name !== PAGES[page];
  }
  renderStepHeader();
  $("back").hidden = firstTime ? page === 0 || page === PAGES.length - 1 : false;
  $("back").textContent = firstTime ? "Back" : "Cancel";
  syncModelVisibility();
  renderFooter();
  if (PAGES[page] === "ready") renderProgress();
  if (PAGES[page] === "code") renderCode();
  if (PAGES[page] === "folders" && !estimatesStarted) {
    estimatesStarted = true;
    estimate([...rows]);
  }
  if (PAGES[page] === "code" && !codeEstimatesStarted) {
    codeEstimatesStarted = true;
    estimateCode([...codeRows]);
  }
  syncReadyTimer();
  if (pageChanged) {
    const mainEl = $("setup-main") || document.querySelector("main");
    if (mainEl) mainEl.scrollTop = 0;
    if (focusHeading) {
      const activeSection = $(PAGES[page]);
      const heading = activeSection && activeSection.querySelector("h1[tabindex], h2[tabindex]");
      if (heading) heading.focus({ preventScroll: true });
    }
  }
}

function renderFooter() {
  const current = PAGES[page];
  const hasFolders = selection.folders().length > 0;
  const selectedCodeCount = codeRows.filter((folder) => codeChosen.has(key(folder))).length;
  $("next").disabled = loadFailed || loadingInfo || saving || (current === "folders" && !hasFolders);
  $("back").disabled = saving || loadingInfo;

  if (loadingInfo) {
    $("next").textContent = "Loading";
  } else if (saving) {
    $("next").textContent = current === "ready" ? "Opening DigUp" : "Saving";
  } else if (!firstTime) {
    $("next").textContent = codeMode ? "Save code folders" : "Save folders";
  } else if (current === "welcome") {
    $("next").textContent = "Choose folders";
  } else if (current === "folders") {
    $("next").textContent = "Start indexing";
  } else if (current === "code") {
    $("next").textContent = selectedCodeCount > 0 ? "Save code folders" : "Skip for now";
  } else if (current === "shortcut") {
    $("next").textContent = "View progress";
  } else if (page === PAGES.length - 1) {
    $("next").textContent = "Open DigUp";
  } else {
    $("next").textContent = "Continue";
  }

  let summary = "";
  if (!loadingInfo && !loadFailed && current === "folders") {
    if (!hasFolders) summary = "Choose at least one folder";
    else if (estimating > 0 || rows.some((row) => selection.isSearched(row) && !estimates.has(key(row)))) summary = "Inspecting folders";
    // Turning code search on: what reading the code takes, and its index.
    else if (codeMode && !info.chosen.length) {
      const total = selectionPart();
      if (calibrated && total.seconds > 0) {
        summary = total.bytes > 0
          ? `About ${roughDuration(total.seconds)}, ${roughBytes(total.bytes)} index`
          : `About ${roughDuration(total.seconds)}`;
      }
    }
    // Later (Choose Folders) the folders searched already aren't read again: no first pass to tell.
    else if (!firstTime) summary = "";
    else if (calibrated) summary = `First pass: about ${roughDuration(selectionPart().seconds)}`;
    else summary = "Estimates appear after timing finishes";
  }
  if (!loadingInfo && !loadFailed && current === "code") {
    const selectedCodeFolders = codeRows.filter((folder) => codeChosen.has(key(folder)));
    if (!selectedCodeFolders.length) {
      summary = "Code search stays off";
    } else {
      const chosenAnswers = selectedCodeFolders.map((folder) => codeEstimates.get(key(folder)));
      const waiting = codeEstimating > 0 || chosenAnswers.some((answer) => !answer);
      const timesReady = calibrated || codeCalibrated;
      if (waiting) {
        summary = "Inspecting code folders";
      } else if (!timesReady) {
        summary = `${selectedCodeFolders.length} ${selectedCodeFolders.length === 1 ? "folder" : "folders"} selected`;
      } else {
        const valid = chosenAnswers.filter((answer) => answer && !answer.failed && answer.readable !== false);
        if (!valid.length) {
          summary = `${selectedCodeFolders.length} ${selectedCodeFolders.length === 1 ? "folder" : "folders"} selected`;
        } else {
          const seconds = valid.reduce((sum, answer) => sum + (answer.seconds || 0), 0);
          const size = valid.reduce((sum, answer) => sum + (answer.bytes || 0), 0);
          summary = size > 0
            ? `About ${roughDuration(Math.max(1, seconds))}, ${roughBytes(size)} index`
            : `About ${roughDuration(Math.max(1, seconds))}`;
        }
      }
    }
  }
  const summaryEl = $("summary");
  summaryEl.textContent = summary;
  summaryEl.title = summary;
  summaryEl.hidden = !summary;
}

$("next").addEventListener("click", async () => {
  if (saving || loadFailed || loadingInfo) return;
  stopShortcutRecording(false);
  clearPageError();
  const name = PAGES[page];
  if (name === "folders") {
    saving = true;
    renderFooter();
    try {
      // Indexing starts now (once the model is in), while the rest of setup goes on.
      await invoke(codeMode ? "set_code_folders" : "apply_setup_folders",
                   { folders: selection.folders().map(native), skipped: selection.skips().map(native) });
    } catch (error) {
      saving = false;
      renderFooter();
      showPageError(error);
      return;
    }
    saving = false;
    if (!firstTime) {
      invoke("close_window").catch(() => {});
      return;
    }
  }
  if (name === "code") {
    const folders = codeRows.filter((folder) => codeChosen.has(key(folder)));
    if (folders.length > 0 || codeSaved) {
      saving = true;
      renderFooter();
      try {
        await invoke("set_code_folders", { folders: folders.map(native), skipped: [] });
        codeSaved = folders.length > 0;
      } catch (error) {
        saving = false;
        renderFooter();
        showPageError(error);
        return;
      }
      saving = false;
    }
  }
  if (name === "ready") {
    saving = true;
    renderFooter();
    try {
      await invoke("finish_setup");
    } catch (error) {
      saving = false;
      renderFooter();
      showPageError(error);
    }
    return;
  }
  page += 1;
  render(true);
});

$("back").addEventListener("click", () => {
  if (saving || loadingInfo) return;
  stopShortcutRecording(false);
  clearPageError();
  if (!firstTime) {
    invoke("close_window").catch(() => {});
    return;
  }
  page = Math.max(0, page - 1);
  render(true);
});

/// Debug runs (--debug-setup): every offered folder, every page, then Open DigUp.
async function clickThrough() {
  while (page < PAGES.length - 1) {
    $("next").click();
    await new Promise((resolve) => setTimeout(resolve, 300));
  }
  $("next").click();
}

// MARK: The last step: the download, then indexing, as it goes

const progress = {
  state: {},                 // the shell's snapshot (status.rs)
  model: { state: "checking" },
  samples: [],               // the download: [time, bytes], the last few seconds of them
  pass: null,                // this indexing pass: {start, done: {kind: n}, total, doneFiles}
  rest: null,                // the rest of long files: {done, total, files}
};

function setText(el, text) {
  if (el && el.textContent !== text) el.textContent = text;
}

function setAttr(el, name, value) {
  if (!el) return;
  if (value == null) {
    if (el.hasAttribute(name)) el.removeAttribute(name);
  } else {
    const str = String(value);
    if (el.getAttribute(name) !== str) el.setAttribute(name, str);
  }
}

function formatPausedUntil(epochSec) {
  const targetMs = Number(epochSec) * 1000;
  if (!Number.isFinite(targetMs) || targetMs <= 0) return "";
  const diffMin = Math.ceil((targetMs - Date.now()) / 60000);
  if (diffMin <= 0) return "resumes soon";
  if (diffMin < 60) return `resumes in ${diffMin}m`;
  const d = new Date(targetMs);
  return `resumes at ${d.toLocaleTimeString(undefined, { hour: "2-digit", minute: "2-digit" })}`;
}

function expectedModelSizeText() {
  const expected = Number(info.expectedModelBytes);
  if (Number.isFinite(expected) && expected > 0) return roughBytes(expected);
  return "";
}

function renderWelcomePrivacy() {
  const el = $("welcome-privacy");
  if (!el) return;
  const size = expectedModelSizeText();
  const usesOv = info.usesOpenVino != null ? Boolean(info.usesOpenVino) : Boolean(info.hasIntelNpu || info.hasIntelGpu);
  if (size) {
    const detail = usesOv ? `${size}, including OpenVINO support` : size;
    el.textContent = `Everything stays on this computer. DigUp downloads its local model (${detail}) once, then works offline.`;
  } else {
    el.textContent = "Everything stays on this computer. DigUp downloads its local model once, then works offline.";
  }
}

function renderOpenVinoStageTrack(stageKey, hwLabel) {
  const track = $("npu-stage-track");
  if (!track) return;
  const stage = getOpenVinoStage(stageKey, hwLabel);
  if (!stage) {
    track.hidden = true;
    return;
  }
  track.hidden = false;
  setAttr(track, "aria-valuenow", stage.step);
  setAttr(track, "aria-valuetext", `${stage.label} (Step ${stage.step} of 4)`);
  const segs = track.querySelectorAll(".npu-stage-seg");
  segs.forEach((seg, idx) => {
    const stepNum = idx + 1;
    const nextCls = "npu-stage-seg" + (stepNum < stage.step ? " done" : stepNum === stage.step ? " active" : "");
    if (seg.className !== nextCls) seg.className = nextCls;
  });
}

function needsReadyTick() {
  if (PAGES[page] !== "ready") return false;
  const { state, model } = progress;
  if (model?.state === "downloading") return true;
  if (state?.paused) return Boolean(state.pausedUntil);
  if (state?.heldUntil) return false;
  return state?.activity === "indexing" || state?.activity === "finishing";
}

function stopReadyTimer() {
  if (readyTimer) {
    clearInterval(readyTimer);
    readyTimer = null;
  }
}

function syncReadyTimer() {
  if (needsReadyTick()) {
    if (!readyTimer) {
      readyTimer = setInterval(() => {
        if (!needsReadyTick()) {
          stopReadyTimer();
          return;
        }
        renderProgress();
      }, 1000);
    }
  } else {
    stopReadyTimer();
  }
}

function renderProgress() {
  const { state, model } = progress;
  const titleEl = $("ready-title");
  const what = $("progress-what"), left = $("progress-left"), bar = $("bar"), fill = $("bar-fill");
  const noteEl = $("progress-note"), actionsEl = $("progress-actions");
  const retryModelBtn = $("retry-model"), retryIdxBtn = $("retry-indexing"), resumeBtn = $("resume-indexing"), diagBtn = $("open-diagnostics");
  const hwLabel = openVinoTargetLabel(model);
  let title = "Ready to search";
  let fraction = null, busy = false, done = false, isWarn = false, isError = false;
  let label = "", time = "", note = "";
  let showStageTrack = false;
  let showRetryModel = false, showRetryIdx = false, retryIdxLabel = "Retry indexing";
  let showResume = false, showDiag = false;

  if (isOpenVinoSetupState(model.state)) {
    title = "Setting up DigUp";
    const stage = getOpenVinoStage(model.stage, hwLabel);
    label = stage ? stage.label : `Setting up OpenVINO for ${hwLabel}`;
    time = stage ? `Step ${stage.step} of 4` : "";
    busy = true;
    showStageTrack = Boolean(stage);
    note = stage
      ? stage.note
      : `Installing the OpenVINO runtime once so DigUp can accelerate indexing on ${hwLabel}.`;
  } else if (model.state === "checking") {
    title = "Setting up DigUp";
    const verifying = Number(model.total) > 0;
    label = verifying ? "Verifying model download" : "Checking model files";
    busy = true;
    note = verifying
      ? "Checking SHA-256 integrity of the downloaded model files."
      : "Checking whether the local AI model is already installed.";
  } else if (model.state === "downloading") {
    title = "Setting up DigUp";
    label = "Downloading model";
    fraction = model.total ? Math.max(0, Math.min(1, model.bytes / model.total)) : 0;
    const pct = Math.max(0, Math.min(100, Math.floor(fraction * 100)));
    const rate = downloadRate();
    time = `${pct}%` + (rate > 0 && model.total && model.total > model.bytes
      ? `, about ${roughDuration((model.total - model.bytes) / rate)} left` : "");
    const sizeText = model.total ? roughBytes(model.total) : expectedModelSizeText();
    note = sizeText
      ? `${sizeText}, one-time download. Indexing starts automatically once complete.`
      : "One-time download. Indexing starts automatically once complete.";
    if (model.problem) note = `${model.problem}. Retrying automatically.`;
  } else if (model.state === "waiting") {
    title = "Setting up DigUp";
    label = "Waiting for network";
    busy = true;
    note = "Download will resume automatically once your connection returns.";
  } else if (model.state === "failed") {
    title = "Action needed";
    const isOvFailure = Boolean(model.stage) || /npu|openvino|intel.?gpu|python|\buv\b/i.test(model.message || "");
    label = isOvFailure ? "OpenVINO setup could not finish" : "Model download stopped";
    isError = true;
    showRetryModel = true;
    showDiag = true;
    note = model.message || "The setup step stopped before finishing. Check your connection and try again.";
  } else if (state.measuring) {
    title = "Setting up DigUp";
    label = "Benchmarking compute hardware";
    busy = true;
    note = "Timing available devices once to select the fastest backend and estimate indexing speed.";
  } else if (state.activity === "failed") {
    title = "Action needed";
    label = state.line || "Indexing stopped";
    isError = true;
    showRetryIdx = true;
    retryIdxLabel = "Retry indexing";
    showDiag = true;
    note = state.lastError || "Open Settings > Diagnostics to inspect what went wrong.";
  } else if (state.paused) {
    title = "Indexing paused";
    const resumeText = state.pausedUntil ? formatPausedUntil(state.pausedUntil) : "";
    label = resumeText ? `Indexing paused (${resumeText})` : "Indexing is paused";
    time = state.pending > 0 ? `${state.pending.toLocaleString()} waiting` : "";
    isWarn = true;
    showResume = true;
    note = "Search works on indexed files. Resume whenever you want indexing to continue.";
  } else if (state.heldUntil) {
    title = "Scheduled for later";
    label = `Indexing scheduled for ${state.heldUntil}`;
    time = state.pending > 0 ? `${state.pending.toLocaleString()} waiting` : "";
    isWarn = true;
    showRetryIdx = true;
    retryIdxLabel = "Index now";
    note = `Outside your scheduled indexing hours. Search works now; indexing starts at ${state.heldUntil}.`;
  } else if (state.activity === "indexing" && state.indexing) {
    title = "Indexing your files";
    const { done: count, total } = state.indexing;
    label = "Reading your files";
    fraction = total ? Math.max(0, Math.min(1, count / total)) : 0;
    const seconds = timeLeft();
    time = `${count.toLocaleString()} of ${total.toLocaleString()}` + (seconds != null ? `, ${leftText(seconds)}` : "");
    note = "You can search now while remaining files are indexed in the background.";
  } else if (state.activity === "finishing") {
    title = "Indexing your files";
    const rest = progress.rest || state.rest || state.finishing;
    if (rest && rest.total > 0) {
      const files = rest.files || state.unfinished || 0;
      label = files > 0
        ? `Finishing ${files.toLocaleString()} long ${files === 1 ? "file" : "files"}`
        : "Finishing long files";
      fraction = Math.max(0, Math.min(1, (rest.done || 0) / rest.total));
      const pct = Math.max(0, Math.min(100, Math.floor(fraction * 100)));
      const later = selectionPart().later, pace = progress.pace || 1;
      time = `${pct}%` + (later > 0 ? `, ${leftText(later * (1 - fraction) * pace)}` : "");
    } else {
      const files = state.unfinished || 0;
      label = files > 0
        ? `Finishing ${files.toLocaleString()} long ${files === 1 ? "file" : "files"}`
        : "Finishing long files";
      if (state.progress != null) {
        fraction = Math.max(0, Math.min(1, state.progress));
        time = `${Math.max(0, Math.min(100, Math.floor(fraction * 100)))}%`;
      } else {
        busy = true;
      }
    }
    note = "Files are searchable while remaining pages of long PDFs and documents finish.";
  } else if ((state.pending || 0) > 0) {
    title = "Indexing your files";
    label = `${state.pending.toLocaleString()} ${state.pending === 1 ? "file" : "files"} queued`;
    busy = true;
    note = "Indexing continues in the background. You can search indexed files and filenames now.";
  } else if (state.activity === "idle" || (state.activity === "starting" && state.searchable > 0 && !state.pending)) {
    title = "Ready to search";
    label = state.searchable ? `${state.searchable.toLocaleString()} ${state.searchable === 1 ? "file" : "files"} indexed` : "Up to date";
    done = true;
    note = "Open DigUp from the window or press your shortcut in any app.";
  } else {
    title = "Setting up DigUp";
    label = "Scanning folders";
    busy = true;
    note = "Preparing the initial indexing pass for your chosen folders.";
  }

  setText(titleEl, title);
  setText(what, label);
  setText(left, time);
  if (bar.hidden !== showStageTrack) bar.hidden = showStageTrack;
  const barCls = "bar" + (busy ? " busy" : "") + (done ? " done" : "") + (isWarn ? " warn" : "") + (isError ? " error" : "");
  if (bar.className !== barCls) bar.className = barCls;
  const pct = done ? 100 : (busy || isError || isWarn || fraction == null ? null : Math.round(100 * Math.max(0, Math.min(1, fraction))));
  const nextWidth = busy || done || isError || isWarn ? "" : `${pct ?? 0}%`;
  if (fill.style.width !== nextWidth) fill.style.width = nextWidth;
  setAttr(bar, "aria-valuenow", pct);
  setAttr(bar, "aria-valuetext", time ? `${label} (${time})` : label);
  renderOpenVinoStageTrack(showStageTrack ? model.stage : null, hwLabel);

  setText(noteEl, note);
  if (noteEl.classList.contains("error") !== isError) noteEl.classList.toggle("error", isError);

  const anyAction = showRetryModel || showRetryIdx || showResume || showDiag;
  if (actionsEl && actionsEl.hidden !== !anyAction) actionsEl.hidden = !anyAction;
  if (retryModelBtn) {
    retryModelBtn.hidden = !showRetryModel;
    retryModelBtn.disabled = retryingModel;
    setText(retryModelBtn, retryingModel ? "Retrying" : "Retry download");
  }
  if (retryIdxBtn) {
    retryIdxBtn.hidden = !showRetryIdx;
    retryIdxBtn.disabled = retryingIndex;
    setText(retryIdxBtn, retryingIndex ? "Starting" : retryIdxLabel);
  }
  if (resumeBtn) {
    resumeBtn.hidden = !showResume;
    resumeBtn.disabled = resumingIndex;
    setText(resumeBtn, resumingIndex ? "Resuming" : "Resume indexing");
  }
  if (diagBtn) {
    diagBtn.hidden = !showDiag;
  }
  syncReadyTimer();
}

$("retry-model")?.addEventListener("click", async () => {
  if (retryingModel) return;
  retryingModel = true;
  clearPageError();
  renderProgress();
  try {
    await invoke("retry_model_download");
  } catch (error) {
    showPageError(error);
  } finally {
    retryingModel = false;
    renderProgress();
  }
});

$("retry-indexing")?.addEventListener("click", async () => {
  if (retryingIndex) return;
  retryingIndex = true;
  clearPageError();
  renderProgress();
  try {
    await invoke("index_now");
  } catch (error) {
    showPageError(error);
  } finally {
    retryingIndex = false;
    renderProgress();
  }
});

$("resume-indexing")?.addEventListener("click", async () => {
  if (resumingIndex) return;
  resumingIndex = true;
  clearPageError();
  renderProgress();
  try {
    await invoke("pause_indexing", { paused: false });
  } catch (error) {
    showPageError(error);
  } finally {
    resumingIndex = false;
    renderProgress();
  }
});

$("open-diagnostics")?.addEventListener("click", () => {
  clearPageError();
  invoke("open_settings", { tab: "diagnostics" }).catch(showPageError);
});

/// The download's bytes a second over the last few seconds.
function downloadRate() {
  const samples = progress.samples;
  if (samples.length < 2) return 0;
  const [firstTime, firstBytes] = samples[0], [lastTime, lastBytes] = samples[samples.length - 1];
  return lastTime > firstTime && lastBytes > firstBytes ? (lastBytes - firstBytes) / ((lastTime - firstTime) / 1000) : 0;
}

/// Seconds left in this pass: what's still to come of each kind, at its estimated cost, at the pace this computer
/// has kept so far (the estimate's times are this computer's once it's timed; the pace corrects the rest).
function timeLeft() {
  const pass = progress.pass, state = progress.state;
  if (!pass || !state.indexing) return null;
  const part = selectionPart();
  let remaining = 0, doneWork = 0, remainingFiles = 0;
  for (const [kind, files] of Object.entries(part.files)) {
    const perFile = files > 0 ? (part.kinds[kind] || 0) / files : 0;
    const done = pass.done[kind] || 0;
    remaining += Math.max(0, files - done) * perFile;
    remainingFiles += Math.max(0, files - done);
    doneWork += Math.min(done, files) * perFile;
  }
  // The pass's own count of what's left (some files aren't read: too small, or skipped) scales what's still to come.
  const left = Math.max(0, state.indexing.total - state.indexing.done);
  if (remainingFiles > 0) remaining *= left / remainingFiles;
  const elapsed = (Date.now() - pass.start) / 1000;
  const sure = doneWork >= 3 || elapsed >= 15;
  if (sure && doneWork > 0) progress.pace = Math.max(0.05, Math.min(500, elapsed / doneWork));
  if (!sure && !calibrated) return null;
  return remaining * (sure ? progress.pace : 1);
}

function leftText(seconds) {
  return seconds < 60 ? "less than a minute left" : `about ${roughDuration(seconds)} left`;
}

let modelFooterHasText = false;

function syncModelVisibility() {
  const modelEl = $("model");
  if (!modelEl) return;
  modelEl.hidden = codeMode || loadingInfo || loadFailed || page === 0 || page === PAGES.length - 1 || !modelFooterHasText;
}

// The model status for the footer, and the download's pace.
// Routine "ready" state stays hidden; only active work (with .live-dot) or exceptions (.badge-error/.badge-warn) show.
function showModel(model) {
  const next = model || { state: "checking" };
  progress.model = next;
  if (next.state === "downloading" && next.bytes != null) {
    const prev = progress.samples[progress.samples.length - 1];
    if (prev && next.bytes < prev[1]) progress.samples = [];
    progress.samples.push([Date.now(), next.bytes]);
    while (progress.samples.length > 2 && Date.now() - progress.samples[0][0] > 8000) progress.samples.shift();
  } else {
    progress.samples = [];
  }

  const hwLabel = openVinoTargetLabel(next);
  const ovStage = getOpenVinoStage(next.stage, hwLabel);
  let text = "";
  let isLive = false;
  let badgeClass = "";

  if (next.state === "ready") {
    text = "";
  } else if (next.state === "checking") {
    text = Number(next.total) > 0 ? "Verifying model download" : "Checking model files";
    isLive = true;
  } else if (isOpenVinoSetupState(next.state)) {
    text = ovStage ? `OpenVINO setup: ${ovStage.short}` : `Setting up OpenVINO for ${hwLabel}`;
    isLive = true;
  } else if (next.state === "downloading") {
    const pct = next.total ? Math.max(0, Math.min(100, Math.floor((100 * next.bytes) / next.total))) : 0;
    text = next.total
      ? `Downloading model (${pct}% of ${roughBytes(next.total)})`
      : "Downloading model";
    if (next.problem) text += ` (${next.problem}, retrying)`;
    isLive = true;
  } else if (next.state === "waiting") {
    text = "Waiting for network";
    badgeClass = "badge-warn";
  } else if (next.state === "failed") {
    text = `Model download stopped: ${next.message || "unknown error"}`;
    badgeClass = "badge-error";
  }

  const modelEl = $("model");
  modelFooterHasText = Boolean(text);
  modelEl.className = "model" + (badgeClass ? ` ${badgeClass}` : "");
  modelEl.title = text;
  if (!text) {
    modelEl.replaceChildren();
  } else if (isLive) {
    const dot = element("span", "live-dot");
    dot.setAttribute("aria-hidden", "true");
    modelEl.replaceChildren(dot, element("span", "model-text", text));
  } else {
    modelEl.replaceChildren(element("span", "model-text", text));
  }
  syncModelVisibility();
  if (PAGES[page] === "ready") renderProgress();
}

// Attach listeners before setup_info resolves so early live events are never missed.
tauri.event.listen("state", ({ payload }) => {
  gotLiveState = true;
  progress.state = payload || {};
  if (!loadingInfo && PAGES[page] === "ready") renderProgress();
});

tauri.event.listen("model", ({ payload }) => {
  gotLiveModel = true;
  if (!codeMode) showModel(payload);
});

tauri.event.listen("helper", ({ payload }) => {
  const { from, event } = payload || {};
  if (from !== "index" || !event || event.code) return;
  if (event.event === "sync" && event.new > 0) {
    progress.pass = { start: Date.now(), done: {}, doneFiles: 0 };
  } else if (event.event === "file") {
    // A pass starts over when its count does (the backfill after new files, a later sync).
    if (!progress.pass || event.done < progress.pass.doneFiles) progress.pass = { start: Date.now(), done: {}, doneFiles: 0 };
    progress.pass.done[event.kind] = (progress.pass.done[event.kind] || 0) + 1;
    progress.pass.doneFiles = event.done;
  } else if (event.event === "rest") {
    progress.rest = { done: event.done, total: event.total, files: event.files };
  }
});

// This computer was timed: coalesce overlapping re-estimates for both folders and code folders.
tauri.event.listen("speed", () => {
  if (rows.length && estimatesStarted) {
    if (estimating > 0) pendingEstimateRerun = true;
    else estimate([...rows]);
  }
  if (codeRows.length && codeEstimatesStarted) {
    if (codeEstimating > 0) pendingCodeEstimateRerun = true;
    else estimateCode([...codeRows]);
  }
});

// MARK: The shortcut

function hotkeyParts(hotkey) {
  if (typeof splitHotkey === "function") return splitHotkey(hotkey);
  const raw = String(hotkey || "").trim();
  if (!raw) return [];
  if (/^[⌃⌥⇧⌘]/.test(raw)) {
    const signs = [...raw.replace(/[^⌃⌥⇧⌘]/g, "")];
    const key = raw.replace(/[⌃⌥⇧⌘]/g, "");
    return [...signs, ...(key ? [key] : [])];
  }
  if (!raw.includes("+")) return [raw];
  if (raw === "+") return ["+"];
  const trailingPlus = /\+\s*\+$/.test(raw);
  const body = trailingPlus ? raw.replace(/\+\s*\+$/, "") : raw;
  const parts = body.split("+").map((part) => part.trim()).filter(Boolean);
  if (trailingPlus) parts.push("+");
  return parts;
}

function showKeys(hotkey) {
  const keys = hotkeyParts(hotkey);
  $("keys").replaceChildren(...keys.map((k) => element("span", "key", k)));
  const openKey = $("open-key");
  if (openKey) openKey.textContent = isMac ? "Return" : "Enter";
  $("reveal-key").textContent = isMac ? "⌘Return" : "Ctrl+Enter";
  $("reveal-text").textContent = isMac ? "Show in Finder" : isWindows ? "Show in Explorer" : "Show in Files";
}

/// Where the shortcut lives on a desktop that keeps it itself (GNOME, KDE), or the command to give it (other Wayland
/// desktops).
function showShortcut(shortcut) {
  const method = shortcut?.method;
  const notes = {
    gnome: "Added to GNOME keyboard shortcuts. To change it later: Settings > Keyboard > View and Customize " +
      "Shortcuts > Custom Shortcuts.",
    kde: "Added to KDE shortcuts. To change it later: System Settings > Shortcuts > DigUp.",
    by_hand: "This desktop does not allow apps to register global shortcuts. Add a keyboard shortcut that runs:",
  };
  const byHand = method === "by_hand";
  $("keys").hidden = byHand;
  const note = notes[method];
  $("shortcut-note").hidden = !note;
  $("shortcut-note").textContent = note || "";
  const cmdRow = $("shortcut-command-row");
  if (cmdRow) cmdRow.hidden = !byHand;
  $("shortcut-command").textContent = shortcut?.command || "";
  $("change-shortcut").hidden = method !== "grab";
}

async function copyTextNative(text) {
  try {
    await invoke("copy_text", { text });
    return;
  } catch {
    if (navigator.clipboard && navigator.clipboard.writeText) {
      await navigator.clipboard.writeText(text);
      return;
    }
    const area = document.createElement("textarea");
    area.value = text;
    area.style.position = "fixed";
    area.style.opacity = "0";
    document.body.append(area);
    area.select();
    const ok = document.execCommand("copy");
    area.remove();
    if (!ok) throw new Error("Could not copy to clipboard");
  }
}

$("copy-shortcut-command")?.addEventListener("click", async () => {
  const cmd = info.shortcut?.command || $("shortcut-command").textContent || "";
  if (!cmd) return;
  clearPageError();
  const btn = $("copy-shortcut-command");
  try {
    await copyTextNative(cmd);
    if (copyCmdTimer) clearTimeout(copyCmdTimer);
    btn.textContent = "Copied";
    copyCmdTimer = setTimeout(() => {
      copyCmdTimer = null;
      btn.textContent = "Copy command";
    }, 1800);
  } catch (error) {
    showPageError(error);
  }
});

function stopShortcutRecording(restoreFocus = false) {
  if (cancelShortcut) {
    const stop = cancelShortcut;
    cancelShortcut = null;
    stop();
  }
  const rec = $("recording");
  if (rec) {
    rec.textContent = "";
    rec.hidden = true;
  }
  const btn = $("change-shortcut");
  if (btn) {
    btn.hidden = info.shortcut?.method !== "grab";
    if (restoreFocus && !btn.hidden) btn.focus();
  }
}

// Where DigUp grabs the shortcut itself (Windows, X11), it can be changed here (shortcut.js).
$("change-shortcut").addEventListener("click", () => {
  stopShortcutRecording(false);
  clearPageError();
  $("change-shortcut").hidden = true;
  $("recording").hidden = false;
  cancelShortcut = recordShortcut((text) => { $("recording").textContent = text; }, (shown, problem) => {
    cancelShortcut = null;
    if (shown) showKeys(shown);
    $("recording").textContent = "";
    $("recording").hidden = true;
    const btn = $("change-shortcut");
    btn.hidden = info.shortcut?.method !== "grab";
    if (problem) showPageError(problem);
    if (!btn.hidden && PAGES[page] === "shortcut") btn.focus();
  }) || null;
});

// Keyboard shortcuts: Ctrl+W / Cmd+W closes window; Esc closes modal Choose Folders or dismisses page error.
document.addEventListener("keydown", (event) => {
  if ((event.ctrlKey || event.metaKey) && !event.altKey && event.key.toLowerCase() === "w") {
    event.preventDefault();
    invoke("close_window").catch(() => {});
    return;
  }
  if (event.key === "Escape" && !cancelShortcut) {
    if (!firstTime && !saving && !loadingInfo) {
      event.preventDefault();
      invoke("close_window").catch(() => {});
    } else if (!$("page-error").hidden && !loadFailed) {
      event.preventDefault();
      clearPageError();
    }
  }
});

window.addEventListener("beforeunload", () => {
  stopShortcutRecording(false);
  stopReadyTimer();
  if (copyCmdTimer) {
    clearTimeout(copyCmdTimer);
    copyCmdTimer = null;
  }
});

function element(tag, className, text) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (text != null) node.textContent = text;
  return node;
}

async function start() {
  loadingInfo = true;
  loadFailed = false;
  clearPageError();
  for (const name of ["welcome", "folders", "code", "shortcut", "ready"]) {
    const sec = $(name);
    if (sec) sec.hidden = true;
  }
  const loadingEl = $("setup-loading");
  if (loadingEl) loadingEl.hidden = false;
  renderStepHeader();
  syncModelVisibility();
  renderFooter();
  try {
    info = await invoke(codeMode ? "code_setup_info" : "setup_info");
  } catch (error) {
    loadingInfo = false;
    loadFailed = true;
    if (loadingEl) loadingEl.hidden = true;
    renderStepHeader();
    syncModelVisibility();
    renderFooter();
    showPageError(`Could not load setup info: ${error}`, true);
    return;
  }
  loadingInfo = false;
  loadFailed = false;
  clearPageError();

  // Reset state cleanly so retrying start() is idempotent.
  rows.length = 0;
  estimates.clear();
  open.clear();
  showAll.clear();
  codeRows.length = 0;
  codeChosen.clear();
  codeEstimates.clear();
  estimatesStarted = false;
  codeEstimatesStarted = false;
  calibrated = false;
  codeCalibrated = false;
  codeSaved = false;
  lastRenderedPage = -1;

  firstTime = !info.setUp;
  PAGES = (firstTime && info.codeOffered?.length)
    ? ["welcome", "folders", "code", "shortcut", "ready"]
    : ["welcome", "folders", "shortcut", "ready"];
  for (const folder of info.codeOffered || []) addCodeRow(folder);

  if (codeMode) {
    const titleEl = $("folders-title") || $("folders").querySelector("h2");
    if (titleEl) titleEl.textContent = "Code folders to index";
    $("folders-subtitle").textContent = "Choose folders containing your repositories. Git-ignored files and build output are skipped automatically.";
  }
  if (!gotLiveState) progress.state = info.state || {};
  renderWelcomePrivacy();

  // The usual folders, then any chosen before (a chosen subfolder of a folder listed shows inside it). On a first
  // launch they start checked, all but Downloads (much of what lands there is passing through).
  for (const path of info.offered || []) addRow(path);
  for (const path of info.chosen || []) if (!rows.some((row) => same(row, path) || same(row, parentOf(path)))) addRow(path);
  if (firstTime && !(info.chosen || []).length) {
    selection.chosen = (info.offered || []).filter((path) => info.auto || !/[\\/]Downloads$/i.test(path)).map(canon);
    selection.skipped = [];
  } else {
    selection.chosen = (info.chosen || []).map(canon);
    selection.skipped = (info.skipped || []).map(canon);
  }
  // A folder with any chosen or skipped descendant starts open, so it shows which.
  for (const row of rows) {
    if ([...selection.chosen, ...selection.skipped].some((path) => inside(path, row))) open.add(key(row));
  }
  if (!codeMode) {
    if (!gotLiveModel) showModel(info.model);
    showKeys(info.hotkey);
    showShortcut(info.shortcut);
  }
  page = firstTime ? 0 : 1;   // Choose Folders: the folders, with Save folders
  const asked = PAGES.indexOf(new URLSearchParams(location.search).get("page"));   // dev snapshots: ?page=folders
  if (asked >= 0) page = asked;
  render(false);
  if (info.auto) setTimeout(clickThrough, 500);
}

start();
