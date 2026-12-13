// DigUp's Settings window: General (login, tray click, compute device, shortcut, updates), Folders (indexing status,
// watched/skipped folders, excluded file types, scheduled hours), Code (code folders, editor, turn off), Storage
// (model status/location, index size/location, privacy), and Diagnostics (live metrics, benchmarks, health, logs).
"use strict";

const tauri = window.__TAURI__;
const invoke = (command, args) => tauri.core.invoke(command, args);
const ask = (request) => invoke("ask", { request });
const isMac = /Mac/.test(navigator.platform);
const isWindows = /Win/.test(navigator.platform);
const $ = (id) => document.getElementById(id);

const notes = {
  gnome: "DigUp added it to GNOME's keyboard shortcuts. To change it: Settings → Keyboard → View and Customize " +
    "Shortcuts → Custom Shortcuts.",
  kde: "DigUp added it to KDE's shortcuts. To change it: System Settings → Shortcuts → DigUp.",
  by_hand: "This desktop doesn't let apps set their own shortcuts. To open the panel with one, add a shortcut in its " +
    "keyboard settings that runs:",
};

const NPU_STAGES = {
  downloading_uv: "Setting up Intel NPU · Step 1/4 (downloading installer)",
  installing_python: "Setting up Intel NPU · Step 2/4 (installing Python)",
  installing_packages: "Setting up Intel NPU · Step 3/4 (installing OpenVINO)",
  probing: "Setting up Intel NPU · Step 4/4 (checking hardware)",
};

const LOG_LABELS = {
  "index.log": "index.log (indexer)",
  "worker.log": "worker.log (NPU / embedder)",
  "search.log": "search.log (search service)",
  "worker-query.log": "worker-query.log (search encoder)",
  "speed.log": "speed.log (benchmark)",
  "model.log": "model.log (downloads)",
  "updates.log": "updates.log (updates)",
  "app.log": "app.log (application)",
  "indexer.log": "indexer.log (indexer)",
};

let initialized = false;
let activeTab = "general";
let info = {};
let summaries = null;         // what's indexed under each folder (search-service's summaries)
let removing = null;          // the folder whose removal is being confirmed
let codeSummaries = null;     // what's indexed under each code folder
let removingCode = null;      // the code folder whose removal is being confirmed
const expandedWhy = new Set();// pathKey(folder) of folders whose "why" reasons list is expanded
let lastEditorsKey = "";      // avoids rebuilding #code-editor options when unchanged
let lastSavedTypes = null;    // deduplicates Enter + blur on #types
let typesInFlight = false;

let recording = false;
let cancelShortcut = null;

// Diagnostics state (split between sub-ms live metrics_snapshot and cached/on-demand diagnostics_info)
let diagDoctor = null;        // latest `doctor` section from diagnostics_info
let diagDoctorLoaded = false;
let diagLive = {
  metrics: null,
  status: null,
  activeDevice: null,
  devicePreference: "auto",
  hasIntelNpu: false,
  speedChecking: false,
  helpers: null,
  logs: null,
};
let loadingDoctor = false;
let pendingDoctorRefresh = false;
let loadingMetrics = false;
let metricsTimer = null;
let metricsBackoffMs = 3000;
let lastUpdatedAt = null;
let feedbackTimer = null;
let lastLogKey = "";
let lastLogText = "";
let logNeedsScrollSync = false;

// MARK: Errors

function fail(error) {
  const text = String(error || "Something went wrong.");
  $("problem").textContent = text;
  $("problem-bar").hidden = false;
}

function clearProblem() {
  $("problem").textContent = "";
  $("problem-bar").hidden = true;
}

$("problem-dismiss").onclick = clearProblem;

// MARK: Tabs (full ARIA tablist + Left/Right/Home/End keyboard navigation)

const tabButtons = [...document.querySelectorAll('#tabs button[role="tab"]')];

function showTab(name, focusTab = false) {
  const valid = tabButtons.some((btn) => btn.dataset.tab === name) ? name : "general";
  if (valid !== "general") stopShortcutRecording();
  clearProblem();
  activeTab = valid;

  for (const button of tabButtons) {
    const selected = button.dataset.tab === valid;
    button.setAttribute("aria-selected", String(selected));
    button.tabIndex = selected ? 0 : -1;
    if (selected && focusTab) button.focus();
  }
  for (const tab of document.querySelectorAll(".tab")) tab.hidden = tab.id !== valid;

  if (valid === "folders") loadSummaries();
  if (valid === "code") loadCodeSummaries();
  if (valid === "diagnostics") {
    if (!diagDoctorLoaded) {
      renderDiagnosticsSkeleton();
      loadDiagnostics(false);
    } else {
      renderDiagnosticsFull(true);
    }
    startMetricsPolling(true);
  } else {
    stopMetricsPolling();
  }
}

for (const button of tabButtons) {
  button.addEventListener("click", () => showTab(button.dataset.tab));
}

$("tabs").addEventListener("keydown", (event) => {
  const idx = tabButtons.indexOf(document.activeElement);
  if (idx < 0) return;
  let next = -1;
  if (event.key === "ArrowRight") next = (idx + 1) % tabButtons.length;
  else if (event.key === "ArrowLeft") next = (idx - 1 + tabButtons.length) % tabButtons.length;
  else if (event.key === "Home") next = 0;
  else if (event.key === "End") next = tabButtons.length - 1;
  if (next >= 0) {
    event.preventDefault();
    showTab(tabButtons[next].dataset.tab, true);
  }
});

// MARK: General

function renderDeviceInfo(switching = false) {
  const labels = { npu: "Intel NPU (OpenVINO)", gpu: "graphics card", cpu: "processor" };
  const base = "DigUp times the Intel NPU, graphics card and processor and uses whichever is "
    + "fastest. Switching between the Intel NPU and GPU/CPU reindexes once.";
  if (switching) {
    $("device-info").textContent = `${base} Switching compute device…`;
    return;
  }
  const current = info.activeDevice ? ` Currently using: ${labels[info.activeDevice] || info.activeDevice}.` : "";
  $("device-info").textContent = base + current;
}

function splitHotkey(hotkey) {
  const raw = hotkey || "";
  if (isMac) return [...raw.replace(/[^⌃⌥⇧⌘]/g, "")].concat(raw.replace(/[⌃⌥⇧⌘]/g, "")).filter(Boolean);
  return raw.split("+").filter(Boolean);
}

function renderGeneral() {
  $("login-option").hidden = !info.canOpenAtLogin;
  $("login").checked = Boolean(info.openAtLogin);
  $("tray-click-option").hidden = !info.canChooseTrayClick;
  for (const choice of document.querySelectorAll('input[name="tray-click"]')) {
    choice.checked = choice.value === info.trayClick;
  }
  $("center-option").hidden = !info.canCenter;
  $("center").checked = Boolean(info.centered);
  const hasNpu = Boolean(info.hasIntelNpu);
  $("device-option").hidden = !hasNpu;
  $("processor-option").hidden = hasNpu;
  $("processor").checked = Boolean(info.processorOnly);
  if (hasNpu) {
    if (document.activeElement !== $("device-select")) {
      $("device-select").value = info.devicePreference || "auto";
    }
    renderDeviceInfo(false);
  }
  $("keys").replaceChildren(...splitHotkey(info.hotkey).map((k) => element("span", "key", k)));
  const shortcut = info.shortcut || {};
  const note = notes[shortcut.method];
  $("shortcut-note").hidden = !note;
  $("shortcut-note").textContent = note || "";
  $("shortcut-command").hidden = shortcut.method !== "by_hand";
  $("shortcut-command").textContent = shortcut.command || "";
  $("change-shortcut").hidden = shortcut.method !== "grab" || recording;
  $("recording").hidden = !recording;
  $("copilot-key-option").hidden = !info.canUseCopilotKey;
  $("copilot-key").checked = Boolean(info.copilotKey);
  renderUpdates();
}

/// Updates: the daily check, and this version or the one waiting (updates.rs).
function renderUpdates() {
  if (!initialized) return;
  $("update-checks").checked = Boolean(info.updateChecks);
  $("update-info").textContent = "Once a day DigUp asks GitHub for its newest version; nothing about your files is sent. "
    + (info.installsUpdates ? "Updates install with one click."
      : "A new version is downloaded from its release page and installed as this one was.");
  const update = info.state && info.state.update;
  const version = $("update-version");
  const isAvailable = Boolean(update && (!update.state || update.state === "available"));
  version.classList.toggle("available", isAvailable);
  version.disabled = !isAvailable;
  version.textContent = !update ? `DigUp ${info.version || ""}`
    : update.state === "downloading" ? `Downloading DigUp ${update.version}…` + (update.percent != null ? ` ${update.percent}%` : "")
    : update.state === "installing" ? `Installing DigUp ${update.version}…` : `DigUp ${update.version} is available`;
}

$("licenses").onclick = () => { clearProblem(); invoke("open_licenses").catch(fail); };

$("update-version").onclick = () => {
  const update = info.state && info.state.update;
  if (update && (!update.state || update.state === "available")) {
    clearProblem();
    invoke("offer_update").catch(fail);
  }
};
$("check-now").onclick = async () => {
  clearProblem();
  $("check-now").disabled = true;
  try {
    await invoke("check_for_updates");
  } catch (error) {
    fail(error);
  } finally {
    $("check-now").disabled = false;
  }
};

/// A switch: the shell does it, or the box goes back and says why.
function wire(box, command) {
  box.addEventListener("change", async () => {
    clearProblem();
    try {
      await invoke(command, { on: box.checked });
    } catch (error) {
      box.checked = !box.checked;
      fail(error);
    }
  });
}

wire($("login"), "set_open_at_login");
wire($("center"), "set_center_panel");
wire($("processor"), "set_processor_only");
wire($("copilot-key"), "set_copilot_key");
wire($("update-checks"), "set_update_checks");

$("device-select").addEventListener("change", async () => {
  clearProblem();
  const previousPref = info.devicePreference || "auto";
  const previousActive = info.activeDevice;
  const chosen = $("device-select").value;
  $("device-select").disabled = true;
  renderDeviceInfo(true);
  try {
    await invoke("set_device_preference", { device: chosen });
    info.devicePreference = chosen;
    info.processorOnly = chosen === "cpu";
    if (chosen !== "auto") info.activeDevice = chosen;
    diagLive.devicePreference = chosen;
    if (chosen !== "auto") diagLive.activeDevice = chosen;
    renderDeviceInfo(false);
    renderStorage();
    if (diagDoctorLoaded) loadDiagnostics(true);
    refresh().catch(() => {});
  } catch (error) {
    info.devicePreference = previousPref;
    info.activeDevice = previousActive;
    $("device-select").value = previousPref;
    renderDeviceInfo(false);
    fail(error);
  } finally {
    $("device-select").disabled = false;
  }
});

for (const choice of document.querySelectorAll('input[name="tray-click"]')) {
  choice.addEventListener("change", async () => {
    clearProblem();
    const previous = info.trayClick || "window";
    const next = choice.value;
    try {
      await invoke("set_tray_click", { click: next });
      info.trayClick = next;
    } catch (error) {
      for (const radio of document.querySelectorAll('input[name="tray-click"]')) {
        radio.checked = radio.value === previous;
      }
      fail(error);
    }
  });
}

// MARK: The shortcut (where DigUp grabs it itself: Windows, X11; shortcut.js)

function stopShortcutRecording() {
  if (cancelShortcut) {
    const stop = cancelShortcut;
    cancelShortcut = null;
    stop();
  }
  if (recording) {
    recording = false;
    $("recording").textContent = "";
    renderGeneral();
  }
}

$("change-shortcut").onclick = () => {
  stopShortcutRecording();
  recording = true;
  clearProblem();
  renderGeneral();
  cancelShortcut = recordShortcut((text) => { $("recording").textContent = text; }, (shown, problem) => {
    cancelShortcut = null;
    recording = false;
    if (shown) info.hotkey = shown;
    if (problem) fail(problem);
    renderGeneral();
  }) || null;
};

window.addEventListener("beforeunload", () => {
  stopShortcutRecording();
  stopMetricsPolling();
});

// MARK: Folders

function captureFocusId(container) {
  const active = document.activeElement;
  if (active && container && container.contains(active) && active.dataset?.focusId) {
    return active.dataset.focusId;
  }
  return null;
}

function restoreFocusId(container, focusId) {
  if (!focusId || !container) return false;
  for (const el of container.querySelectorAll("[data-focus-id]")) {
    if (el.dataset.focusId === focusId) {
      el.focus({ preventScroll: true });
      return true;
    }
  }
  return false;
}

/// How indexing goes: the status line, a bar while something's under way, the counts, and Pause or Resume.
function renderStatus() {
  const state = info.state || {};
  $("status-line").textContent = state.line || "";
  $("status-bar").hidden = state.progress == null;
  const pct = Math.max(0, Math.min(100, Math.round(100 * (state.progress || 0))));
  $("status-fill").style.width = `${pct}%`;
  const parts = [`${(state.searchable || 0).toLocaleString()} of ${(state.files || 0).toLocaleString()} files searchable`];
  if (state.pending) parts.push(`${state.pending.toLocaleString()} waiting`);
  if (state.unfinished) parts.push(`${state.unfinished.toLocaleString()} long ${state.unfinished === 1 ? "file" : "files"} to finish`);
  if (state.currentFile) parts.push(`Reading ${state.currentFile}`);
  $("status-detail").textContent = parts.join(" · ");
  const errEl = $("status-error");
  if (state.lastError) {
    errEl.textContent = state.lastError;
    errEl.hidden = false;
  } else {
    errEl.hidden = true;
  }
  $("pause").hidden = !info.folders?.length;
  $("pause").textContent = state.paused ? "Resume" : "Pause";
}

$("pause").onclick = () => {
  clearProblem();
  invoke("pause_indexing", { paused: !(info.state || {}).paused }).catch(fail);
};

async function loadSummaries() {
  try {
    summaries = (await ask({ op: "summaries" })).roots || [];
  } catch {
    summaries = summaries || [];
  }
  renderFolders();
}

function renderFolders(focusTargetId = null) {
  const rows = $("folder-rows");
  const savedFocus = focusTargetId || captureFocusId(rows);
  rows.replaceChildren();
  if (!info.folders?.length) rows.append(element("div", "empty", "No folders yet. Add the ones DigUp should search."));
  for (const folder of info.folders || []) {
    const summary = (summaries || []).find((item) => samePath(item.path, folder)) || null;
    rows.append(folderRow(folder, summary));
    if (removing && samePath(removing, folder)) rows.append(confirmRemoval(folder, summary));
  }
  if (savedFocus) restoreFocusId(rows, savedFocus);

  const skipped = $("skipped-rows");
  const savedSkipFocus = captureFocusId(skipped);
  skipped.replaceChildren();
  if (!info.skipped?.length) {
    skipped.append(element("div", "empty", "None. Code projects, app bundles and caches are skipped anyway."));
  }
  for (const folder of info.skipped || []) {
    const row = element("div", "row");
    const text = element("div", "text");
    text.append(element("div", "path", shown(folder)));
    row.append(text, removeButton("Search this folder again", () => {
      setSkipped((info.skipped || []).filter((path) => !samePath(path, folder)));
    }, `skip-rm:${pathKey(folder)}`));
    skipped.append(row);
  }
  if (savedSkipFocus) restoreFocusId(skipped, savedSkipFocus);
}

/// The fields: set from the settings when the window opens or they change, never while you're editing them.
function renderFields() {
  const typesEl = $("types");
  const typesStr = (info.skipTypes || []).join(", ");
  if (document.activeElement !== typesEl) {
    typesEl.value = typesStr;
  }
  lastSavedTypes = typesStr;

  const hours = info.indexHours || { on: false, start: 60, end: 420 };
  const startEl = $("hours-start");
  const endEl = $("hours-end");
  const editingTimes = document.activeElement === startEl || document.activeElement === endEl;
  if (!editingTimes && document.activeElement !== $("hours")) {
    $("hours").checked = Boolean(hours.on);
    $("times").hidden = !hours.on;
  }
  if (document.activeElement !== startEl) startEl.value = clock(hours.start);
  if (document.activeElement !== endEl) endEl.value = clock(hours.end);
}

/// One line per reason: what the crawl never queued from the folder, then what was skipped once read.
function reasonLines(leftOut, skippedReasons) {
  const crawl = {
    "other type": "of types DigUp doesn't read",
    "app or bundle": "inside apps or bundles",
    "Photos library": "in a Photos library",
    "link or special file": "links or special files",
    "in the cloud, not downloaded": "only in the cloud, not downloaded",
    "inside a code project": "inside code projects, where only screenshots count",
    "dataset": "in folders that look like datasets",
    "code or data file": "code or data files",
    "excluded type": "of the file types you skip",
  };
  const byCount = (a, b) => b[1] - a[1];
  const left = Object.entries(leftOut).sort(byCount).map(([reason, count]) =>
    reason.startsWith("folders ") ? `${count.toLocaleString()} folders weren't opened (${reason.slice(8)})` : `${count.toLocaleString()} ${crawl[reason] || reason}`);
  const skipped = Object.entries(skippedReasons).sort(byCount).map(([reason, count]) => `${count.toLocaleString()} skipped: ${reason}`);
  return left.concat(skipped);
}

function folderRow(folder, summary, code = false) {
  const fKey = pathKey(folder);
  const row = element("div", "row");
  const text = element("div", "text");
  const name = element("div", "name", nameOf(folder));
  if (summary?.missing || summary?.unreadable) name.append(element("span", "flag", summary.missing ? "Not connected" : "No access"));
  text.append(name, element("div", "path", shown(folder)));
  if (summary && Object.keys(summary.kinds || {}).length) text.append(element("div", "counts", countsText(summary.kinds)));
  const side = element("div", "side");
  if (summary) {
    side.append(element("div", "indexed", summary.missing || summary.unreadable ? "Kept for when it's back"
      : `${summary.indexed.toLocaleString()} of ${summary.files.toLocaleString()} indexed`));
    // What the last sync never queued from this folder, by reason (the helper's left_out, through the status).
    const leftOutKey = Object.keys((info.state || {}).leftOut || {}).find((path) => samePath(path, folder));
    const leftOut = code || !leftOutKey ? {} : info.state.leftOut[leftOutKey];
    const notRead = Object.values(leftOut).reduce((sum, count) => sum + count, 0);
    const states = [
      summary.pending ? `${summary.pending.toLocaleString()} waiting` : null,
      summary.unfinished ? `${summary.unfinished.toLocaleString()} long ${summary.unfinished === 1 ? "file" : "files"} to finish` : null,
      summary.skipped ? `${summary.skipped.toLocaleString()} skipped` : null,
      summary.failed ? `${summary.failed.toLocaleString()} couldn't be read` : null,
      notRead ? `${notRead.toLocaleString()} not read` : null,
    ].filter(Boolean).join(" · ");
    if (states) {
      const line = element("div", "states", states);
      const reasons = reasonLines(leftOut, summary.skipped_reasons || {});
      if (reasons.length) {
        const whyKey = `${code ? "code" : "main"}:${fKey}`;
        const isOpen = expandedWhy.has(whyKey);
        const why = element("button", "why", "why");
        why.type = "button";
        why.title = "Why some files aren't searchable";
        why.setAttribute("aria-expanded", String(isOpen));
        why.dataset.focusId = `why:${whyKey}`;
        const list = element("div", "reasons");
        list.hidden = !isOpen;
        for (const reason of reasons) list.append(element("div", null, reason));
        why.onclick = () => {
          const next = !expandedWhy.has(whyKey);
          if (next) expandedWhy.add(whyKey); else expandedWhy.delete(whyKey);
          list.hidden = !next;
          why.setAttribute("aria-expanded", String(next));
        };
        line.append(" ", why);
        text.append(list);
      }
      side.append(line);
    }
  }
  const rmFocusId = `${code ? "code" : "main"}-rm:${fKey}`;
  row.append(text, side, removeButton(code ? "Stop searching the code in this folder" : "Stop searching this folder", () => {
    clearProblem();
    if (code) {
      removingCode = folder;
      renderCode(`confirm-cancel:${fKey}`);
    } else {
      removing = folder;
      renderFolders(`confirm-cancel:${fKey}`);
    }
  }, rmFocusId));
  return row;
}

/// "Stop searching “Pictures”?", in place, as the Mac app asks.
function confirmRemoval(folder, summary, code = false) {
  const fKey = pathKey(folder);
  const box = element("div", "confirm");
  const files = summary ? `Its ${summary.files.toLocaleString()} ${summary.files === 1 ? "file leaves" : "files leave"}` : "Its files leave";
  const last = code && (info.code?.folders || []).length === 1;
  box.append(element("p", "", code
    ? `Stop searching the code in “${nameOf(folder)}”? ${files} the code index.${last ? " That turns code search off." : ""}`
    : `Stop searching “${nameOf(folder)}”? ${files} the index. Adding it back later indexes them again.`));
  const actions = element("div", "actions");
  const cancel = element("button", "", "Cancel");
  cancel.type = "button";
  cancel.dataset.focusId = `confirm-cancel:${fKey}`;
  cancel.onclick = () => {
    removing = removingCode = null;
    if (code) renderCode(`code-rm:${fKey}`);
    else renderFolders(`main-rm:${fKey}`);
  };
  const remove = element("button", "danger", "Remove");
  remove.type = "button";
  remove.onclick = async () => {
    clearProblem();
    removing = removingCode = null;
    try {
      await invoke(code ? "remove_code_folder" : "remove_folder", { folder });
    } catch (error) {
      fail(error);
    }
    await refresh();
  };
  actions.append(cancel, remove);
  box.append(actions);
  return box;
}

function removeButton(title, action, focusId) {
  const button = element("button", "remove", "−");
  button.type = "button";
  button.title = title;
  button.setAttribute("aria-label", title);
  if (focusId) button.dataset.focusId = focusId;
  button.onclick = action;
  return button;
}

async function setSkipped(skipped) {
  clearProblem();
  try {
    await invoke("set_skipped", { skipped });
  } catch (error) {
    fail(error);
  }
  await refresh();
}

$("add-folders").onclick = () => { clearProblem(); invoke("choose_folders").catch(fail); };
$("skip-folder").onclick = async () => {
  clearProblem();
  try {
    const picked = await invoke("pick_folders");
    const current = info.skipped || [];
    const additions = (picked || []).filter((path) => !current.some((existing) => samePath(existing, path)));
    if (additions.length) await setSkipped([...current, ...additions]);
  } catch (error) {
    fail(error);
  }
};

// File types: applied on Return, and when the field is left (deduplicated + rollback on error).
async function applyTypes() {
  const raw = $("types").value;
  if (typesInFlight || raw === lastSavedTypes) return;
  clearProblem();
  const previous = info.skipTypes || [];
  lastSavedTypes = raw;
  typesInFlight = true;
  try {
    info.skipTypes = await invoke("set_skip_types", { types: raw });
    const formatted = (info.skipTypes || []).join(", ");
    lastSavedTypes = formatted;
    if (document.activeElement !== $("types") || $("types").value === raw) {
      $("types").value = formatted;
    }
  } catch (error) {
    const reverted = previous.join(", ");
    lastSavedTypes = reverted;
    $("types").value = reverted;
    fail(error);
  } finally {
    typesInFlight = false;
  }
}
$("types").addEventListener("keydown", (event) => {
  if (event.key === "Enter") {
    event.preventDefault();
    applyTypes();
    $("types").blur();
  }
});
$("types").addEventListener("blur", applyTypes);

async function applyHours() {
  clearProblem();
  const prev = { ...(info.indexHours || { on: false, start: 60, end: 420 }) };
  const on = $("hours").checked;
  const hours = { on, start: minutes($("hours-start").value, 60), end: minutes($("hours-end").value, 420) };
  $("times").hidden = !on;
  try {
    await invoke("set_index_hours", hours);
    info.indexHours = hours;
  } catch (error) {
    info.indexHours = prev;
    $("hours").checked = Boolean(prev.on);
    $("times").hidden = !prev.on;
    $("hours-start").value = clock(prev.start);
    $("hours-end").value = clock(prev.end);
    fail(error);
  }
}
$("hours").addEventListener("change", applyHours);
$("hours-start").addEventListener("change", applyHours);
$("hours-end").addEventListener("change", applyHours);

// MARK: Code

async function loadCodeSummaries() {
  if (!(info.code?.folders || []).length) {
    codeSummaries = [];
  } else {
    try {
      codeSummaries = (await ask({ op: "summaries", code: true })).roots || [];
    } catch {
      codeSummaries = codeSummaries || [];
    }
  }
  renderCode();
}

function renderCode(focusTargetId = null) {
  const code = info.code || { folders: [], editors: [], editor: "default" };
  const on = code.folders.length > 0;
  // How far the code index is, over all code folders.
  const total = { files: 0, indexed: 0, pending: 0 };
  for (const summary of codeSummaries || []) {
    for (const name of Object.keys(total)) total[name] += summary[name] || 0;
  }
  $("code-status").hidden = !on || codeSummaries == null;
  $("code-status-line").textContent = total.pending
    ? `Reading code: ${total.indexed.toLocaleString()} of ${total.files.toLocaleString()} files`
    : `${total.indexed.toLocaleString()} ${total.indexed === 1 ? "file" : "files"} of code searchable`;
  const size = info.storage?.codeBytes;
  $("code-status-detail").textContent = size ? `The code index takes ${bytes(size)}` : "";

  const rows = $("code-rows");
  const savedFocus = focusTargetId || captureFocusId(rows);
  rows.replaceChildren();
  if (!on) rows.append(element("div", "empty", "Code search is off. Choose the folders that hold your code to turn it on."));
  for (const folder of code.folders) {
    const summary = (codeSummaries || []).find((item) => samePath(item.path, folder)) || null;
    rows.append(folderRow(folder, summary, true));
    if (removingCode && samePath(removingCode, folder)) rows.append(confirmRemoval(folder, summary, true));
  }
  if (savedFocus) restoreFocusId(rows, savedFocus);
  $("add-code").textContent = on ? "Add Folders…" : "Choose Code Folders…";

  const select = $("code-editor");
  const options = [...(code.editors || []), { id: "default", name: "The file's default app" }];
  const sig = JSON.stringify(options);
  if (sig !== lastEditorsKey) {
    lastEditorsKey = sig;
    select.replaceChildren(...options.map((editor) => {
      const option = element("option", "", editor.name);
      option.value = editor.id;
      return option;
    }));
  }
  if (document.activeElement !== select) {
    select.value = code.editor || "default";
  }
  $("code-off").hidden = !on || !$("code-off-confirm").hidden;
}

$("add-code").onclick = () => { clearProblem(); invoke("choose_code_folders").catch(fail); };
$("code-editor").addEventListener("change", async () => {
  clearProblem();
  const previous = info.code?.editor || "default";
  const next = $("code-editor").value;
  try {
    await invoke("set_code_editor", { editor: next });
    if (info.code) info.code.editor = next;
  } catch (error) {
    $("code-editor").value = previous;
    fail(error);
  }
});
$("code-off").onclick = () => {
  clearProblem();
  const size = info.storage?.codeBytes;
  $("code-off-text").textContent = "Turn off code search? Its index" + (size ? ` (${bytes(size)})` : "")
    + " is deleted, and turning it on again reads the code again.";
  $("code-off-confirm").hidden = false;
  $("code-off").hidden = true;
  $("code-off-cancel").focus();
};
$("code-off-cancel").onclick = () => {
  $("code-off-confirm").hidden = true;
  renderCode();
  if (!$("code-off").hidden) $("code-off").focus();
};
$("code-off-go").onclick = async () => {
  clearProblem();
  $("code-off-confirm").hidden = true;
  try {
    await invoke("turn_off_code");
  } catch (error) {
    fail(error);
  }
  await refresh();
};

// MARK: Storage

let retryingStorageModel = false;

function renderStorage() {
  if (!initialized) return;
  const storage = info.storage || {}, model = (info.state || {}).model || {};
  const npuStageText = NPU_STAGES[model.stage] || "Setting up Intel NPU…";
  const states = {
    ready: "Downloaded",
    checking: Number(model.total) > 0 ? "Verifying download…" : "Checking…",
    waiting: "Waiting for the network",
    failed: model.message ? `Stopped: ${model.message}` : "The download stopped",
    npu_setup: npuStageText,
  };
  const modelSize = storage.modelsBytes ? ` · ${bytes(storage.modelsBytes)}` : "";
  $("model-summary").textContent = `Google · Apache 2.0${modelSize}`;
  if (model.state === "downloading") {
    const pct = model.total ? Math.max(0, Math.min(100, Math.floor((100 * model.bytes) / model.total))) : 0;
    $("model-status").textContent = `Downloading · ${pct}%`;
  } else {
    $("model-status").textContent = states[model.state] || "";
  }
  const retryBtn = $("storage-retry-model");
  retryBtn.hidden = model.state !== "failed";
  retryBtn.disabled = retryingStorageModel;
  retryBtn.textContent = retryingStorageModel ? "Retrying…" : "Retry";

  pathButton($("model-path"), storage.models);
  $("index-size").textContent = bytes(storage.indexBytes || 0) + (storage.codeBytes ? ` (code ${bytes(storage.codeBytes)})` : "");
  pathButton($("index-path"), storage.index);
  const runtime = info.activeDevice === "npu" ? "OpenVINO (Apache 2.0) & llama.cpp (MIT)" : "llama.cpp (MIT)";
  $("version").textContent = `DigUp ${info.version || ""} · EmbeddingGemma 2 by Google (Apache 2.0), run by ${runtime}.`;
  $("licenses").hidden = !info.licenses;
}

$("storage-retry-model").onclick = async () => {
  if (retryingStorageModel) return;
  clearProblem();
  retryingStorageModel = true;
  renderStorage();
  try {
    await invoke("retry_model_download");
  } catch (error) {
    fail(error);
  } finally {
    retryingStorageModel = false;
    renderStorage();
  }
};

/// A folder's path; a click shows it in the file manager.
function pathButton(button, path) {
  button.replaceChildren();
  if (!path) return;
  const inner = document.createElement("bdi");
  inner.textContent = shown(path);
  button.append(inner);
  button.title = isWindows ? "Show in Explorer" : "Show in Files";
  button.onclick = () => { clearProblem(); invoke("reveal", { path }).catch(fail); };
}

// MARK: Diagnostics & Performance Metrics

function makePill(text, tone = "muted", withDot = false) {
  const pill = element("span", `pill ${tone}`);
  if (withDot) pill.append(element("span", `dot ${tone}`));
  pill.append(document.createTextNode(text));
  return pill;
}

function factRow(label, valueNode) {
  const row = element("div", "fact");
  row.append(element("span", "", label));
  if (typeof valueNode === "string" || typeof valueNode === "number") {
    row.append(element("span", "", String(valueNode)));
  } else {
    const wrap = element("span", "fact-val");
    wrap.append(valueNode);
    row.append(wrap);
  }
  return row;
}

function fmtMs(value) {
  if (value == null || Number.isNaN(Number(value))) return "—";
  const ms = Number(value);
  return ms >= 1000 ? `${(ms / 1000).toFixed(2)} s` : `${Math.round(ms)} ms`;
}

function fmtElapsed(seconds) {
  const s = Math.max(0, Math.round(Number(seconds) || 0));
  if (s < 60) return `${s}s`;
  const m = Math.floor(s / 60);
  const rem = s % 60;
  if (m < 60) return rem ? `${m}m ${rem}s` : `${m}m`;
  const h = Math.floor(m / 60);
  const remM = m % 60;
  return remM ? `${h}h ${remM}m` : `${h}h`;
}

function fmtShortDate(raw) {
  if (raw == null || raw === "") return "";
  let d;
  if (typeof raw === "number" || (typeof raw === "string" && /^\s*-?\d+(\.\d+)?\s*$/.test(raw))) {
    const num = Number(raw);
    if (!Number.isFinite(num) || num <= 0) return "";
    d = new Date(num < 1e12 ? num * 1000 : num);
  } else {
    d = new Date(raw);
  }
  if (Number.isNaN(d.getTime())) return String(raw);
  return d.toLocaleDateString(undefined, { month: "short", day: "numeric", year: "numeric" });
}

function fmtClockNow(ts) {
  const d = new Date(ts);
  return d.toLocaleTimeString(undefined, { hour: "2-digit", minute: "2-digit", second: "2-digit" });
}

function showDiagFeedback(message, tone = "ok", persist = false) {
  if (feedbackTimer) {
    clearTimeout(feedbackTimer);
    feedbackTimer = null;
  }
  const el = $("diag-feedback");
  const updated = $("diag-updated");
  el.textContent = message || "";
  el.classList.toggle("error", tone === "error");
  updated.hidden = Boolean(message);
  if (message && !persist) {
    feedbackTimer = setTimeout(() => {
      feedbackTimer = null;
      if (diagLive.speedChecking) {
        el.textContent = "Benchmark running…";
        el.classList.remove("error");
        updated.hidden = true;
      } else {
        el.textContent = "";
        el.classList.remove("error");
        updated.hidden = false;
      }
    }, 2800);
  }
}

function syncBenchmarkButton() {
  const checking = Boolean(diagLive.speedChecking || info.speed_checking || info.state?.measuring);
  const btn = $("diag-rerun-speed");
  btn.disabled = checking;
  btn.textContent = checking ? "Benchmarking…" : "Re-run Benchmark";
  if (checking && !$("diag-feedback").textContent) {
    showDiagFeedback("Benchmark running…", "ok", true);
  } else if (!checking && $("diag-feedback").textContent === "Benchmark running…" && !feedbackTimer) {
    $("diag-feedback").textContent = "";
    $("diag-updated").hidden = false;
  }
}

function mergeLivePayload(payload) {
  if (!payload || typeof payload !== "object") return;
  if (payload.metrics !== undefined) diagLive.metrics = payload.metrics;
  if (payload.status !== undefined) diagLive.status = payload.status;
  const activeDev = payload.activeDevice ?? payload.active_device ?? payload.doctor?.active_device;
  if (activeDev !== undefined) diagLive.activeDevice = activeDev;
  const devPref = payload.device_preference ?? payload.devicePreference;
  if (devPref !== undefined) diagLive.devicePreference = devPref;
  const hasNpu = payload.has_npu ?? payload.hasIntelNpu;
  if (hasNpu !== undefined) diagLive.hasIntelNpu = Boolean(hasNpu);
  const checking = payload.speed_checking ?? payload.speedChecking ?? payload.status?.measuring;
  if (checking !== undefined) {
    const isChecking = Boolean(checking);
    diagLive.speedChecking = isChecking;
    info.speed_checking = isChecking;
    if (info.state) info.state.measuring = isChecking;
  }
  if (payload.helpers !== undefined) diagLive.helpers = payload.helpers;
  if (payload.logs || payload.doctor?.logs) {
    diagLive.logs = { ...(diagLive.logs || {}), ...(payload.doctor?.logs || {}), ...(payload.logs || {}) };
  }
}

function canPollMetrics() {
  return activeTab === "diagnostics" && !document.hidden && document.hasFocus();
}

function stopMetricsPolling() {
  if (metricsTimer) {
    clearTimeout(metricsTimer);
    metricsTimer = null;
  }
}

function scheduleMetricsPoll() {
  stopMetricsPolling();
  if (!canPollMetrics()) return;
  metricsTimer = setTimeout(pollMetricsOnce, metricsBackoffMs);
}

function startMetricsPolling(immediate = false) {
  stopMetricsPolling();
  if (!canPollMetrics()) return;
  if (immediate) pollMetricsOnce();
  else scheduleMetricsPoll();
}

async function pollMetricsOnce() {
  if (!canPollMetrics() || loadingMetrics) return;
  loadingMetrics = true;
  try {
    const snap = await invoke("metrics_snapshot");
    mergeLivePayload(snap);
    metricsBackoffMs = 3000;
    lastUpdatedAt = Date.now();
    renderDiagnosticsLive();
  } catch {
    metricsBackoffMs = Math.min(30000, metricsBackoffMs * 2);
  } finally {
    loadingMetrics = false;
    scheduleMetricsPoll();
  }
}

document.addEventListener("visibilitychange", () => {
  if (canPollMetrics()) startMetricsPolling(true);
  else stopMetricsPolling();
});
window.addEventListener("blur", stopMetricsPolling);

async function loadDiagnostics(forceRefresh = false) {
  if (loadingDoctor) {
    if (forceRefresh) pendingDoctorRefresh = true;
    return;
  }
  loadingDoctor = true;
  $("diag-refresh").disabled = true;
  $("diag-retry-doctor").disabled = true;
  try {
    const res = await invoke("diagnostics_info", { refresh: Boolean(forceRefresh) });
    diagDoctorLoaded = true;
    diagDoctor = res?.doctor || {};
    mergeLivePayload(res);
    lastUpdatedAt = Date.now();
    renderDiagnosticsFull();
  } catch (error) {
    diagDoctorLoaded = true;
    diagDoctor = { error: String(error) };
    renderDiagnosticsFull();
    fail(error);
  } finally {
    loadingDoctor = false;
    $("diag-refresh").disabled = false;
    $("diag-retry-doctor").disabled = false;
    if (pendingDoctorRefresh) {
      pendingDoctorRefresh = false;
      loadDiagnostics(true);
    }
  }
}

function skeletonCard(lines = 3) {
  const wrap = element("div", "skeleton-block");
  const widths = ["w-40", "w-85", "w-65"];
  for (let i = 0; i < lines; i += 1) {
    wrap.append(element("div", `skeleton-line ${widths[i % widths.length]}`));
  }
  return wrap;
}

function renderDiagnosticsSkeleton() {
  const kpis = $("diag-kpis");
  kpis.replaceChildren(...Array.from({ length: 4 }, () => {
    const card = element("div", "kpi-card");
    card.append(element("div", "skeleton-line w-40"), element("div", "skeleton-line w-65"), element("div", "skeleton-line w-85"));
    return card;
  }));
  $("diag-benchmark").replaceChildren(skeletonCard(3));
  $("diag-live").replaceChildren(skeletonCard(3));
  $("diag-search").replaceChildren(skeletonCard(3));
  $("diag-indexing-speed").replaceChildren(skeletonCard(2));
  $("diag-health").replaceChildren(...Array.from({ length: 4 }, () => {
    const card = element("div", "health-card");
    card.append(element("div", "skeleton-line w-40"), element("div", "skeleton-line w-85"));
    return card;
  }));
}

function renderDiagnosticsFull(forceLogScroll = false) {
  renderDiagnosticsLive();
  renderBenchmark();
  renderRealWorldSpeeds();
  renderHealthCards();
  renderFailedFiles();
  syncLogSelectorOptions();
  renderLogTail(forceLogScroll);
}

function renderDiagnosticsLive() {
  syncBenchmarkButton();
  if (lastUpdatedAt) {
    $("diag-updated").textContent = `Live · ${fmtClockNow(lastUpdatedAt)}`;
    $("diag-updated").hidden = Boolean($("diag-feedback").textContent);
  }

  const doctor = diagDoctor || {};
  const doctorFailed = Boolean(doctor.error);
  const status = diagLive.status || info.state || {};
  const metrics = diagLive.metrics || {};
  const idx = !doctorFailed ? (doctor.index || {}) : {};
  const npu = !doctorFailed ? (doctor.npu || {}) : {};

  // Dedicated doctor error banner (never shadowed by older recentErrors)
  const docBanner = $("diag-doctor-error");
  if (doctorFailed) {
    $("diag-doctor-error-text").textContent = `Diagnostic check failed: ${doctor.error}`;
    docBanner.hidden = false;
  } else {
    docBanner.hidden = true;
  }

  // Runtime / watchdog alert banner
  const errBanner = $("diag-error");
  const stopped = idx.stopped_file;
  const runtimeErr = status.lastError
    || (stopped?.path ? `Watchdog stopped on ${nameOf(stopped.path)}: ${stopped.why || "resource limit"}` : null);
  if (runtimeErr) {
    $("diag-error-text").textContent = `Latest runtime error: ${runtimeErr}`;
    errBanner.hidden = false;
  } else {
    errBanner.hidden = true;
  }

  renderKpiStrip({ doctorFailed, doctor, status, metrics, idx, npu });
  renderLiveActivity({ status, metrics });
  renderSearchLatency({ metrics });
  renderRecentErrors({ metrics });
}

function fmtCompact(n) {
  const v = Number(n) || 0;
  if (v >= 1_000_000) return `${(v / 1_000_000).toFixed(1)}M`;
  if (v >= 10_000) return `${(v / 1_000).toFixed(1)}k`;
  return v.toLocaleString();
}

function renderKpiStrip({ doctorFailed, doctor, status, metrics, idx, npu }) {
  const shortDev = { npu: "Intel NPU", gpu: "GPU", cpu: "CPU" };
  const activeDev = diagLive.activeDevice || (!doctorFailed && doctor.active_device) || info.activeDevice || "cpu";
  const pref = diagLive.devicePreference || info.devicePreference || "auto";
  const checking = Boolean(diagLive.speedChecking || status.measuring);
  const probe = npu.probe || {};

  // Card 1: Active Device
  let devPillText = pref === "auto" ? "Auto" : "Forced";
  let devPillTone = "ok";
  if (checking) { devPillText = "Timing"; devPillTone = "warn"; }
  else if (activeDev === "npu" && !doctorFailed && npu.detected && probe.available === false) { devPillText = "Fallback"; devPillTone = "warn"; }
  else if (doctorFailed && !diagLive.activeDevice) { devPillText = "Unknown"; devPillTone = "muted"; }

  let devSub = `Preference: ${pref}`;
  if (activeDev === "npu" && probe.openvino_version) devSub = `OpenVINO ${probe.openvino_version}`;
  else if (!doctorFailed && doctor.llama_runtime) devSub = doctor.llama_runtime;

  const card1 = kpiCard("Device", shortDev[activeDev] || activeDev, makePill(devPillText, devPillTone, true), devSub);

  // Card 2: Index Health
  const hasLiveCounts = status.files != null || status.searchable != null;
  const searchable = hasLiveCounts ? (status.searchable || 0) : (idx.searchable || 0);
  const totalFiles = hasLiveCounts ? (status.files || 0) : (idx.files || 0);
  const pending = hasLiveCounts ? (status.pending || 0) : (idx.pending || 0);
  const vectors = idx.vectors;

  let idxVal = "—";
  let idxSuffix = "";
  let idxPill = makePill("Checking", "muted");
  let idxPct = null;
  let idxSub = "No index database yet";
  if (doctorFailed && !hasLiveCounts) {
    idxVal = "Unavailable";
    idxPill = makePill("Error", "err", true);
    idxSub = "Doctor check failed";
  } else if (totalFiles > 0 || idx.exists) {
    idxVal = searchable.toLocaleString();
    idxSuffix = ` / ${totalFiles.toLocaleString()}`;
    idxPct = totalFiles > 0 ? Math.max(0, Math.min(100, Math.round((100 * searchable) / totalFiles))) : 100;
    if (status.paused) idxPill = makePill("Paused", "warn", true);
    else if (status.activity === "indexing" || status.activity === "finishing") idxPill = makePill("Indexing", "ok", true);
    else if (status.activity === "failed") idxPill = makePill("Stopped", "err", true);
    else if (pending > 0) idxPill = makePill(`${fmtCompact(pending)} left`, "warn");
    else idxPill = makePill("Synced", "ok", true);
    const subParts = [];
    if (pending > 0) subParts.push(`${pending.toLocaleString()} left`);
    if (vectors != null) subParts.push(`${fmtCompact(vectors)} vectors`);
    if (!subParts.length && idx.bytes) subParts.push(bytes(idx.bytes));
    idxSub = subParts.join(" · ") || "Up to date";
  } else {
    idxVal = "0 files";
    idxPill = makePill("Empty", "muted");
  }
  const card2 = kpiCard("Index", idxVal, idxPill, idxSub, idxPct, idxSuffix);

  // Card 3: Live Throughput
  const indexing = metrics.indexing || {};
  const fpm = indexing.filesPerMinute || 0;
  const sessionFiles = indexing.sessionFiles || 0;
  const cur = indexing.current;
  const kindAvgs = Object.values(indexing.kindAverages || {});
  let tpVal = "Idle";
  let tpPill = makePill("Idle", "muted");
  let tpSub = `${sessionFiles.toLocaleString()} ${sessionFiles === 1 ? "file" : "files"} this session`;
  if (fpm > 0) {
    tpVal = `${fpm.toFixed(1)} /min`;
    tpPill = makePill("Live", "ok", true);
    tpSub = cur ? `${cur.name} (${fmtElapsed(cur.elapsedSeconds)})` : `${sessionFiles.toLocaleString()} ${sessionFiles === 1 ? "file" : "files"} this session`;
  } else if (cur) {
    tpVal = fmtElapsed(cur.elapsedSeconds);
    tpPill = makePill("Reading", "ok", true);
    tpSub = `${cur.name} (${cur.kind})`;
  } else if (kindAvgs.length) {
    const totalSamples = kindAvgs.reduce((s, item) => s + (item.samples || 0), 0);
    const weightedMs = kindAvgs.reduce((s, item) => s + (item.avgMs || 0) * (item.samples || 0), 0);
    if (totalSamples > 0) {
      tpVal = `${fmtMs(weightedMs / totalSamples)} /file`;
      tpPill = makePill("Avg", "muted");
    }
  }
  const card3 = kpiCard("Throughput", tpVal, tpPill, tpSub);

  // Card 4: Memory / Helpers or Search Latency
  const helpers = diagLive.helpers;
  const search = metrics.search || {};
  const enc = search.encoder || {};
  let card4;
  if (helpers && typeof helpers === "object") {
    const activeEntries = Object.entries(helpers).filter(([, v]) => v != null && v !== false);
    const count = activeEntries.length;
    const pidParts = activeEntries.map(([name, pid]) => (typeof pid === "number" ? `${name} #${pid}` : name));
    const memText = !doctorFailed && doctor.memory_bytes ? `${bytes(doctor.memory_bytes)} RAM` : "";
    const valText = count ? `${count} ${count === 1 ? "helper" : "helpers"}` : (memText || "Idle");
    const sub = pidParts.length ? pidParts.join(" · ") : (memText ? `${memText} · up ${fmtElapsed(metrics.uptimeSeconds || 0)}` : `Up ${fmtElapsed(metrics.uptimeSeconds || 0)}`);
    card4 = kpiCard("Helpers", valText, makePill(count ? "Active" : "Standby", count ? "ok" : "muted", true), sub);
  } else if (search.sampleCount > 0) {
    const modePill = search.last?.meaning ? makePill("Semantic", "ok", true) : makePill("Keyword", "muted");
    const sub = `p95 ${fmtMs(search.p95TotalMs)} · ${search.total.toLocaleString()} ${search.total === 1 ? "query" : "queries"}`;
    card4 = kpiCard("Search", fmtMs(search.avgTotalMs), modePill, sub);
  } else {
    const encTone = enc.state === "ready" ? "ok" : enc.error ? "err" : "muted";
    const encLabel = enc.state === "ready" ? "Ready" : enc.error ? "Error" : (enc.state || "Standby");
    const memText = !doctorFailed && doctor.memory_bytes ? `${bytes(doctor.memory_bytes)} RAM` : `Up ${fmtElapsed(metrics.uptimeSeconds || 0)}`;
    const sub = !doctorFailed && doctor.memory_bytes
      ? `Up ${fmtElapsed(metrics.uptimeSeconds || 0)} · Encoder ${encLabel.toLowerCase()}`
      : "No searches yet this session";
    card4 = kpiCard("Runtime", memText, makePill(encLabel, encTone, true), sub);
  }

  $("diag-kpis").replaceChildren(card1, card2, card3, card4);
}

function kpiCard(label, value, pillNode, sub, pct = null, valueSuffix = "") {
  const card = element("div", "kpi-card");
  const top = element("div", "kpi-top");
  top.append(element("span", "kpi-label", label));
  if (pillNode) top.append(pillNode);
  const valEl = element("div", "kpi-value");
  valEl.append(document.createTextNode(value));
  if (valueSuffix) valEl.append(element("span", "kpi-value-muted", valueSuffix));
  valEl.title = value + valueSuffix;
  card.append(top, valEl);
  if (pct != null) {
    const track = element("div", "kpi-bar");
    const fill = element("div", "kpi-bar-fill");
    fill.style.width = `${pct}%`;
    track.append(fill);
    card.append(track);
  }
  const subEl = element("div", "kpi-sub", sub);
  subEl.title = sub;
  card.append(subEl);
  return card;
}

function renderLiveActivity({ status, metrics }) {
  const pills = $("diag-live-pills");
  const uptimeText = metrics.uptimeSeconds != null ? `Live · ${fmtElapsed(metrics.uptimeSeconds)}` : "Live · session";
  pills.replaceChildren(makePill(uptimeText, "ok", true));

  const indexing = metrics.indexing || {};
  const cur = indexing.current;
  const fpm = indexing.filesPerMinute || 0;
  const sessionFiles = indexing.sessionFiles || 0;
  const curText = cur ? `${cur.name} (${cur.kind}, ${fmtElapsed(cur.elapsedSeconds)})` : (status.line || "Idle");

  const rows = [
    factRow("Current activity", curText),
    factRow("Throughput (5 min)", fpm > 0
      ? `${fpm.toFixed(1)} files/min · ${sessionFiles.toLocaleString()} ${sessionFiles === 1 ? "file" : "files"}`
      : `${sessionFiles.toLocaleString()} ${sessionFiles === 1 ? "file" : "files"} this session`),
  ];

  const kindEntries = Object.entries(indexing.kindAverages || {});
  if (kindEntries.length) {
    const text = kindEntries
      .map(([k, v]) => `${k}: ${fmtMs(v.avgMs)} (${v.samples})`)
      .join(" · ");
    rows.push(factRow("Session per-kind avg", text));
  }

  if (diagLive.helpers && typeof diagLive.helpers === "object") {
    const parts = Object.entries(diagLive.helpers)
      .filter(([, pid]) => pid != null && pid !== false)
      .map(([name, pid]) => (typeof pid === "number" ? `${name} #${pid}` : name));
    rows.push(factRow("Active helpers", parts.length ? parts.join(" · ") : "None running"));
  }

  $("diag-live").replaceChildren(...rows);
}

function renderSearchLatency({ metrics }) {
  const search = metrics.search || {};
  const last = search.last;
  const enc = search.encoder || {};

  const encTone = enc.state === "ready" ? "ok" : enc.error ? "err" : "muted";
  const encLabel = enc.state === "ready" ? "Encoder ready" : enc.error ? "Encoder error" : `Encoder ${enc.state || "stopped"}`;
  $("diag-search-pills").replaceChildren(makePill(encLabel, encTone, true));

  let lastNode;
  if (last) {
    const frag = document.createDocumentFragment();
    frag.append(
      makePill(last.meaning ? "Semantic" : "Keyword", last.meaning ? "ok" : "muted"),
      document.createTextNode(`${fmtMs(last.totalMs)} (${fmtMs(last.embedMs)}+${fmtMs(last.searchMs)} · ${last.hits.toLocaleString()} ${last.hits === 1 ? "hit" : "hits"})`),
    );
    lastNode = frag;
  } else {
    lastNode = "No searches yet this session";
  }

  const encText = enc.state === "ready" && enc.loadSeconds != null
    ? `Ready · loaded in ${Number(enc.loadSeconds).toFixed(2)} s${enc.source ? ` (${enc.source})` : ""}`
    : (enc.error ? `${enc.state}: ${enc.error}` : (enc.state || "Stopped"));

  $("diag-search").replaceChildren(
    factRow("Last search", lastNode),
    factRow("Avg / p95 total", search.sampleCount
      ? `${fmtMs(search.avgTotalMs)} / ${fmtMs(search.p95TotalMs)} (${(search.total || search.sampleCount).toLocaleString()} ${(search.total || search.sampleCount) === 1 ? "query" : "queries"})`
      : "—"),
    factRow("Avg / p95 embed", search.avgEmbedMs != null ? `${fmtMs(search.avgEmbedMs)} / ${fmtMs(search.p95EmbedMs)}` : "—"),
    factRow("Query encoder", encText),
  );
}

function renderBenchmark() {
  const doctor = diagDoctor || {};
  const benchBox = $("diag-benchmark");
  const pillsEl = $("diag-bench-pills");
  pillsEl.replaceChildren(makePill("Saved · on disk", "muted"));

  if (doctor.error) {
    benchBox.replaceChildren(element("div", "diag-empty", "Unavailable — the diagnostic check failed. Click Retry above to reload saved benchmarks."));
    return;
  }

  const perf = doctor.performance || {};
  const bench = perf.benchmark;
  if (perf.doubtful) pillsEl.append(makePill("Re-check suggested", "warn", true));
  if (bench?.measured_at) pillsEl.append(makePill(fmtShortDate(bench.measured_at), "muted"));

  const deviceOrder = [["npu", "Intel NPU"], ["gpu", "GPU"], ["cpu", "CPU"]];
  const present = bench ? deviceOrder.filter(([k]) => bench[k]) : [];
  if (!present.length) {
    benchBox.replaceChildren(element("div", "diag-empty", "No per-device benchmark saved yet. Click “Re-run Benchmark” above to compare NPU, GPU, and CPU latencies."));
    return;
  }

  const activeDev = diagLive.activeDevice || doctor.active_device || perf.device || "";
  const cols = [
    { key: "text_ms", label: "Text" },
    { key: "picture_ms", label: "Picture" },
    { key: "frame_ms", label: "Frame" },
    { key: "sound_ms", label: "Audio 30s" },
  ];

  // Column min/max for proportional bars
  const bounds = {};
  for (const col of cols) {
    const vals = present.map(([k]) => Number(bench[k]?.[col.key])).filter((v) => Number.isFinite(v) && v > 0);
    bounds[col.key] = vals.length ? { min: Math.min(...vals), max: Math.max(...vals) } : { min: 0, max: 0 };
  }

  const children = [];

  // Speedup callout comparing active/fastest device against CPU (or slowest)
  const baseline = bench.cpu ? { key: "cpu", label: "CPU", data: bench.cpu } : null;
  const compareKey = present.some(([k]) => k === activeDev) ? activeDev : present[0][0];
  const compareLabel = deviceOrder.find(([k]) => k === compareKey)?.[1] || compareKey;
  if (baseline && compareKey !== "cpu" && bench[compareKey]) {
    const cur = bench[compareKey];
    const gains = [];
    if (cur.picture_ms > 0 && baseline.data.picture_ms > 0) {
      const ratio = baseline.data.picture_ms / cur.picture_ms;
      if (ratio >= 1.15) gains.push(`${ratio.toFixed(1)}× faster on pictures`);
    }
    if (cur.text_ms > 0 && baseline.data.text_ms > 0) {
      const ratio = baseline.data.text_ms / cur.text_ms;
      if (ratio >= 1.15) gains.push(`${ratio.toFixed(1)}× faster on text`);
    }
    if (cur.sound_ms > 0 && baseline.data.sound_ms > 0 && gains.length < 2) {
      const ratio = baseline.data.sound_ms / cur.sound_ms;
      if (ratio >= 1.15) gains.push(`${ratio.toFixed(1)}× faster on audio`);
    }
    if (gains.length) {
      const callout = element("div", "bench-callout");
      callout.innerHTML = '<svg viewBox="0 0 16 16" aria-hidden="true"><path d="M9 1.5 L3.5 9 H8 L7 14.5 L12.5 7 H8 Z" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linejoin="round"/></svg>';
      callout.append(document.createTextNode(`${compareLabel} is active — ${gains.join(" and ")} than CPU.`));
      children.push(callout);
    }
  }

  const wrap = element("div", "bench-wrap");
  const table = document.createElement("table");
  table.className = "bench-table";
  const thead = document.createElement("thead");
  const headRow = document.createElement("tr");
  for (const title of ["Device", ...cols.map((c) => c.label), "Load"]) {
    headRow.append(element("th", "", title));
  }
  thead.append(headRow);
  table.append(thead);

  const tbody = document.createElement("tbody");
  for (const [devKey, label] of present) {
    const rowData = bench[devKey];
    const isActive = devKey === activeDev;
    const tr = document.createElement("tr");
    if (isActive) tr.className = "active";

    const devTd = document.createElement("td");
    const devWrap = element("span", "bench-dev", label);
    if (isActive) devWrap.append(makePill("Active", "ok"));
    devTd.append(devWrap);
    tr.append(devTd);

    for (const col of cols) {
      const td = document.createElement("td");
      const val = Number(rowData[col.key]);
      const valid = Number.isFinite(val) && val > 0;
      const cell = element("div", "bench-metric");
      const isFastest = valid && present.length > 1 && val <= bounds[col.key].min * 1.01;
      cell.append(element("span", "bench-num" + (isFastest ? " fastest" : ""), fmtMs(rowData[col.key])));
      if (valid && bounds[col.key].max > 0) {
        const track = element("div", "bench-track");
        const fill = element("div", "bench-fill" + (isFastest || isActive ? " fastest" : ""));
        fill.style.width = `${Math.max(10, Math.round((val / bounds[col.key].max) * 100))}%`;
        track.append(fill);
        cell.append(track);
      }
      td.append(cell);
      tr.append(td);
    }

    const loadVal = rowData.load_s == null || Number.isNaN(Number(rowData.load_s))
      ? "—"
      : `${Number(rowData.load_s).toFixed(2)} s`;
    tr.append(element("td", "", loadVal));
    tbody.append(tr);
  }
  table.append(tbody);
  wrap.append(table);
  children.push(wrap);

  // Footer with cosine agreement pills
  const agreements = [];
  if (bench.npu_agreement != null) {
    const v = Number(bench.npu_agreement);
    const tone = v >= 0.98 ? "ok" : v < 0.95 ? "warn" : "muted";
    agreements.push(makePill(`NPU vs CPU cosine ${v.toFixed(4)}`, tone, true));
  }
  if (bench.gpu_agreement != null) {
    const v = Number(bench.gpu_agreement);
    const tone = v >= 0.98 ? "ok" : v < 0.95 ? "warn" : "muted";
    agreements.push(makePill(`GPU vs CPU cosine ${v.toFixed(4)}`, tone, true));
  }
  if (agreements.length || bench.measured_at) {
    const foot = element("div", "bench-foot");
    const leftGroup = element("div", "bench-agreements");
    leftGroup.append(...agreements);
    foot.append(leftGroup);
    if (bench.measured_at) foot.append(element("span", "", `Measured ${fmtShortDate(bench.measured_at)}`));
    children.push(foot);
  }

  benchBox.replaceChildren(...children);
}

function renderRealWorldSpeeds() {
  const doctor = diagDoctor || {};
  const box = $("diag-indexing-speed");
  if (doctor.error) {
    box.replaceChildren(element("div", "diag-empty", "Unavailable — diagnostic check failed."));
    return;
  }
  const tallies = doctor.performance?.tallies || {};
  const order = [
    ["image", "Image", "picture", "pictures"],
    ["screenshot", "Screenshot", "screenshot", "screenshots"],
    ["pdfPage", "PDF page", "page", "pages"],
    ["docChunk", "Document chunk", "chunk", "chunks"],
    ["audioSecond", "Audio (per sec)", "s", "s"],
    ["videoSecond", "Video (per sec)", "s", "s"],
    ["codeStretch", "Code stretch", "stretch", "stretches"],
  ];
  const entries = [];
  for (const [k, label, one, many] of order) {
    if (tallies[k]) entries.push({ key: k, label, one, many, item: tallies[k] });
  }
  for (const [k, item] of Object.entries(tallies)) {
    if (!order.some(([known]) => known === k)) {
      entries.push({ key: k, label: k, one: "unit", many: "units", item });
    }
  }
  if (!entries.length) {
    box.replaceChildren(element("div", "diag-empty", "Measured automatically as your files are indexed."));
    return;
  }
  const maxMs = Math.max(...entries.map((e) => Number(e.item.ms_per_unit) || 0), 1);
  const rows = entries.map(({ label, one, many, item }) => {
    const row = element("div", "speed-row");
    row.append(element("span", "speed-kind", label));
    const track = element("div", "speed-bar-wrap");
    const fill = element("div", "speed-bar-fill");
    fill.style.width = `${Math.max(8, Math.round(((Number(item.ms_per_unit) || 0) / maxMs) * 100))}%`;
    track.append(fill);
    const units = Math.round(item.units || 0);
    const unitLabel = one === "s" ? `${units.toLocaleString()} s` : `${units.toLocaleString()} ${units === 1 ? one : many}`;
    row.append(track, element("span", "speed-val", `${fmtMs(item.ms_per_unit)} avg · ${unitLabel}`));
    return row;
  });
  box.replaceChildren(...rows);
}

function healthCard(title, pill, mainText, detailText, progress = null) {
  const card = element("div", "health-card");
  const top = element("div", "health-top");
  top.append(element("span", "health-title", title), pill);
  card.append(top, element("div", "health-main", mainText));
  if (progress) {
    const bar = element("div", "health-progress");
    const fill = element("div", "health-progress-fill" + (progress.warn ? " warn" : ""));
    fill.style.width = `${Math.max(0, Math.min(100, progress.pct))}%`;
    bar.append(fill);
    card.append(bar);
  }
  if (detailText) card.append(element("div", "health-detail", detailText));
  return card;
}

function renderHealthCards() {
  const doctor = diagDoctor || {};
  const pillsEl = $("diag-health-pills");
  const grid = $("diag-health");

  if (doctor.error) {
    pillsEl.replaceChildren(makePill("Check failed", "err", true));
    grid.replaceChildren(
      healthCard("Models", makePill("Unavailable", "err", true), "Unavailable (doctor check failed)", "Retry diagnostics above to verify model files."),
      healthCard("Intel NPU Runtime", makePill("Unavailable", "err", true), "Unavailable (doctor check failed)", "OpenVINO probe could not run."),
      healthCard("FFmpeg / FFprobe", makePill("Unavailable", "err", true), "Unavailable (doctor check failed)", "Media tool status unknown."),
      healthCard("Index Database", makePill("Unavailable", "err", true), "Unavailable (doctor check failed)", "Database health could not be inspected."),
    );
    return;
  }

  pillsEl.replaceChildren(makePill(doctor.platform || "Doctor snapshot", "muted"));
  if (doctor.memory_bytes) pillsEl.append(makePill(`${bytes(doctor.memory_bytes)} RAM`, "muted"));

  const npu = doctor.npu || {};
  const probe = npu.probe || {};
  const gguf = doctor.models?.gguf || {};
  const npuModels = doctor.models?.intel_npu || {};
  const idx = doctor.index || {};
  const ffmpeg = doctor.tools?.ffmpeg;
  const ffprobe = doctor.tools?.ffprobe;

  // 1. Models card
  const ggufOk = Boolean(gguf.complete || (gguf.total > 0 && gguf.present >= gguf.total));
  const npuModelsNeeded = Boolean(npu.detected && probe.available);
  const npuModelsOk = !npuModelsNeeded || Boolean(npuModels.complete || (npuModels.total > 0 && npuModels.present >= npuModels.total));
  const modelsOk = ggufOk && npuModelsOk;
  const modelsMain = `${gguf.present || 0}/${gguf.total || 0} GGUF`
    + (npu.detected ? ` · ${npuModels.present || 0}/${npuModels.total || 0} OpenVINO ONNX` : "");
  const missingList = [...(gguf.missing || []), ...(npu.detected ? (npuModels.missing || []) : [])];
  const partialList = [...(gguf.partial || []), ...(npu.detected ? (npuModels.partial || []) : [])];
  let modelsDetail = bytes((gguf.bytes || 0) + (npu.detected ? (npuModels.bytes || 0) : 0)) + " on disk";
  if (partialList.length) modelsDetail = `In progress: ${partialList.slice(0, 2).join(", ")}`;
  else if (missingList.length) modelsDetail = `Missing: ${missingList.slice(0, 3).join(", ")}${missingList.length > 3 ? ` (+${missingList.length - 3} more)` : ""}`;

  const modelsCard = healthCard(
    "Models",
    makePill(modelsOk ? "Healthy" : "Incomplete", modelsOk ? "ok" : "warn", true),
    modelsMain,
    modelsDetail,
  );

  // 2. Intel NPU Runtime + Blob Cache card
  let npuPill, npuMain, npuDetail, npuProg = null;
  if (!npu.detected) {
    npuPill = makePill("Not present", "muted");
    npuMain = "No Intel NPU detected";
    npuDetail = `Using ${doctor.llama_has_gpu ? "GPU / CPU via llama.cpp" : "CPU via llama.cpp"}.`;
  } else if (probe.available) {
    const cached = (npu.cached_stages || []).length;
    const expected = npu.expected_stages_count || 8;
    const cacheComplete = cached >= expected;
    npuPill = makePill("Healthy", "ok", true);
    npuMain = `${probe.npu_name || npu.name} · OpenVINO ${probe.openvino_version || "?"}`;
    npuProg = { pct: expected ? Math.round((100 * cached) / expected) : 0, warn: !cacheComplete };
    const missingStages = npu.missing_stages || [];
    npuDetail = `Blob cache: ${cached}/${expected} stages (${bytes(npu.cache_bytes || 0)})`
      + (missingStages.length ? ` · uncompiled: ${missingStages.slice(0, 3).join(", ")}` : "");
  } else {
    npuPill = makePill("Unavailable", "warn", true);
    npuMain = npu.name || "Intel NPU detected";
    npuDetail = probe.error || "OpenVINO probe reported NPU unavailable.";
  }
  const npuCard = healthCard("Intel NPU Runtime", npuPill, npuMain, npuDetail, npuProg);

  // 3. FFmpeg / FFprobe card
  const mediaOk = Boolean(ffmpeg && ffprobe);
  const mediaPartial = Boolean(ffmpeg || ffprobe) && !mediaOk;
  const mediaCard = healthCard(
    "FFmpeg & FFprobe",
    makePill(mediaOk ? "Healthy" : mediaPartial ? "Partial" : "Missing", mediaOk ? "ok" : "warn", true),
    mediaOk ? "Audio & video indexing enabled" : mediaPartial ? "Partially available" : "Audio & video disabled",
    ffmpeg ? shown(ffmpeg) : "Install FFmpeg to index audio recordings and videos.",
  );

  // 4. Index Database card
  let idxPill, idxMain, idxDetail;
  if (idx.error) {
    idxPill = makePill("Error", "err", true);
    idxMain = "Could not open index database";
    idxDetail = String(idx.error);
  } else if (!idx.exists) {
    idxPill = makePill("Not created", "muted");
    idxMain = "No index database yet";
    idxDetail = "Created automatically once you choose folders to index.";
  } else {
    const hasStopped = Boolean(idx.stopped_file?.path);
    idxPill = makePill(hasStopped ? "Warning" : "Healthy", hasStopped ? "warn" : "ok", true);
    idxMain = `${bytes(idx.bytes || 0)} · ${idx.vector_source || "empty"}`;
    const details = [`${(idx.vectors || 0).toLocaleString()} vectors`];
    if (idx.unfinished_files) details.push(`${idx.unfinished_files.toLocaleString()} long ${idx.unfinished_files === 1 ? "file" : "files"} finishing`);
    if (idx.failed) details.push(`${idx.failed.toLocaleString()} failed`);
    if (hasStopped) details.push(`Watchdog: ${nameOf(idx.stopped_file.path)}`);
    idxDetail = details.join(" · ");
  }
  const indexCard = healthCard("Index Database", idxPill, idxMain, idxDetail);

  grid.replaceChildren(modelsCard, npuCard, mediaCard, indexCard);
}

function renderRecentErrors({ metrics }) {
  const errs = metrics.recentErrors || [];
  const section = $("diag-errors-section");
  section.hidden = errs.length === 0;
  if (!errs.length) return;

  const summary = $("diag-errors-summary");
  summary.replaceChildren(
    element("span", "", `Recent Errors (${errs.length})`),
    makePill("Session log", "err", true),
  );
  const list = $("diag-errors-list");
  list.replaceChildren(...errs.map((err) => {
    const item = element("div", "diag-err-item");
    item.append(
      element("span", "diag-err-clock", err.clock || "--:--"),
      makePill(err.source || "app", "muted"),
      element("span", "diag-err-msg", err.message || ""),
    );
    return item;
  }));
}

function renderFailedFiles() {
  const doctor = diagDoctor || {};
  const failed = !doctor.error ? (doctor.index?.failed_files || []) : [];
  $("diag-failed-section").hidden = failed.length === 0;
  if (!failed.length) return;
  $("diag-failed-pills").replaceChildren(makePill(`${failed.length} ${failed.length === 1 ? "file" : "files"}`, "warn"));
  const failedRows = failed.map((item) => {
    const row = element("div", "row");
    const text = element("div", "text");
    const nameLine = element("div", "name", item.name || "Unknown file");
    if (item.kind) nameLine.append(makePill(item.kind, "muted"));
    text.append(nameLine, element("div", "path", item.detail || "unreadable"));
    row.append(text);
    return row;
  });
  $("diag-failed").replaceChildren(...failedRows);
}

function syncLogSelectorOptions() {
  const select = $("diag-log-select");
  const logs = diagLive.logs || diagDoctor?.logs || {};
  const existing = new Set([...select.options].map((opt) => opt.value));
  for (const key of Object.keys(logs)) {
    if (!existing.has(key)) {
      const opt = element("option", "", LOG_LABELS[key] || key);
      opt.value = key;
      select.append(opt);
    }
  }
}

function hasSelectionInside(node) {
  const sel = window.getSelection();
  if (!sel || sel.isCollapsed || !sel.rangeCount) return false;
  return node.contains(sel.anchorNode) || node.contains(sel.focusNode);
}

function renderLogTail(force = false) {
  const selected = $("diag-log-select").value;
  const logs = diagLive.logs || diagDoctor?.logs || {};
  const entry = logs[selected];
  const el = $("diag-log-tail");
  const meta = $("diag-log-meta");

  let text = "";
  let empty = false;
  if (diagDoctor?.error && !entry) {
    text = `(Unable to read ${selected}: diagnostic check failed)`;
    empty = true;
    meta.textContent = "Unavailable";
  } else if (!entry || !entry.exists || !(entry.tail || []).length) {
    text = `(${selected} is empty or not created yet)`;
    empty = true;
    meta.textContent = entry?.exists ? `0 lines · ${bytes(entry.bytes || 0)}` : "Not created yet";
  } else {
    text = entry.tail.join("\n");
    const lineCount = entry.tail.length;
    meta.textContent = `${lineCount} ${lineCount === 1 ? "line" : "lines"} · ${bytes(entry.bytes || 0)}`;
  }

  const keyChanged = selected !== lastLogKey;
  const textChanged = text !== lastLogText;
  const autoScroll = $("diag-log-autoscroll").checked;
  const visible = el.clientHeight > 0;

  if (!keyChanged && !textChanged) {
    if (visible && autoScroll && (force || logNeedsScrollSync)) {
      el.scrollTop = el.scrollHeight;
      logNeedsScrollSync = false;
    }
    return;
  }

  // Never wipe an active text selection inside the same log file during a background update.
  if (!force && !keyChanged && hasSelectionInside(el)) return;

  const wasNearBottom = !visible || (el.scrollHeight - el.scrollTop - el.clientHeight) <= 28;
  const prevTop = el.scrollTop;

  lastLogKey = selected;
  lastLogText = text;
  el.classList.toggle("empty", empty);
  el.textContent = text;

  if (!visible) {
    logNeedsScrollSync = autoScroll;
  } else if (autoScroll && (keyChanged || wasNearBottom || force || logNeedsScrollSync)) {
    el.scrollTop = el.scrollHeight;
    logNeedsScrollSync = false;
  } else {
    el.scrollTop = prevTop;
  }
}

$("diag-log-select").addEventListener("change", () => renderLogTail(true));

$("diag-log-autoscroll").addEventListener("change", () => {
  if ($("diag-log-autoscroll").checked) {
    const el = $("diag-log-tail");
    el.scrollTop = el.scrollHeight;
    logNeedsScrollSync = false;
  }
});

$("diag-log-tail").addEventListener("scroll", () => {
  const el = $("diag-log-tail");
  if (el.clientHeight === 0) return;
  const atBottom = (el.scrollHeight - el.scrollTop - el.clientHeight) <= 32;
  const box = $("diag-log-autoscroll");
  if (!atBottom && box.checked) box.checked = false;
  else if (atBottom && !box.checked) box.checked = true;
});

async function copyTextFallback(text) {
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

$("diag-copy-log").onclick = async () => {
  clearProblem();
  const text = $("diag-log-tail").textContent || "";
  try {
    await copyTextFallback(text);
    showDiagFeedback("Log copied!", "ok");
  } catch (error) {
    fail(error);
  }
};

$("diag-refresh").onclick = () => {
  clearProblem();
  loadDiagnostics(true);
  pollMetricsOnce();
};
$("diag-retry-doctor").onclick = () => {
  clearProblem();
  loadDiagnostics(true);
};
$("diag-open-logs").onclick = () => { clearProblem(); invoke("open_logs_folder").catch(fail); };
$("diag-copy").onclick = async () => {
  clearProblem();
  $("diag-copy").disabled = true;
  try {
    await invoke("copy_diagnostics");
    showDiagFeedback("Diagnostics copied!", "ok");
  } catch (error) {
    fail(error);
  } finally {
    $("diag-copy").disabled = false;
  }
};
$("diag-rerun-speed").onclick = async () => {
  clearProblem();
  diagLive.speedChecking = true;
  info.speed_checking = true;
  if (info.state) info.state.measuring = true;
  syncBenchmarkButton();
  try {
    await invoke("rerun_speed_check");
    showDiagFeedback("Benchmark running…", "ok", true);
  } catch (error) {
    diagLive.speedChecking = false;
    info.speed_checking = false;
    if (info.state) info.state.measuring = false;
    syncBenchmarkButton();
    fail(error);
  }
};

// MARK: Words & Paths

function countsText(kinds) {
  const part = (count, one, many) => (count > 0 ? `${count.toLocaleString()} ${count === 1 ? one : many}` : null);
  return [
    part((kinds.image || 0) + (kinds.screenshot || 0), "picture", "pictures"),
    part(kinds.pdf, "PDF", "PDFs"),
    part(kinds.doc, "document", "documents"),
    part(kinds.audio, "recording", "recordings"),
    part(kinds.video, "video", "videos"),
    part(kinds.code, "file of code", "files of code"),
  ].filter(Boolean).join(" · ");
}

/// Sizes the way file managers count them: "62 KB", "2.1 MB".
function bytes(count) {
  const n = Math.max(0, Number(count) || 0);
  if (n < 1000) return `${Math.round(n)} bytes`;
  const units = ["KB", "MB", "GB", "TB"];
  let value = n / 1000, unit = 0;
  while (value >= 1000 && unit < units.length - 1) { value /= 1000; unit += 1; }
  return `${value >= 10 || unit === 0 ? Math.round(value) : value.toFixed(1)} ${units[unit]}`;
}

function clock(minute) {
  return `${String(Math.trunc(minute / 60) % 24).padStart(2, "0")}:${String(minute % 60).padStart(2, "0")}`;
}

function minutes(text, fallback) {
  const match = /^(\d{1,2}):(\d{2})/.exec(text || "");
  return match ? Number(match[1]) * 60 + Number(match[2]) : fallback;
}

function canon(path) {
  const s = (path || "").replaceAll("\\", "/");
  if (/^[A-Za-z]:\/+$/.test(s)) return s.slice(0, 2) + "/";
  if (/^\/+$/.test(s)) return "/";
  return s.replace(/\/+$/, "");
}

function pathKey(path) {
  return isWindows ? canon(path).toLowerCase() : canon(path);
}

function nameOf(path) {
  const c = canon(path);
  if (c === "/") return "/";
  if (/^[A-Za-z]:\/$/.test(c)) return isWindows ? c.replace("/", "\\") : c;
  return c.split("/").filter(Boolean).pop() || path;
}

function shown(path) {
  return isWindows ? canon(path).replaceAll("/", "\\") : canon(path);
}

function samePath(a, b) {
  return pathKey(a) === pathKey(b);
}

function element(tag, className, text) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (text != null) node.textContent = text;
  return node;
}

// MARK: Start & Events

async function refresh() {
  info = await invoke("settings_info");
  initialized = true;
  const checking = info.speed_checking !== undefined ? Boolean(info.speed_checking) : Boolean(info.state?.measuring);
  info.speed_checking = checking;
  diagLive.speedChecking = checking;
  if (info.activeDevice !== undefined) diagLive.activeDevice = info.activeDevice;
  if (info.devicePreference !== undefined) diagLive.devicePreference = info.devicePreference;
  if (info.hasIntelNpu !== undefined) diagLive.hasIntelNpu = Boolean(info.hasIntelNpu);
  if (info.state) diagLive.status = info.state;

  renderGeneral();
  renderStatus();
  renderFolders();
  renderFields();
  renderStorage();
  renderCode();
  if (activeTab === "folders") loadSummaries();
  if (activeTab === "code") loadCodeSummaries();
  if (activeTab === "diagnostics") {
    renderDiagnosticsLive();
  }
}

// Back from the code folders window (or anything else that changed the settings): shown as they are now.
window.addEventListener("focus", () => {
  refresh().catch(() => {});
  if (canPollMetrics()) startMetricsPolling(true);
});

// Indexing as it goes, and what's indexed under each folder at most every two seconds.
let summariesTimer = null;
tauri.event.listen("state", ({ payload }) => {
  if (!initialized) return;
  const before = info.state || {};
  info.state = payload || {};
  diagLive.status = info.state;
  if (info.state.measuring !== undefined) {
    const isChecking = Boolean(info.state.measuring);
    diagLive.speedChecking = isChecking;
    info.speed_checking = isChecking;
  }

  renderStatus();
  renderStorage();
  renderUpdates();
  if (activeTab === "diagnostics") renderDiagnosticsLive();

  // Refresh storage byte sizes when model finishes or indexing settles to idle.
  const modelBecameReady = before.model?.state !== "ready" && info.state.model?.state === "ready";
  const becameIdle = before.activity !== "idle" && info.state.activity === "idle";
  if (modelBecameReady || becameIdle) {
    refresh().catch(() => {});
  }

  // The code index's progress isn't in the state: its folders are asked again while the tab is up.
  const counts = info.state.searchable !== before.searchable || info.state.pending !== before.pending;
  const load = activeTab === "folders" && counts ? loadSummaries : activeTab === "code" ? loadCodeSummaries : null;
  if (load && !summariesTimer) {
    summariesTimer = setTimeout(() => { summariesTimer = null; load(); }, 2000);
  }
});

tauri.event.listen("speed", ({ payload }) => {
  diagLive.speedChecking = false;
  info.speed_checking = false;
  if (info.state) info.state.measuring = false;
  syncBenchmarkButton();
  if (payload && payload.error) {
    showDiagFeedback("Benchmark failed", "error");
    fail(`Benchmark failed: ${payload.error}`);
  } else {
    showDiagFeedback("Benchmark updated!", "ok");
  }
  refresh().catch(() => {});
  if (activeTab === "diagnostics" || diagDoctorLoaded) {
    loadDiagnostics(true);
  }
});

async function start() {
  try {
    await refresh();
  } catch (error) {
    fail(`Couldn't load settings: ${error}`);
  }
  // Debug runs (--debug-settings): the page is up.
  if (info.debug) {
    invoke("debug_report", { report: { settings: true, hotkey: info.hotkey, openAtLogin: info.openAtLogin,
                                       canOpenAtLogin: info.canOpenAtLogin, folders: info.folders } }).catch(() => {});
  }
  const asked = new URLSearchParams(location.search).get("tab");   // dev snapshots: ?tab=folders
  showTab(asked || "general");
}

start();
