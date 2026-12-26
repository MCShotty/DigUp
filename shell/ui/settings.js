// DigUp's Settings window: General (4 card groups: behavior, compute hardware, shortcut, updates),
// Folders (indexing status with timed pause presets, watched/skipped folders, exclude-extension tag editor,
// scheduled hours), Code (code folders, timed pause, editor, turn off), Storage (model progress/NPU track,
// index breakdown, privacy), and Diagnostics (health check & bundle export, KPIs, index breakdown, benchmarks,
// live throughput & latency sparklines, failed/skipped inspector with 1-click retry, and live-tailing log viewer).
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
  downloading_uv: { step: 1, text: "Setting up Intel NPU · Step 1/4 (downloading installer)" },
  installing_python: { step: 2, text: "Setting up Intel NPU · Step 2/4 (installing Python)" },
  installing_packages: { step: 3, text: "Setting up Intel NPU · Step 3/4 (installing OpenVINO)" },
  probing: { step: 4, text: "Setting up Intel NPU · Step 4/4 (checking hardware)" },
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

const EXT_SUGGESTIONS = ["heic", "raw", "mov", "mp4", "svg", "gif"];

const KIND_META = {
  image: { label: "Photos", cls: "kind-image" },
  screenshot: { label: "Screenshots", cls: "kind-screenshot" },
  pdf: { label: "PDFs", cls: "kind-pdf" },
  doc: { label: "Documents", cls: "kind-doc" },
  audio: { label: "Audio", cls: "kind-audio" },
  video: { label: "Video", cls: "kind-video" },
  code: { label: "Code", cls: "kind-code" },
};

let initialized = false;
let activeTab = "general";
let info = {};
let summaries = null;         // what's indexed under each folder (search-service's summaries)
let removing = null;          // the folder whose removal is being confirmed
let removingInFlight = false;
let codeSummaries = null;     // what's indexed under each code folder
let removingCode = null;      // the code folder whose removal is being confirmed
let turningOffCode = false;
const expandedWhy = new Set();// pathKey(folder) of folders whose "why" reasons list is expanded
let lastEditorsKey = "";      // avoids rebuilding #code-editor options when unchanged

// Updates / device / pause in-flight guards
let checkingUpdates = false;
let deviceSwitching = false;
let pauseInFlight = false;
let indexNowInFlight = false;
let pauseCountdownTimer = null;
let copyCmdTimer = null;

// Serialized skip-types tag editor state
let skipTypesList = [];
let typesSaving = false;
let typesDirty = false;
let typesBadgeTimer = null;

// Serialized schedule hours state
let hoursSaving = false;
let hoursDirty = false;
let pendingHours = null;
let hoursReqSeq = 0;

let recording = false;
let cancelShortcut = null;

// Index breakdown state (shared across Storage & Diagnostics)
let breakdownData = null;
let breakdownMetric = "files"; // "files" | "vectors" | "source_bytes"
let loadingBreakdown = false;
let lastStorageBreakdownSig = "";
let lastDiagBreakdownSig = "";

// Diagnostics state (split between sub-ms live metrics_snapshot and cached/on-demand diagnostics_info)
let diagDoctor = null;        // latest `doctor` section from diagnostics_info
let diagChecks = null;        // latest structured health checks array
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
let diagDoctorSeq = 0;
let loadingMetrics = false;
let diagMetricsSeq = 0;
let metricsTimer = null;
let metricsPollErrors = 0;
let metricsBackoffMs = 3000;
let lastUpdatedAt = null;
let feedbackTimer = null;

// Diagnostics anti-wipe render signatures
let lastKpiSig = "";
let lastLiveSig = "";
let lastSearchSig = "";
let lastErrorsSig = "";

// Diagnostics Failed & Skipped Files Inspector state (F5)
let issuesTab = "failed";     // "failed" | "skipped"
let issuesRoot = null;        // optional folder path filter (e.g. from Settings -> Folders drill-down)
let issuesQuery = "";
let issuesReasonFilter = null;
let issuesData = {
  failed: { total: 0, by_reason: {}, files: [], fallback: false },
  skipped: { total: 0, by_reason: {}, files: [], fallback: false },
};
let loadingIssues = false;
let issuesSeq = 0;
let retryingAllFailed = false;
const retryingFilePaths = new Set();

// Log Viewer state
let logLevelFilter = "all";   // "all" | "warn" | "error"
let logSearchQuery = "";
let lastLogKey = "";
let lastLogRenderSig = "";
let logNeedsScrollSync = false;
let logProgrammaticScroll = false;
let logPollSeq = 0;

// Folder summary timer
let summariesTimer = null;

// MARK: Errors & Clipboard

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

async function copyTextNative(text) {
  try {
    await invoke("copy_text", { text });
  } catch {
    await copyTextFallback(text);
  }
}

function redactPathsLocal(text) {
  let out = String(text || "");
  out = out.replace(/\/Users\/[^/\s"']+/g, "/Users/<user>");
  out = out.replace(/\/home\/[^/\s"']+/g, "/home/<user>");
  out = out.replace(/[A-Za-z]:\\Users\\[^\\\s"']+/g, "C:\\Users\\<user>");
  return out;
}

// MARK: Tabs (full ARIA tablist + Left/Right/Home/End keyboard navigation)

const tabButtons = [...document.querySelectorAll('#tabs button[role="tab"]')];

function clearSummariesTimer() {
  if (summariesTimer) {
    clearTimeout(summariesTimer);
    summariesTimer = null;
  }
}

function clearFeedbackTimer() {
  if (feedbackTimer) {
    clearTimeout(feedbackTimer);
    feedbackTimer = null;
  }
}

function showTab(name, focusTab = false) {
  const valid = tabButtons.some((btn) => btn.dataset.tab === name) ? name : "general";
  if (valid !== "general") stopShortcutRecording(false);
  if (valid !== activeTab) {
    clearSummariesTimer();
    clearFeedbackTimer();
    closePauseMenus();
  }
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
  if (valid === "storage") loadBreakdown();
  if (valid === "diagnostics") {
    if (!diagDoctorLoaded) {
      renderDiagnosticsSkeleton();
      loadDiagnostics(false);
    } else {
      renderDiagnosticsFull(true);
    }
    loadBreakdown();
    loadIssues();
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
  const shortLabels = { npu: "Intel NPU", gpu: "GPU", cpu: "CPU" };
  const base = "DigUp times the Intel NPU, graphics card and processor and uses whichever is "
    + "fastest. Switching between the Intel NPU and GPU/CPU reindexes once.";
  const isBusy = switching || deviceSwitching || Boolean(info.speed_checking || info.state?.measuring);
  const pillSlot = $("general-device-pill");
  if (pillSlot) {
    if (isBusy) {
      pillSlot.replaceChildren(makePill("Switching…", "warn", true));
    } else {
      const dev = info.activeDevice || (info.processorOnly ? "cpu" : null);
      const label = dev ? (shortLabels[dev] || dev) : "Automatic";
      pillSlot.replaceChildren(makePill(label, dev ? "ok" : "muted", true));
    }
  }
  if (isBusy) {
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
  const showLogin = Boolean(info.canOpenAtLogin);
  const showTray = Boolean(info.canChooseTrayClick);
  const showCenter = Boolean(info.canCenter);
  $("login-option").hidden = !showLogin;
  $("login").checked = Boolean(info.openAtLogin);
  $("tray-click-option").hidden = !showTray;
  for (const choice of document.querySelectorAll('input[name="tray-click"]')) {
    choice.checked = choice.value === info.trayClick;
  }
  $("center-option").hidden = !showCenter;
  $("center").checked = Boolean(info.centered);
  const behaviorSec = $("general-behavior-section");
  if (behaviorSec) behaviorSec.hidden = !(showLogin || showTray || showCenter);

  const hasNpu = Boolean(info.hasIntelNpu);
  $("device-option").hidden = !hasNpu;
  $("processor-option").hidden = hasNpu;
  $("processor").checked = Boolean(info.processorOnly);
  if (hasNpu) {
    if (document.activeElement !== $("device-select")) {
      $("device-select").value = info.devicePreference || "auto";
    }
  }
  renderDeviceInfo(deviceSwitching);

  const shortcut = info.shortcut || {};
  const byHand = shortcut.method === "by_hand";
  $("keys").hidden = byHand;
  $("keys").replaceChildren(...splitHotkey(info.hotkey).map((k) => element("span", "key", k)));
  const note = notes[shortcut.method];
  $("shortcut-note").hidden = !note;
  $("shortcut-note").textContent = note || "";
  const cmdRow = $("shortcut-command-row");
  if (cmdRow) cmdRow.hidden = !byHand;
  $("shortcut-command").textContent = shortcut.command || "";
  $("change-shortcut").hidden = shortcut.method !== "grab" || recording;
  $("recording").hidden = !recording;
  $("copilot-key-option").hidden = !info.canUseCopilotKey;
  $("copilot-key").checked = Boolean(info.copilotKey);
  renderUpdates();
}

$("general-view-benchmark")?.addEventListener("click", () => {
  showTab("diagnostics");
  requestAnimationFrame(() => {
    $("diag-benchmark")?.scrollIntoView({ behavior: "smooth", block: "center" });
  });
});

$("copy-shortcut-command")?.addEventListener("click", async () => {
  const cmd = info.shortcut?.command || $("shortcut-command").textContent || "";
  if (!cmd) return;
  clearProblem();
  const btn = $("copy-shortcut-command");
  try {
    await copyTextNative(cmd);
    if (copyCmdTimer) clearTimeout(copyCmdTimer);
    btn.textContent = "Copied!";
    copyCmdTimer = setTimeout(() => {
      copyCmdTimer = null;
      btn.textContent = "Copy Command";
    }, 1800);
  } catch (error) {
    fail(error);
  }
});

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
  const isBusyUpdate = Boolean(update && (update.state === "downloading" || update.state === "installing"));
  version.classList.toggle("available", isAvailable);
  version.disabled = !isAvailable;
  version.textContent = !update ? `DigUp ${info.version || ""}`
    : update.state === "downloading" ? `Downloading DigUp ${update.version}…` + (update.percent != null ? ` ${update.percent}%` : "")
    : update.state === "installing" ? `Installing DigUp ${update.version}…` : `DigUp ${update.version} is available`;

  const checkBtn = $("check-now");
  checkBtn.disabled = checkingUpdates || isBusyUpdate;
  checkBtn.textContent = checkingUpdates ? "Checking…"
    : update?.state === "downloading" ? "Downloading…"
    : update?.state === "installing" ? "Installing…"
    : "Check Now";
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
  if (checkingUpdates) return;
  clearProblem();
  checkingUpdates = true;
  renderUpdates();
  try {
    await invoke("check_for_updates");
  } catch (error) {
    fail(error);
  } finally {
    checkingUpdates = false;
    renderUpdates();
  }
};

/// A switch: syncs `info[infoKey]`, disables while in flight, or reverts and explains why.
function wire(box, command, infoKey, onDone) {
  box.addEventListener("change", async () => {
    clearProblem();
    const next = box.checked;
    box.disabled = true;
    try {
      await invoke(command, { on: next });
      if (infoKey) info[infoKey] = next;
      if (onDone) onDone(next);
    } catch (error) {
      box.checked = !next;
      fail(error);
    } finally {
      box.disabled = false;
    }
  });
}

wire($("login"), "set_open_at_login", "openAtLogin");
wire($("center"), "set_center_panel", "centered");
wire($("processor"), "set_processor_only", "processorOnly", (on) => {
  const pref = on ? "cpu" : "auto";
  info.devicePreference = pref;
  diagLive.devicePreference = pref;
  deviceSwitching = true;
  diagLive.speedChecking = true;
  info.speed_checking = true;
  if (info.state) info.state.measuring = true;
  syncBenchmarkButton();
  renderDeviceInfo(true);
  renderStorage();
  refresh().catch(() => {});
});
wire($("copilot-key"), "set_copilot_key", "copilotKey");
wire($("update-checks"), "set_update_checks", "updateChecks");

$("device-select").addEventListener("change", async () => {
  clearProblem();
  const previousPref = info.devicePreference || "auto";
  const chosen = $("device-select").value;
  $("device-select").disabled = true;
  deviceSwitching = true;
  renderDeviceInfo(true);
  try {
    await invoke("set_device_preference", { device: chosen });
    info.devicePreference = chosen;
    info.processorOnly = chosen === "cpu";
    diagLive.devicePreference = chosen;
    // Do NOT optimistically claim activeDevice or race `digup doctor` against `speed`/`download-model`;
    // wait for "speed" / "state" events to settle and reload diagnostics.
    const needsDownload = chosen === "npu" || info.state?.model?.state !== "ready";
    if (!needsDownload) {
      diagLive.speedChecking = true;
      info.speed_checking = true;
      if (info.state) info.state.measuring = true;
      syncBenchmarkButton();
    }
    renderDeviceInfo(true);
    renderStorage();
    refresh().catch(() => {});
  } catch (error) {
    deviceSwitching = false;
    info.devicePreference = previousPref;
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
    const radios = [...document.querySelectorAll('input[name="tray-click"]')];
    for (const r of radios) r.disabled = true;
    try {
      await invoke("set_tray_click", { click: next });
      info.trayClick = next;
    } catch (error) {
      for (const radio of radios) radio.checked = radio.value === previous;
      fail(error);
    } finally {
      for (const r of radios) r.disabled = false;
    }
  });
}

// MARK: The shortcut (where DigUp grabs it itself: Windows, X11; shortcut.js)

function stopShortcutRecording(restoreFocus = false) {
  if (cancelShortcut) {
    const stop = cancelShortcut;
    cancelShortcut = null;
    stop();
  }
  if (recording) {
    recording = false;
    $("recording").textContent = "";
    renderGeneral();
    if (restoreFocus && activeTab === "general" && !$("change-shortcut").hidden) {
      $("change-shortcut").focus();
    }
  }
}

$("change-shortcut").onclick = () => {
  stopShortcutRecording(false);
  recording = true;
  clearProblem();
  renderGeneral();
  cancelShortcut = recordShortcut((text) => { $("recording").textContent = text; }, (shown, problem) => {
    cancelShortcut = null;
    recording = false;
    $("recording").textContent = "";
    if (shown) info.hotkey = shown;
    if (problem) fail(problem);
    renderGeneral();
    if (activeTab === "general" && !$("change-shortcut").hidden) $("change-shortcut").focus();
  }) || null;
};

// MARK: Folders & Timed Pause Presets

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

function formatPausedUntil(epochSec) {
  const targetMs = Number(epochSec) * 1000;
  if (!Number.isFinite(targetMs) || targetMs <= 0) return "";
  const diffMin = Math.ceil((targetMs - Date.now()) / 60000);
  if (diffMin <= 0) return "Resumes soon";
  if (diffMin < 60) return `Resumes in ${diffMin}m`;
  const d = new Date(targetMs);
  return `Resumes at ${d.toLocaleTimeString(undefined, { hour: "2-digit", minute: "2-digit" })}`;
}

function syncPauseCountdownTimer() {
  const state = info.state || {};
  const needs = Boolean(state.paused && state.pausedUntil);
  if (needs && !pauseCountdownTimer) {
    pauseCountdownTimer = setInterval(() => {
      if (!(info.state?.paused && info.state?.pausedUntil)) {
        clearInterval(pauseCountdownTimer);
        pauseCountdownTimer = null;
        return;
      }
      renderStatus();
      renderCode();
    }, 15000);
  } else if (!needs && pauseCountdownTimer) {
    clearInterval(pauseCountdownTimer);
    pauseCountdownTimer = null;
  }
}

function closePauseMenus(restoreFocus = false) {
  let focusTarget = null;
  for (const [btnId, menuId] of [["pause", "pause-menu"], ["code-pause", "code-pause-menu"]]) {
    const btn = $(btnId);
    const menu = $(menuId);
    if (menu && !menu.hidden && !focusTarget && btn) focusTarget = btn;
    if (menu) menu.hidden = true;
    if (btn) btn.setAttribute("aria-expanded", "false");
  }
  if (restoreFocus && focusTarget && !focusTarget.hidden) {
    focusTarget.focus();
  }
}

function anyPauseMenuOpen() {
  return (!$("pause-menu")?.hidden) || (!$("code-pause-menu")?.hidden);
}

async function setPaused(paused, minutes = null) {
  if (pauseInFlight) return;
  closePauseMenus(false);
  clearProblem();
  pauseInFlight = true;
  renderStatus();
  renderCode();
  try {
    const args = { paused: Boolean(paused) };
    if (paused && minutes != null && minutes > 0) args.minutes = minutes;
    await invoke("pause_indexing", args);
  } catch (error) {
    fail(error);
  } finally {
    pauseInFlight = false;
    renderStatus();
    renderCode();
  }
}

function wirePauseControl(btnId, menuId) {
  const btn = $(btnId);
  const menu = $(menuId);
  if (!btn || !menu) return;
  const menuItems = () => [...menu.querySelectorAll('button[role="menuitem"]:not(:disabled)')];
  const openMenu = (focusLast = false) => {
    closePauseMenus(false);
    menu.hidden = false;
    btn.setAttribute("aria-expanded", "true");
    const items = menuItems();
    if (items.length) (focusLast ? items[items.length - 1] : items[0]).focus();
  };
  btn.addEventListener("click", (event) => {
    event.stopPropagation();
    if (pauseInFlight) return;
    if (info.state?.paused) {
      setPaused(false);
      return;
    }
    if (menu.hidden) openMenu(false);
    else closePauseMenus(false);
  });
  btn.addEventListener("keydown", (event) => {
    if (pauseInFlight || info.state?.paused) return;
    if (event.key === "ArrowDown" && menu.hidden) {
      event.preventDefault();
      openMenu(false);
    } else if (event.key === "ArrowUp" && menu.hidden) {
      event.preventDefault();
      openMenu(true);
    }
  });
  menu.addEventListener("keydown", (event) => {
    const items = menuItems();
    if (!items.length) return;
    const idx = items.indexOf(document.activeElement);
    if (event.key === "ArrowDown") {
      event.preventDefault();
      items[(idx + 1 + items.length) % items.length].focus();
    } else if (event.key === "ArrowUp") {
      event.preventDefault();
      items[(idx - 1 + items.length) % items.length].focus();
    } else if (event.key === "Home") {
      event.preventDefault();
      items[0].focus();
    } else if (event.key === "End") {
      event.preventDefault();
      items[items.length - 1].focus();
    } else if (event.key === "Escape") {
      event.preventDefault();
      event.stopPropagation();
      closePauseMenus(true);
    } else if (event.key === "Tab") {
      closePauseMenus(false);
    }
  });
  menu.addEventListener("click", (event) => {
    const item = event.target.closest("button[data-pause-minutes]");
    if (!item) return;
    event.stopPropagation();
    const raw = item.dataset.pauseMinutes;
    const mins = raw ? Number(raw) : null;
    setPaused(true, Number.isFinite(mins) && mins > 0 ? mins : null);
  });
}

wirePauseControl("pause", "pause-menu");
wirePauseControl("code-pause", "code-pause-menu");

document.addEventListener("click", (event) => {
  if (!event.target.closest(".pause-menu-wrap")) closePauseMenus();
});

$("index-now")?.addEventListener("click", async () => {
  if (indexNowInFlight) return;
  clearProblem();
  indexNowInFlight = true;
  renderStatus();
  try {
    await invoke("index_now");
  } catch (error) {
    fail(error);
  } finally {
    indexNowInFlight = false;
    renderStatus();
  }
});

function renderScheduleStatusPill() {
  const slot = $("hours-status-pills");
  if (!slot) return;
  const hours = info.indexHours || { on: false, start: 60, end: 420 };
  const state = info.state || {};
  if (!hours.on) {
    slot.replaceChildren(makePill("All day", "muted"));
  } else if (state.heldUntil) {
    slot.replaceChildren(makePill(`Held until ${state.heldUntil}`, "warn", true));
  } else {
    slot.replaceChildren(makePill("Active window", "ok", true));
  }
}

function renderHoursHint(startMin, endMin) {
  const hint = $("hours-hint");
  if (!hint) return;
  if (startMin === endMin) {
    hint.textContent = "Same start and end time — indexes all day.";
    hint.classList.add("warn");
  } else if (endMin < startMin) {
    hint.textContent = `Overnight window: ${clock(startMin)} → ${clock(endMin)} next day (crosses midnight).`;
    hint.classList.remove("warn");
  } else {
    hint.textContent = `Indexes daily from ${clock(startMin)} to ${clock(endMin)}.`;
    hint.classList.remove("warn");
  }
}

/// How indexing goes: status line, status pill, progress bar with ARIA, counts, Index Now, and Timed Pause/Resume.
function renderStatus() {
  const state = info.state || {};
  const model = state.model || {};
  const hasMainFolders = Boolean(info.folders?.length);
  const hasCodeFolders = Boolean(info.code?.folders?.length);
  const hasAnyFolders = hasMainFolders || hasCodeFolders;

  $("status-line").textContent = state.line || (hasAnyFolders ? "" : "No folders chosen yet");

  // Status pill
  const pillSlot = $("status-pill-slot");
  if (pillSlot) {
    const pills = [];
    if (state.activity === "failed") pills.push(makePill("Error", "err", true));
    else if (state.paused) {
      const countdown = state.pausedUntil ? formatPausedUntil(state.pausedUntil) : "";
      pills.push(makePill(countdown ? `Paused · ${countdown}` : "Paused", "warn", true));
    } else if (state.heldUntil) pills.push(makePill(`Held until ${state.heldUntil}`, "warn", true));
    else if (model.state === "downloading" || model.state === "npu_setup") pills.push(makePill("Setting up", "warn", true));
    else if (state.activity === "indexing" || state.activity === "finishing") pills.push(makePill("Indexing", "ok", true));
    else if (hasMainFolders && (state.pending || 0) === 0 && state.activity === "idle") pills.push(makePill("Synced", "ok", true));
    pillSlot.replaceChildren(...pills);
  }

  // Progress bar with ARIA semantics
  const bar = $("status-bar");
  const hasProgress = state.progress != null && Number.isFinite(Number(state.progress));
  bar.hidden = !hasProgress;
  const pct = hasProgress ? Math.max(0, Math.min(100, Math.round(100 * Number(state.progress)))) : 0;
  $("status-fill").style.width = `${pct}%`;
  if (hasProgress) {
    bar.setAttribute("aria-valuenow", String(pct));
    bar.setAttribute("aria-valuetext", `${pct}%`);
  } else {
    bar.removeAttribute("aria-valuenow");
  }

  // Detail line — suppress misleading "0 of 0 files searchable" when no folders or while model is downloading
  const modelReady = !model.state || model.state === "ready";
  const parts = [];
  if (hasMainFolders && (modelReady || (state.files || 0) > 0)) {
    parts.push(`${(state.searchable || 0).toLocaleString()} of ${(state.files || 0).toLocaleString()} files searchable`);
  } else if (!hasMainFolders && hasCodeFolders) {
    parts.push("Code search active");
  }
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

  // Index Now button (when not busy and folders exist)
  const indexNowBtn = $("index-now");
  if (indexNowBtn) {
    const canIndexNow = hasMainFolders && !state.busy && !state.paused && modelReady;
    indexNowBtn.hidden = !canIndexNow;
    indexNowBtn.disabled = indexNowInFlight;
    indexNowBtn.textContent = indexNowInFlight ? "Starting…" : "Index Now";
  }

  // Pause control visible whenever main OR code folders exist
  const pauseWrap = $("pause-wrap");
  const pauseBtn = $("pause");
  if (pauseWrap) pauseWrap.hidden = !hasAnyFolders;
  if (pauseBtn) {
    pauseBtn.disabled = pauseInFlight;
    if (state.paused) {
      pauseBtn.textContent = pauseInFlight ? "Resuming…" : "Resume";
      pauseBtn.removeAttribute("aria-haspopup");
      $("pause-menu").hidden = true;
    } else {
      pauseBtn.textContent = pauseInFlight ? "Pausing…" : "Pause ▾";
      pauseBtn.setAttribute("aria-haspopup", "menu");
    }
  }

  renderScheduleStatusPill();
  syncPauseCountdownTimer();
}

async function loadSummaries() {
  try {
    summaries = (await ask({ op: "summaries" })).roots || [];
  } catch {
    summaries = summaries || [];
  }
  renderFolders();
}

function emptyListCard(message, buttonLabel, onClick) {
  const wrap = element("div", "empty-rich");
  const left = element("div", "empty-rich-text");
  const icon = element("span", "empty-icon");
  icon.setAttribute("aria-hidden", "true");
  icon.innerHTML = '<svg viewBox="0 0 24 24"><path d="M3 7a2 2 0 0 1 2-2h4l2 2h8a2 2 0 0 1 2 2v8a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z"/></svg>';
  left.append(icon, element("span", "", message));
  wrap.append(left);
  if (buttonLabel && onClick) {
    const btn = element("button", "primary btn-compact", buttonLabel);
    btn.type = "button";
    btn.onclick = onClick;
    wrap.append(btn);
  }
  return wrap;
}

function renderFolders(focusTargetId = null) {
  const rows = $("folder-rows");
  const savedFocus = focusTargetId || captureFocusId(rows);
  rows.replaceChildren();
  const hasFolders = Boolean(info.folders?.length);
  $("add-folders").hidden = !hasFolders;
  if (!hasFolders) {
    rows.append(emptyListCard("No folders yet. Add the ones DigUp should search.", "Add Folders…", () => {
      clearProblem();
      invoke("choose_folders").catch(fail);
    }));
  }
  for (const folder of info.folders || []) {
    const summary = (summaries || []).find((item) => samePath(item.path, folder)) || null;
    rows.append(folderItem(folder, summary, false));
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
  if (!typesSaving && !typesDirty) {
    skipTypesList = [...(info.skipTypes || [])];
    renderSkipTypesEditor();
  }

  const hours = info.indexHours || { on: false, start: 60, end: 420 };
  const startEl = $("hours-start");
  const endEl = $("hours-end");
  const editingTimes = document.activeElement === startEl || document.activeElement === endEl;
  if (!hoursSaving && !hoursDirty && !editingTimes && document.activeElement !== $("hours")) {
    $("hours").checked = Boolean(hours.on);
    $("times").hidden = !hours.on;
  }
  if (!hoursSaving && !hoursDirty && document.activeElement !== startEl) startEl.value = clock(hours.start);
  if (!hoursSaving && !hoursDirty && document.activeElement !== endEl) endEl.value = clock(hours.end);
  renderHoursHint(hours.start, hours.end);
  renderScheduleStatusPill();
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

let whyDrawerCounter = 0;

function folderItem(folder, summary, code = false) {
  const fKey = pathKey(folder);
  const item = element("div", "folder-item");
  const row = element("div", "row");
  const text = element("div", "text");
  const name = element("div", "name", nameOf(folder));
  if (summary?.missing || summary?.unreadable) name.append(element("span", "flag", summary.missing ? "Not connected" : "No access"));
  text.append(name, element("div", "path", shown(folder)));
  if (summary && Object.keys(summary.kinds || {}).length) text.append(element("div", "counts", countsText(summary.kinds)));
  const side = element("div", "side");
  let drawer = null;

  if (summary) {
    side.append(element("div", "indexed", summary.missing || summary.unreadable ? "Kept for when it's back"
      : `${summary.indexed.toLocaleString()} of ${summary.files.toLocaleString()} indexed`));
    // What the last sync never queued from this folder, by reason (the helper's left_out, through the status).
    const leftOutKey = Object.keys((info.state || {}).leftOut || {}).find((path) => samePath(path, folder));
    const leftOut = code || !leftOutKey ? {} : info.state.leftOut[leftOutKey];
    const notRead = Object.values(leftOut).reduce((sum, count) => sum + count, 0);

    const stateNodes = [];
    if (summary.pending) stateNodes.push(document.createTextNode(`${summary.pending.toLocaleString()} waiting`));
    if (summary.unfinished) stateNodes.push(document.createTextNode(`${summary.unfinished.toLocaleString()} long ${summary.unfinished === 1 ? "file" : "files"} to finish`));
    if (summary.skipped) stateNodes.push(document.createTextNode(`${summary.skipped.toLocaleString()} skipped`));
    if (summary.failed) {
      if (!code) {
        const failLink = element("button", "issue-link", `${summary.failed.toLocaleString()} couldn't be read`);
        failLink.type = "button";
        failLink.title = "Inspect failed files in Diagnostics";
        failLink.dataset.focusId = `failed-link:${fKey}`;
        failLink.onclick = () => openFailedFilesForFolder(folder);
        stateNodes.push(failLink);
      } else {
        stateNodes.push(document.createTextNode(`${summary.failed.toLocaleString()} couldn't be read`));
      }
    }
    if (notRead) stateNodes.push(document.createTextNode(`${notRead.toLocaleString()} not read`));

    if (stateNodes.length) {
      const line = element("div", "states");
      stateNodes.forEach((node, idx) => {
        if (idx > 0) line.append(document.createTextNode(" · "));
        line.append(node);
      });
      const reasons = reasonLines(leftOut, summary.skipped_reasons || {});
      if (reasons.length) {
        const whyKey = `${code ? "code" : "main"}:${fKey}`;
        const isOpen = expandedWhy.has(whyKey);
        const drawerId = `reasons-${++whyDrawerCounter}`;
        const why = element("button", "why", "why");
        why.type = "button";
        why.title = "Why some files aren't searchable";
        why.setAttribute("aria-expanded", String(isOpen));
        why.setAttribute("aria-controls", drawerId);
        why.dataset.focusId = `why:${whyKey}`;

        // Placed in DOM AFTER `.row` so reading/tab order follows the button naturally (#23).
        drawer = element("div", "reasons-drawer");
        drawer.id = drawerId;
        drawer.hidden = !isOpen;
        for (const reason of reasons) drawer.append(element("div", null, reason));

        why.onclick = () => {
          const next = !expandedWhy.has(whyKey);
          if (next) expandedWhy.add(whyKey); else expandedWhy.delete(whyKey);
          drawer.hidden = !next;
          why.setAttribute("aria-expanded", String(next));
        };
        line.append(document.createTextNode(" "), why);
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
  item.append(row);
  if (drawer) item.append(drawer);
  if (!code && removing && samePath(removing, folder)) item.append(confirmRemoval(folder, summary, false));
  if (code && removingCode && samePath(removingCode, folder)) item.append(confirmRemoval(folder, summary, true));
  return item;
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
  cancel.disabled = removingInFlight;
  cancel.dataset.focusId = `confirm-cancel:${fKey}`;
  cancel.onclick = () => {
    if (removingInFlight) return;
    removing = removingCode = null;
    if (code) renderCode(`code-rm:${fKey}`);
    else renderFolders(`main-rm:${fKey}`);
  };
  const remove = element("button", "danger", removingInFlight ? "Removing…" : "Remove");
  remove.type = "button";
  remove.disabled = removingInFlight;
  remove.dataset.focusId = `confirm-rm:${fKey}`;
  remove.onclick = async () => {
    if (removingInFlight) return;
    clearProblem();
    removingInFlight = true;
    cancel.disabled = true;
    remove.disabled = true;
    remove.textContent = "Removing…";
    try {
      await invoke(code ? "remove_code_folder" : "remove_folder", { folder });
      removing = removingCode = null;
    } catch (error) {
      fail(error);
    } finally {
      removingInFlight = false;
    }
    await refresh().catch(fail);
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
  await refresh().catch(fail);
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

// MARK: F7 Exclude-Extension Tag Editor (serialized saves, chips, quick-add suggestions)

function normalizeExtensions(raw) {
  return String(raw || "")
    .split(/[,\s;]+/)
    .map((s) => s.trim().replace(/^\.+/, "").toLowerCase())
    .filter(Boolean);
}

function showTypesSaveStatus(text, saving = false) {
  const badge = $("types-save-status");
  if (!badge) return;
  if (typesBadgeTimer) {
    clearTimeout(typesBadgeTimer);
    typesBadgeTimer = null;
  }
  badge.textContent = text || "";
  badge.classList.toggle("saving", saving);
  if (text && !saving) {
    typesBadgeTimer = setTimeout(() => {
      typesBadgeTimer = null;
      badge.textContent = "";
    }, 2000);
  }
}

function renderSkipTypesEditor() {
  const chipsWrap = $("types-chips");
  const suggestWrap = $("types-suggestions");
  if (!chipsWrap || !suggestWrap) return;

  chipsWrap.replaceChildren(...skipTypesList.map((ext) => {
    const chip = element("span", "ext-chip");
    chip.dataset.ext = ext;
    chip.append(element("span", "", `.${ext}`));
    const rm = element("button", "ext-chip-rm", "×");
    rm.type = "button";
    rm.setAttribute("aria-label", `Stop skipping .${ext} files`);
    rm.onclick = (event) => {
      event.stopPropagation();
      skipTypesList = skipTypesList.filter((item) => item !== ext);
      renderSkipTypesEditor();
      queueSaveSkipTypes();
    };
    chip.append(rm);
    return chip;
  }));

  const remaining = EXT_SUGGESTIONS.filter((ext) => !skipTypesList.includes(ext));
  suggestWrap.hidden = remaining.length === 0;
  suggestWrap.replaceChildren(
    element("span", "tag-suggestions-label", "Quick add:"),
    ...remaining.map((ext) => {
      const btn = element("button", "tag-suggest-btn", `+ .${ext}`);
      btn.type = "button";
      btn.onclick = () => {
        addSkipExtensions(ext);
        $("types").focus();
      };
      return btn;
    }),
  );
}

function pulseDuplicateChip(ext) {
  const chips = $("types-chips")?.querySelectorAll(".ext-chip") || [];
  const chip = [...chips].find((el) => el.dataset.ext === ext);
  if (!chip) return;
  chip.classList.remove("dup");
  void chip.offsetWidth;
  chip.classList.add("dup");
}

function addSkipExtensions(raw) {
  const items = normalizeExtensions(raw);
  if (!items.length) return false;
  let changed = false;
  for (const ext of items) {
    if (skipTypesList.includes(ext)) {
      pulseDuplicateChip(ext);
    } else {
      skipTypesList.push(ext);
      changed = true;
    }
  }
  if (changed) {
    renderSkipTypesEditor();
    queueSaveSkipTypes();
  }
  return changed;
}

function queueSaveSkipTypes() {
  typesDirty = true;
  if (!typesSaving) flushSkipTypes();
}

async function flushSkipTypes() {
  if (typesSaving) return;
  typesSaving = true;
  showTypesSaveStatus("Saving…", true);
  try {
    while (typesDirty) {
      typesDirty = false;
      const desired = [...skipTypesList];
      clearProblem();
      try {
        const saved = await invoke("set_skip_types", { types: desired.join(", ") });
        info.skipTypes = Array.isArray(saved) ? saved : desired;
        if (!typesDirty) {
          skipTypesList = [...info.skipTypes];
          renderSkipTypesEditor();
          showTypesSaveStatus("Saved", false);
        }
      } catch (error) {
        if (!typesDirty) {
          skipTypesList = [...(info.skipTypes || [])];
          renderSkipTypesEditor();
          showTypesSaveStatus("", false);
        }
        fail(error);
      }
    }
  } finally {
    typesSaving = false;
  }
}

function commitTypesInput() {
  const input = $("types");
  const raw = input.value.trim();
  if (!raw) return;
  input.value = "";
  addSkipExtensions(raw);
}

$("types-editor")?.addEventListener("click", (event) => {
  if (!event.target.closest("button")) $("types").focus();
});

$("types").addEventListener("keydown", (event) => {
  if (event.key === "Enter" || event.key === "," || event.key === "Tab") {
    if ($("types").value.trim()) {
      event.preventDefault();
      commitTypesInput();
    }
  } else if (event.key === "Backspace" && !$("types").value && skipTypesList.length) {
    event.preventDefault();
    skipTypesList.pop();
    renderSkipTypesEditor();
    queueSaveSkipTypes();
  }
});

$("types").addEventListener("input", () => {
  const val = $("types").value;
  if (/[,\s;]/.test(val)) {
    const parts = val.split(/[,\s;]+/);
    const trailing = parts.pop() || "";
    $("types").value = trailing;
    if (parts.length) addSkipExtensions(parts.join(","));
  }
});

$("types").addEventListener("blur", commitTypesInput);

// MARK: Serialized Schedule Hours

function queueHoursSave(explicitHours = null) {
  const prev = info.indexHours || { on: false, start: 60, end: 420 };
  const on = explicitHours ? Boolean(explicitHours.on) : $("hours").checked;
  const start = explicitHours ? explicitHours.start : minutes($("hours-start").value, prev.start ?? 60);
  const end = explicitHours ? explicitHours.end : minutes($("hours-end").value, prev.end ?? 420);

  $("hours").checked = on;
  $("times").hidden = !on;
  $("hours-start").value = clock(start);
  $("hours-end").value = clock(end);
  renderHoursHint(start, end);

  pendingHours = { on, start, end };
  hoursDirty = true;
  if (!hoursSaving) flushHoursSave();
}

async function flushHoursSave() {
  if (hoursSaving) return;
  hoursSaving = true;
  try {
    while (hoursDirty && pendingHours) {
      hoursDirty = false;
      const target = { ...pendingHours };
      const reqId = ++hoursReqSeq;
      const prev = { ...(info.indexHours || { on: false, start: 60, end: 420 }) };
      clearProblem();
      try {
        await invoke("set_index_hours", target);
        info.indexHours = target;
        if (reqId === hoursReqSeq && !hoursDirty) {
          $("hours-start").value = clock(target.start);
          $("hours-end").value = clock(target.end);
          renderHoursHint(target.start, target.end);
          renderScheduleStatusPill();
        }
      } catch (error) {
        if (reqId === hoursReqSeq && !hoursDirty) {
          info.indexHours = prev;
          $("hours").checked = Boolean(prev.on);
          $("times").hidden = !prev.on;
          $("hours-start").value = clock(prev.start);
          $("hours-end").value = clock(prev.end);
          renderHoursHint(prev.start, prev.end);
          renderScheduleStatusPill();
        }
        fail(error);
      }
    }
  } finally {
    hoursSaving = false;
  }
}

$("hours").addEventListener("change", () => queueHoursSave());
$("hours-start").addEventListener("change", () => queueHoursSave());
$("hours-end").addEventListener("change", () => queueHoursSave());
for (const btn of document.querySelectorAll("button[data-hours-preset]")) {
  btn.addEventListener("click", () => {
    const [s, e] = btn.dataset.hoursPreset.split(",").map(Number);
    if (Number.isFinite(s) && Number.isFinite(e)) {
      queueHoursSave({ on: true, start: s, end: e });
    }
  });
}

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
  const state = info.state || {};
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

  const codePillSlot = $("code-status-pill-slot");
  if (codePillSlot) {
    if (state.paused) {
      const cd = state.pausedUntil ? formatPausedUntil(state.pausedUntil) : "";
      codePillSlot.replaceChildren(makePill(cd ? `Paused · ${cd}` : "Paused", "warn", true));
    } else if (total.pending > 0) {
      codePillSlot.replaceChildren(makePill("Indexing", "ok", true));
    } else if (on) {
      codePillSlot.replaceChildren(makePill("Synced", "ok", true));
    } else {
      codePillSlot.replaceChildren();
    }
  }

  const codePauseWrap = $("code-pause-wrap");
  const codePauseBtn = $("code-pause");
  if (codePauseWrap) codePauseWrap.hidden = !on;
  if (codePauseBtn) {
    codePauseBtn.disabled = pauseInFlight;
    if (state.paused) {
      codePauseBtn.textContent = pauseInFlight ? "Resuming…" : "Resume";
      codePauseBtn.removeAttribute("aria-haspopup");
      $("code-pause-menu").hidden = true;
    } else {
      codePauseBtn.textContent = pauseInFlight ? "Pausing…" : "Pause ▾";
      codePauseBtn.setAttribute("aria-haspopup", "menu");
    }
  }

  const rows = $("code-rows");
  const savedFocus = focusTargetId || captureFocusId(rows);
  rows.replaceChildren();
  $("add-code").hidden = !on;
  if (!on) {
    rows.append(emptyListCard(
      "Code search is off. Choose the folders that hold your code to turn it on.",
      "Choose Code Folders…",
      () => { clearProblem(); invoke("choose_code_folders").catch(fail); },
    ));
  }
  for (const folder of code.folders) {
    const summary = (codeSummaries || []).find((item) => samePath(item.path, folder)) || null;
    rows.append(folderItem(folder, summary, true));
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
  $("code-off").hidden = !on || turningOffCode || !$("code-off-confirm").hidden;
}

$("add-code").onclick = () => { clearProblem(); invoke("choose_code_folders").catch(fail); };
$("code-editor").addEventListener("change", async () => {
  clearProblem();
  const previous = info.code?.editor || "default";
  const next = $("code-editor").value;
  $("code-editor").disabled = true;
  try {
    await invoke("set_code_editor", { editor: next });
    if (info.code) info.code.editor = next;
  } catch (error) {
    $("code-editor").value = previous;
    fail(error);
  } finally {
    $("code-editor").disabled = false;
  }
});
$("code-off").onclick = () => {
  if (turningOffCode) return;
  clearProblem();
  const size = info.storage?.codeBytes;
  $("code-off-text").textContent = "Turn off code search? Its index" + (size ? ` (${bytes(size)})` : "")
    + " is deleted, and turning it on again reads the code again.";
  $("code-off-confirm").hidden = false;
  $("code-off").hidden = true;
  $("code-off-cancel").focus();
};
$("code-off-cancel").onclick = () => {
  if (turningOffCode) return;
  $("code-off-confirm").hidden = true;
  renderCode();
  if (!$("code-off").hidden) $("code-off").focus();
};
$("code-off-go").onclick = async () => {
  if (turningOffCode) return;
  clearProblem();
  turningOffCode = true;
  $("code-off-go").disabled = true;
  $("code-off-cancel").disabled = true;
  $("code-off-go").textContent = "Turning Off…";
  try {
    await invoke("turn_off_code");
    $("code-off-confirm").hidden = true;
  } catch (error) {
    fail(error);
  } finally {
    turningOffCode = false;
    $("code-off-go").disabled = false;
    $("code-off-cancel").disabled = false;
    $("code-off-go").textContent = "Turn Off";
  }
  await refresh().catch(fail);
};

// MARK: Storage

let retryingStorageModel = false;

function renderStorage() {
  if (!initialized) return;
  const storage = info.storage || {}, model = (info.state || {}).model || {};
  const npuStageInfo = NPU_STAGES[model.stage];
  const npuStageText = npuStageInfo ? npuStageInfo.text : "Setting up Intel NPU…";
  const states = {
    ready: "Downloaded",
    checking: Number(model.total) > 0 ? "Verifying download…" : "Checking…",
    waiting: "Waiting for the network",
    failed: model.message ? `Stopped: ${model.message}` : "The download stopped",
    npu_setup: npuStageText,
  };
  const modelSize = storage.modelsBytes ? ` · ${bytes(storage.modelsBytes)}` : "";
  $("model-summary").textContent = `Google · Apache 2.0${modelSize}`;
  let dlPct = null;
  if (model.state === "downloading") {
    dlPct = model.total ? Math.max(0, Math.min(100, Math.floor((100 * model.bytes) / model.total))) : 0;
    $("model-status").textContent = `Downloading · ${dlPct}%`;
  } else {
    $("model-status").textContent = states[model.state] || "";
  }

  // Storage determinate download bar + 4-segment NPU setup track
  const progRow = $("storage-model-progress");
  const dlBar = $("storage-model-bar");
  const dlFill = $("storage-model-fill");
  const npuTrack = $("storage-npu-track");
  if (progRow && dlBar && dlFill && npuTrack) {
    const showDl = model.state === "downloading";
    const showNpu = model.state === "npu_setup" && Boolean(npuStageInfo);
    progRow.hidden = !(showDl || showNpu);
    dlBar.hidden = !showDl;
    npuTrack.hidden = !showNpu;
    if (showDl) {
      dlFill.style.width = `${dlPct}%`;
      dlBar.setAttribute("aria-valuenow", String(dlPct));
      dlBar.setAttribute("aria-valuetext", `Downloading model ${dlPct}%`);
    }
    if (showNpu) {
      npuTrack.setAttribute("aria-valuenow", String(npuStageInfo.step));
      npuTrack.setAttribute("aria-valuetext", npuStageInfo.text);
      npuTrack.querySelectorAll(".npu-stage-seg").forEach((seg, idx) => {
        const s = idx + 1;
        seg.className = "npu-stage-seg" + (s < npuStageInfo.step ? " done" : s === npuStageInfo.step ? " active" : "");
      });
    }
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
  renderBreakdownCards();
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

// MARK: F6 Visual Index Breakdown (Storage & Diagnostics)

async function loadBreakdown() {
  if (loadingBreakdown) return;
  loadingBreakdown = true;
  try {
    let data = null;
    try {
      data = await invoke("index_breakdown", { includeCode: true });
    } catch {
      try {
        data = await ask({ op: "breakdown", include_code: true });
      } catch {
        data = null;
      }
    }
    if (data && Array.isArray(data.kinds)) {
      breakdownData = data;
    } else if (!breakdownData && Array.isArray(diagDoctor?.index?.breakdown)) {
      breakdownData = {
        index_bytes: diagDoctor.index.bytes || info.storage?.indexBytes || 0,
        code_bytes: diagDoctor.code_index?.bytes || info.storage?.codeBytes || 0,
        total_files: diagDoctor.index.files || 0,
        total_vectors: diagDoctor.index.vectors || 0,
        kinds: diagDoctor.index.breakdown,
      };
    }
  } finally {
    loadingBreakdown = false;
  }
  renderBreakdownCards();
}

function syncBreakdownToggles() {
  for (const group of document.querySelectorAll("[data-breakdown-toggle]")) {
    for (const btn of group.querySelectorAll("button[data-metric]")) {
      const active = btn.dataset.metric === breakdownMetric;
      btn.classList.toggle("active", active);
      btn.setAttribute("aria-pressed", String(active));
    }
  }
}

for (const group of document.querySelectorAll("[data-breakdown-toggle]")) {
  group.addEventListener("click", (event) => {
    const btn = event.target.closest("button[data-metric]");
    if (!btn || btn.dataset.metric === breakdownMetric) return;
    breakdownMetric = btn.dataset.metric;
    syncBreakdownToggles();
    lastStorageBreakdownSig = "";
    lastDiagBreakdownSig = "";
    renderBreakdownCards();
  });
}

function breakdownValue(item, metric) {
  if (metric === "vectors") return Number(item.vectors) || 0;
  if (metric === "source_bytes") return Number(item.source_bytes ?? item.sourceBytes) || 0;
  return Number(item.files) || 0;
}

function formatBreakdownValue(val, metric) {
  if (metric === "source_bytes") return bytes(val);
  return val.toLocaleString();
}

function renderSingleBreakdown(container, cacheSetter, prevSig) {
  if (!container) return;
  if (hasSelectionInside(container)) return;
  const data = breakdownData || (Array.isArray(diagDoctor?.index?.breakdown) ? {
    index_bytes: diagDoctor.index.bytes || info.storage?.indexBytes || 0,
    code_bytes: diagDoctor.code_index?.bytes || info.storage?.codeBytes || 0,
    total_files: diagDoctor.index.files || 0,
    total_vectors: diagDoctor.index.vectors || 0,
    kinds: diagDoctor.index.breakdown,
  } : null);

  const sig = JSON.stringify({ m: breakdownMetric, d: data, l: loadingBreakdown });
  if (sig === prevSig) return;
  cacheSetter(sig);

  if (!data) {
    container.replaceChildren(element("div", "diag-empty", loadingBreakdown ? "Loading index breakdown…" : "Index breakdown will appear once files are indexed."));
    return;
  }

  const kinds = (data.kinds || [])
    .map((item) => ({ ...item, val: breakdownValue(item, breakdownMetric) }))
    .filter((item) => item.val > 0)
    .sort((a, b) => b.val - a.val);

  const total = kinds.reduce((sum, k) => sum + k.val, 0);
  if (!kinds.length || total <= 0) {
    container.replaceChildren(element("div", "diag-empty", "No indexed files to break down yet."));
    return;
  }

  const unitLabel = breakdownMetric === "vectors" ? "vectors" : breakdownMetric === "source_bytes" ? "source data" : "files";
  const head = element("div", "breakdown-head");
  head.append(
    element("span", "breakdown-total", `${formatBreakdownValue(total, breakdownMetric)} ${unitLabel}`),
    element("span", "breakdown-sub", `${(data.total_files || 0).toLocaleString()} files · ${fmtCompact(data.total_vectors || 0)} vectors`),
  );

  const bar = element("div", "breakdown-bar");
  bar.setAttribute("role", "img");
  bar.setAttribute("aria-label", `Index breakdown by ${unitLabel}: ` + kinds.map((k) => {
    const meta = KIND_META[k.kind] || { label: k.kind };
    const pct = Math.round((100 * k.val) / total);
    return `${meta.label} ${pct}%`;
  }).join(", "));

  const segMap = new Map();
  for (const item of kinds) {
    const meta = KIND_META[item.kind] || { label: item.kind, cls: "kind-other" };
    const pct = (100 * item.val) / total;
    const seg = element("div", `breakdown-seg ${meta.cls}`);
    seg.style.flex = `${item.val} 0 0%`;
    seg.dataset.kind = item.kind;
    seg.title = `${meta.label}: ${formatBreakdownValue(item.val, breakdownMetric)} (${pct >= 1 ? Math.round(pct) : "<1"}%)`;
    bar.append(seg);
    segMap.set(item.kind, seg);
  }

  const highlightKind = (kind) => {
    bar.classList.toggle("has-hover", Boolean(kind));
    for (const [k, seg] of segMap.entries()) {
      seg.classList.toggle("highlighted", k === kind);
    }
  };

  const legend = element("div", "breakdown-legend");
  for (const item of kinds) {
    const meta = KIND_META[item.kind] || { label: item.kind, cls: "kind-other" };
    const pct = (100 * item.val) / total;
    const pctText = pct >= 1 ? `${Math.round(pct)}%` : "<1%";
    const row = element("div", "breakdown-item");
    row.tabIndex = 0;
    row.append(
      element("span", `breakdown-swatch ${meta.cls}`),
      element("span", "breakdown-name", meta.label),
      element("span", "", `${formatBreakdownValue(item.val, breakdownMetric)} (${pctText})`),
    );
    row.addEventListener("mouseenter", () => highlightKind(item.kind));
    row.addEventListener("mouseleave", () => highlightKind(null));
    row.addEventListener("focus", () => highlightKind(item.kind));
    row.addEventListener("blur", () => highlightKind(null));
    legend.append(row);
  }

  const children = [head, bar, legend];
  const footParts = [];
  if (data.index_bytes) footParts.push(`Index DB: ${bytes(data.index_bytes)}`);
  if (data.code_bytes) footParts.push(`Code index: ${bytes(data.code_bytes)}`);
  if (data.storage?.reclaimable_bytes > 1024 * 1024) footParts.push(`Reclaimable: ${bytes(data.storage.reclaimable_bytes)}`);
  if (footParts.length) children.push(element("div", "breakdown-foot", footParts.join(" · ")));

  container.replaceChildren(...children);
}

function renderBreakdownCards() {
  syncBreakdownToggles();
  renderSingleBreakdown($("storage-breakdown"), (s) => { lastStorageBreakdownSig = s; }, lastStorageBreakdownSig);
  renderSingleBreakdown($("diag-breakdown"), (s) => { lastDiagBreakdownSig = s; }, lastDiagBreakdownSig);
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

function updateLiveMetaDisplay() {
  const feedback = $("diag-feedback");
  const reconnect = $("diag-reconnect-pill");
  const updated = $("diag-updated");
  const hasFeedback = Boolean(feedback.textContent);
  const reconnecting = metricsPollErrors > 0;
  if (reconnect) reconnect.hidden = !reconnecting || hasFeedback;
  if (updated) {
    updated.hidden = hasFeedback || reconnecting || !lastUpdatedAt;
    if (lastUpdatedAt) updated.textContent = `Live · ${fmtClockNow(lastUpdatedAt)}`;
  }
}

function showDiagFeedback(message, tone = "ok", persist = false) {
  clearFeedbackTimer();
  const el = $("diag-feedback");
  el.textContent = message || "";
  el.classList.toggle("error", tone === "error");
  updateLiveMetaDisplay();
  if (message && !persist) {
    feedbackTimer = setTimeout(() => {
      feedbackTimer = null;
      if (diagLive.speedChecking) {
        el.textContent = "Benchmark running…";
        el.classList.remove("error");
      } else {
        el.textContent = "";
        el.classList.remove("error");
      }
      updateLiveMetaDisplay();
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
    updateLiveMetaDisplay();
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
  if (Array.isArray(payload.checks)) {
    diagChecks = payload.checks;
  } else if (Array.isArray(payload.doctor?.checks)) {
    diagChecks = payload.doctor.checks;
  }
}

// Poll whenever Diagnostics tab is open and window is visible (3s focused, 6s blurred) — never freeze on blur!
function baseMetricsIntervalMs() {
  return document.hasFocus() ? 3000 : 6000;
}

function canPollMetrics() {
  return activeTab === "diagnostics" && !document.hidden;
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
  const base = baseMetricsIntervalMs();
  const delay = metricsPollErrors > 0 ? Math.min(30000, base * Math.pow(2, metricsPollErrors)) : base;
  metricsBackoffMs = delay;
  metricsTimer = setTimeout(pollMetricsOnce, delay);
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
  const seq = ++diagMetricsSeq;
  try {
    const snap = await invoke("metrics_snapshot");
    if (seq !== diagMetricsSeq || activeTab !== "diagnostics") return;
    mergeLivePayload(snap);
    metricsPollErrors = 0;
    metricsBackoffMs = baseMetricsIntervalMs();
    lastUpdatedAt = Date.now();
    renderDiagnosticsLive();
    pollActiveLogTail();
  } catch {
    if (seq !== diagMetricsSeq || activeTab !== "diagnostics") return;
    metricsPollErrors = Math.min(4, metricsPollErrors + 1);
    updateLiveMetaDisplay();
  } finally {
    loadingMetrics = false;
    scheduleMetricsPoll();
  }
}

document.addEventListener("visibilitychange", () => {
  if (canPollMetrics()) startMetricsPolling(true);
  else stopMetricsPolling();
});
window.addEventListener("blur", () => {
  if (canPollMetrics()) scheduleMetricsPoll();
});

async function loadDiagnostics(forceRefresh = false, opts = {}) {
  if (loadingDoctor) {
    if (forceRefresh) pendingDoctorRefresh = true;
    return;
  }
  loadingDoctor = true;
  const seq = ++diagDoctorSeq;
  const isHealthCheck = Boolean(opts.fromHealthCheck);
  $("diag-refresh").disabled = true;
  $("diag-retry-doctor").disabled = true;
  const hcBtn = $("diag-health-check");
  if (hcBtn) {
    hcBtn.disabled = true;
    if (isHealthCheck) hcBtn.textContent = "Checking…";
  }
  try {
    const res = await invoke("diagnostics_info", { refresh: Boolean(forceRefresh) });
    if (seq !== diagDoctorSeq) return;
    diagDoctorLoaded = true;
    diagDoctor = res?.doctor || {};
    mergeLivePayload(res);
    lastUpdatedAt = Date.now();
    metricsPollErrors = 0;
    if (activeTab === "diagnostics") {
      renderDiagnosticsFull();
      loadIssues();
      loadBreakdown();
      pollActiveLogTail();
      if (isHealthCheck) {
        const checks = resolvedHealthChecks();
        const errs = checks.filter((c) => c.status === "err" || c.status === "error").length;
        const warns = checks.filter((c) => c.status === "warn" || c.status === "warning").length;
        if (errs) showDiagFeedback(`Health check: ${errs} ${errs === 1 ? "issue" : "issues"} found`, "error");
        else if (warns) showDiagFeedback(`Health check: ${warns} ${warns === 1 ? "warning" : "warnings"}`, "ok");
        else showDiagFeedback(`Health check passed (${checks.length} checks)`, "ok");
      }
    }
  } catch (error) {
    if (seq !== diagDoctorSeq) return;
    diagDoctorLoaded = true;
    diagDoctor = { error: String(error) };
    if (activeTab === "diagnostics") {
      renderDiagnosticsFull();
      fail(error);
    }
  } finally {
    loadingDoctor = false;
    $("diag-refresh").disabled = false;
    $("diag-retry-doctor").disabled = false;
    if (hcBtn) {
      hcBtn.disabled = false;
      hcBtn.textContent = "Run Health Check";
    }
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
  lastKpiSig = "";
  lastLiveSig = "";
  lastSearchSig = "";
  lastErrorsSig = "";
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
  renderHealthChecks();
  renderBreakdownCards();
  renderBenchmark();
  renderRealWorldSpeeds();
  renderHealthCards();
  renderIssuesInspector();
  syncLogSelectorOptions();
  renderLogTail(forceLogScroll);
}

function renderDiagnosticsLive() {
  syncBenchmarkButton();
  updateLiveMetaDisplay();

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

// MARK: Structured Health Checks with Inline Remediation

function resolvedHealthChecks() {
  if (Array.isArray(diagChecks) && diagChecks.length) {
    return diagChecks.map((c) => ({
      id: c.id || c.label || "check",
      label: c.label || c.id || "Check",
      status: c.status === "error" ? "err" : c.status === "warning" ? "warn" : (c.status || "ok"),
      summary: c.summary || c.detail || "",
      action: c.action || c.fix || null,
    }));
  }
  const doctor = diagDoctor || {};
  if (doctor.error || !diagDoctorLoaded) return [];
  const status = diagLive.status || info.state || {};
  const gguf = doctor.models?.gguf || {};
  const npu = doctor.npu || {};
  const probe = npu.probe || {};
  const npuModels = doctor.models?.intel_npu || {};
  const idx = doctor.index || {};
  const perf = doctor.performance || {};
  const checks = [];

  const ggufOk = Boolean(gguf.complete || (gguf.total > 0 && gguf.present >= gguf.total));
  const npuModelsOk = !(npu.detected && probe.available)
    || Boolean(npuModels.complete || (npuModels.total > 0 && npuModels.present >= npuModels.total));
  const modelState = status.model?.state;
  const modelsOk = ggufOk && npuModelsOk && modelState !== "failed";
  checks.push({
    id: "models",
    label: "AI Models",
    status: modelState === "failed" ? "err" : modelsOk ? "ok" : "warn",
    summary: modelState === "failed"
      ? (status.model?.message || "Model download stopped.")
      : modelsOk ? "All required model files are present and verified." : "Some model files are missing or still downloading.",
    action: modelsOk ? null : "retry_model",
  });

  if (perf.doubtful || !perf.benchmark) {
    checks.push({
      id: "benchmark",
      label: "Hardware Benchmark",
      status: "warn",
      summary: perf.doubtful ? "Saved benchmark looks outdated or inconsistent — re-running is suggested." : "No per-device benchmark saved yet.",
      action: "rerun_speed",
    });
  } else {
    checks.push({
      id: "benchmark",
      label: "Hardware Benchmark",
      status: "ok",
      summary: `Active device: ${diagLive.activeDevice || doctor.active_device || perf.device || "auto"}.`,
      action: null,
    });
  }

  const failedCount = Math.max(Number(idx.failed) || 0, issuesData.failed.total || 0);
  checks.push({
    id: "index",
    label: "Index Integrity",
    status: idx.error ? "err" : failedCount > 0 ? "warn" : "ok",
    summary: idx.error
      ? String(idx.error)
      : failedCount > 0 ? `${failedCount.toLocaleString()} ${failedCount === 1 ? "file" : "files"} couldn't be read.` : "Index database is healthy.",
    action: idx.error ? "open_logs" : failedCount > 0 ? "retry_failed" : null,
  });

  if (status.lastError || status.hotkeyError) {
    checks.push({
      id: "runtime",
      label: "Runtime & Services",
      status: "err",
      summary: status.lastError || status.hotkeyError,
      action: "open_logs",
    });
  }
  return checks;
}

function checkActionMeta(action) {
  const map = {
    retry_model: {
      label: "Retry Model Download",
      run: async (btn) => {
        btn.disabled = true;
        btn.textContent = "Retrying…";
        try {
          await invoke("retry_model_download");
          showDiagFeedback("Model download restarted", "ok");
        } catch (error) {
          fail(error);
        } finally {
          btn.disabled = false;
          btn.textContent = "Retry Model Download";
        }
      },
    },
    restart_encoder: {
      label: "Restart Encoder",
      run: async (btn) => {
        btn.disabled = true;
        btn.textContent = "Restarting…";
        try {
          await invoke("restart_search_encoder");
          showDiagFeedback("Search encoder restarted", "ok");
          await loadDiagnostics(true, { silent: true });
        } catch (error) {
          fail(error);
        } finally {
          btn.disabled = false;
          btn.textContent = "Restart Encoder";
        }
      },
    },
    rerun_speed: {
      label: "Re-run Benchmark",
      run: () => triggerRerunBenchmark(),
    },
    retry_failed: {
      label: "Retry Failed Files",
      run: () => retryAllFailedFiles({ all: true }),
    },
    open_logs: {
      label: "Open Logs",
      run: () => { clearProblem(); invoke("open_logs_folder").catch(fail); },
    },
  };
  return map[action] || null;
}

function renderHealthChecks() {
  const section = $("diag-checks-section");
  const list = $("diag-checks");
  const pills = $("diag-checks-pills");
  if (!section || !list || !pills) return;

  const checks = resolvedHealthChecks();
  section.hidden = checks.length === 0;
  if (!checks.length) return;

  const errs = checks.filter((c) => c.status === "err").length;
  const warns = checks.filter((c) => c.status === "warn").length;
  if (errs > 0) pills.replaceChildren(makePill(`${errs} ${errs === 1 ? "issue" : "issues"}`, "err", true));
  else if (warns > 0) pills.replaceChildren(makePill(`${warns} ${warns === 1 ? "warning" : "warnings"}`, "warn", true));
  else pills.replaceChildren(makePill(`All ${checks.length} checks passed`, "ok", true));

  list.replaceChildren(...checks.map((c) => {
    const row = element("div", "check-row");
    const main = element("div", "check-main");
    const head = element("div", "check-head");
    const tone = c.status === "err" ? "err" : c.status === "warn" ? "warn" : "ok";
    const statusLabel = tone === "err" ? "Error" : tone === "warn" ? "Warning" : "OK";
    head.append(makePill(statusLabel, tone, true), element("span", "", c.label));
    main.append(head);
    if (c.summary) main.append(element("div", "check-summary", c.summary));
    row.append(main);
    const act = checkActionMeta(c.action);
    if (act) {
      const btn = element("button", "btn-compact", act.label);
      btn.type = "button";
      btn.onclick = () => act.run(btn);
      row.append(btn);
    }
    return row;
  }));
}

function fmtCompact(n) {
  const v = Number(n) || 0;
  if (v >= 1_000_000) return `${(v / 1_000_000).toFixed(1)}M`;
  if (v >= 10_000) return `${(v / 1_000).toFixed(1)}k`;
  return v.toLocaleString();
}

function renderKpiStrip({ doctorFailed, doctor, status, metrics, idx, npu }) {
  const container = $("diag-kpis");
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

  // Card 2: Index Health
  const hasLiveCounts = status.files != null || status.searchable != null;
  const searchable = hasLiveCounts ? (status.searchable || 0) : (idx.searchable || 0);
  const totalFiles = hasLiveCounts ? (status.files || 0) : (idx.files || 0);
  const pending = hasLiveCounts ? (status.pending || 0) : (idx.pending || 0);
  const vectors = idx.vectors;

  let idxVal = "—", idxSuffix = "", idxPillText = "Checking", idxPillTone = "muted", idxPillDot = false;
  let idxPct = null, idxSub = "No index database yet";
  if (doctorFailed && !hasLiveCounts) {
    idxVal = "Unavailable";
    idxPillText = "Error"; idxPillTone = "err"; idxPillDot = true;
    idxSub = "Doctor check failed";
  } else if (totalFiles > 0 || idx.exists) {
    idxVal = searchable.toLocaleString();
    idxSuffix = ` / ${totalFiles.toLocaleString()}`;
    idxPct = totalFiles > 0 ? Math.max(0, Math.min(100, Math.round((100 * searchable) / totalFiles))) : 100;
    if (status.paused) { idxPillText = "Paused"; idxPillTone = "warn"; idxPillDot = true; }
    else if (status.heldUntil) { idxPillText = `Held`; idxPillTone = "warn"; idxPillDot = true; }
    else if (status.activity === "indexing" || status.activity === "finishing") { idxPillText = "Indexing"; idxPillTone = "ok"; idxPillDot = true; }
    else if (status.activity === "failed") { idxPillText = "Stopped"; idxPillTone = "err"; idxPillDot = true; }
    else if (pending > 0) { idxPillText = `${fmtCompact(pending)} left`; idxPillTone = "warn"; }
    else { idxPillText = "Synced"; idxPillTone = "ok"; idxPillDot = true; }
    const subParts = [];
    if (pending > 0) subParts.push(`${pending.toLocaleString()} left`);
    if (vectors != null) subParts.push(`${fmtCompact(vectors)} vectors`);
    if (!subParts.length && idx.bytes) subParts.push(bytes(idx.bytes));
    idxSub = subParts.join(" · ") || "Up to date";
  } else {
    idxVal = "0 files";
    idxPillText = "Empty"; idxPillTone = "muted";
  }

  // Card 3: Live Throughput
  const indexing = metrics.indexing || {};
  const fpm = indexing.filesPerMinute || 0;
  const sessionFiles = indexing.sessionFiles || 0;
  const cur = indexing.current;
  const kindAvgs = Object.values(indexing.kindAverages || {});
  let tpVal = "Idle", tpPillText = "Idle", tpPillTone = "muted", tpPillDot = false;
  let tpSub = `${sessionFiles.toLocaleString()} ${sessionFiles === 1 ? "file" : "files"} this session`;
  if (fpm > 0) {
    tpVal = `${fpm.toFixed(1)} /min`;
    tpPillText = "Live"; tpPillTone = "ok"; tpPillDot = true;
    tpSub = cur ? `${cur.name} (${fmtElapsed(cur.elapsedSeconds)})` : `${sessionFiles.toLocaleString()} ${sessionFiles === 1 ? "file" : "files"} this session`;
  } else if (cur) {
    tpVal = fmtElapsed(cur.elapsedSeconds);
    tpPillText = "Reading"; tpPillTone = "ok"; tpPillDot = true;
    tpSub = `${cur.name} (${cur.kind})`;
  } else if (kindAvgs.length) {
    const totalSamples = kindAvgs.reduce((s, item) => s + (item.samples || 0), 0);
    const weightedMs = kindAvgs.reduce((s, item) => s + (item.avgMs || 0) * (item.samples || 0), 0);
    if (totalSamples > 0) {
      tpVal = `${fmtMs(weightedMs / totalSamples)} /file`;
      tpPillText = "Avg"; tpPillTone = "muted";
    }
  }

  // Card 4: Search Latency whenever sampleCount > 0, else Runtime/Encoder readiness (fixes dead-code bug #2!)
  const search = metrics.search || {};
  const enc = search.encoder || {};
  let c4Label, c4Val, c4PillText, c4PillTone, c4PillDot, c4Sub;
  if ((search.sampleCount || 0) > 0) {
    c4Label = "Search";
    c4Val = fmtMs(search.avgTotalMs);
    c4PillText = search.last?.meaning ? "Semantic" : "Keyword";
    c4PillTone = search.last?.meaning ? "ok" : "muted";
    c4PillDot = Boolean(search.last?.meaning);
    const totalQ = search.total || search.sampleCount;
    c4Sub = `p95 ${fmtMs(search.p95TotalMs)} · ${totalQ.toLocaleString()} ${totalQ === 1 ? "query" : "queries"}`;
  } else {
    const encTone = enc.state === "ready" ? "ok" : enc.error ? "err" : "muted";
    const encLabel = enc.state === "ready" ? "Ready" : enc.error ? "Error" : (enc.state || "Standby");
    const memText = !doctorFailed && doctor.memory_bytes ? `${bytes(doctor.memory_bytes)} RAM` : `Up ${fmtElapsed(metrics.uptimeSeconds || 0)}`;
    c4Label = "Runtime";
    c4Val = memText;
    c4PillText = encLabel;
    c4PillTone = encTone;
    c4PillDot = true;
    c4Sub = !doctorFailed && doctor.memory_bytes
      ? `Up ${fmtElapsed(metrics.uptimeSeconds || 0)} · Encoder ${encLabel.toLowerCase()}`
      : "No searches yet this session";
  }

  const sig = JSON.stringify([
    activeDev, devPillText, devPillTone, devSub,
    idxVal, idxSuffix, idxPillText, idxPillTone, idxPct, idxSub,
    tpVal, tpPillText, tpPillTone, tpSub,
    c4Label, c4Val, c4PillText, c4PillTone, c4Sub,
  ]);
  if (sig === lastKpiSig || hasSelectionInside(container)) return;
  lastKpiSig = sig;

  container.replaceChildren(
    kpiCard("Device", shortDev[activeDev] || activeDev, makePill(devPillText, devPillTone, true), devSub),
    kpiCard("Index", idxVal, makePill(idxPillText, idxPillTone, idxPillDot), idxSub, idxPct, idxSuffix),
    kpiCard("Throughput", tpVal, makePill(tpPillText, tpPillTone, tpPillDot), tpSub),
    kpiCard(c4Label, c4Val, makePill(c4PillText, c4PillTone, c4PillDot), c4Sub),
  );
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
    track.setAttribute("role", "progressbar");
    track.setAttribute("aria-valuemin", "0");
    track.setAttribute("aria-valuemax", "100");
    track.setAttribute("aria-valuenow", String(pct));
    track.setAttribute("aria-label", `${label} completion`);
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

// MARK: F6 Inline SVG Sparklines (Throughput & Search Latency)

function svgEl(tag, attrs = {}) {
  const el = document.createElementNS("http://www.w3.org/2000/svg", tag);
  for (const [k, v] of Object.entries(attrs)) el.setAttribute(k, String(v));
  return el;
}

function renderThroughputSparkline(container, history) {
  if (!container) return;
  const pts = Array.isArray(history) ? history.map((v) => Math.max(0, Number(v) || 0)) : [];
  const peak = pts.length ? Math.max(...pts) : 0;
  const latest = pts.length ? pts[pts.length - 1] : 0;

  const head = element("div", "spark-head");
  head.append(
    element("span", "", "Throughput trend (5 min)"),
    element("span", "", peak > 0 ? `Peak ${peak.toFixed(1)} /min` : "Idle"),
  );

  const W = 240, H = 48, padX = 4, padY = 5;
  const svg = svgEl("svg", {
    class: "spark-svg",
    viewBox: `0 0 ${W} ${H}`,
    role: "img",
    "aria-label": peak > 0
      ? `Indexing throughput over the last 5 minutes, peaking at ${peak.toFixed(1)} files per minute, currently ${latest.toFixed(1)} files per minute`
      : "Indexing throughput flat at 0 files per minute",
  });

  // Baseline
  svg.append(svgEl("line", {
    x1: padX, y1: H - padY, x2: W - padX, y2: H - padY,
    stroke: "var(--ui-line-strong)", "stroke-width": 1,
  }));

  if (pts.length >= 2 && peak > 0) {
    const maxY = Math.max(peak * 1.15, 1);
    const stepX = (W - padX * 2) / (pts.length - 1);
    const coords = pts.map((v, i) => {
      const x = padX + i * stepX;
      const y = H - padY - ((v / maxY) * (H - padY * 2));
      return [x, y];
    });
    const linePoints = coords.map(([x, y]) => `${x.toFixed(1)},${y.toFixed(1)}`).join(" ");
    const areaPoints = `${padX},${H - padY} ${linePoints} ${(W - padX).toFixed(1)},${H - padY}`;
    svg.append(svgEl("polygon", { points: areaPoints, fill: "var(--ui-ok-bg)" }));
    svg.append(svgEl("polyline", {
      points: linePoints,
      fill: "none",
      stroke: "var(--ui-moss)",
      "stroke-width": 1.75,
      "stroke-linejoin": "round",
      "stroke-linecap": "round",
    }));
    const [lx, ly] = coords[coords.length - 1];
    svg.append(svgEl("circle", { cx: lx.toFixed(1), cy: ly.toFixed(1), r: 3, fill: "var(--ui-moss)" }));
  }

  const foot = element("div", "spark-foot");
  foot.append(element("span", "", "5m ago"), element("span", "", "Now"));
  container.replaceChildren(head, svg, foot);
}

function renderLatencySparkline(container, history, p95Ms) {
  if (!container) return;
  const pts = Array.isArray(history) ? history : [];
  const totals = pts.map((p) => Math.max(0, Number(p.totalMs ?? p.wallMs) || 0));
  const maxVal = Math.max(...totals, Number(p95Ms) || 0, 1);

  const head = element("div", "spark-head");
  head.append(
    element("span", "", `Recent queries (${pts.length})`),
    element("span", "", p95Ms != null && pts.length ? `p95 ${fmtMs(p95Ms)}` : "No queries yet"),
  );

  const W = 240, H = 50, padX = 6, padY = 6;
  const svg = svgEl("svg", {
    class: "spark-svg",
    viewBox: `0 0 ${W} ${H}`,
    role: "img",
    "aria-label": pts.length
      ? `Search latency across the last ${pts.length} queries, p95 ${fmtMs(p95Ms)}`
      : "No search queries recorded yet this session",
  });

  svg.append(svgEl("line", {
    x1: padX, y1: H - padY, x2: W - padX, y2: H - padY,
    stroke: "var(--ui-line-strong)", "stroke-width": 1,
  }));

  if (pts.length > 0) {
    const scaleMax = maxVal * 1.18;
    const toY = (v) => H - padY - ((v / scaleMax) * (H - padY * 2));

    // Dashed p95 reference line
    if (p95Ms != null && Number(p95Ms) > 0) {
      const py = toY(Number(p95Ms));
      svg.append(svgEl("line", {
        x1: padX, y1: py.toFixed(1), x2: W - padX, y2: py.toFixed(1),
        stroke: "var(--ui-ember)", "stroke-width": 1, "stroke-dasharray": "3 3", opacity: 0.75,
      }));
    }

    const coords = pts.map((p, i) => {
      const val = Math.max(0, Number(p.totalMs ?? p.wallMs) || 0);
      const x = pts.length === 1 ? W / 2 : padX + (i * (W - padX * 2)) / (pts.length - 1);
      const y = toY(val);
      return { x, y, val, embedMs: p.embedMs, meaning: Boolean(p.meaning) };
    });

    if (coords.length >= 2) {
      svg.append(svgEl("polyline", {
        points: coords.map((c) => `${c.x.toFixed(1)},${c.y.toFixed(1)}`).join(" "),
        fill: "none",
        stroke: "var(--ui-line-strong)",
        "stroke-width": 1.2,
      }));
    }

    for (const c of coords) {
      const dot = svgEl("circle", {
        cx: c.x.toFixed(1),
        cy: c.y.toFixed(1),
        r: 3.1,
        fill: c.meaning ? "var(--ui-ember)" : "var(--ui-tertiary)",
      });
      const title = svgEl("title");
      title.textContent = `${fmtMs(c.val)}${c.embedMs != null ? ` (embed ${fmtMs(c.embedMs)})` : ""} · ${c.meaning ? "Semantic" : "Keyword"}`;
      dot.append(title);
      svg.append(dot);
    }
  }

  const foot = element("div", "spark-foot");
  const legend = element("span", "spark-legend");
  const sem = element("span", "spark-legend-item");
  sem.append(element("span", "spark-dot semantic"), document.createTextNode("Semantic"));
  const kw = element("span", "spark-legend-item");
  kw.append(element("span", "spark-dot keyword"), document.createTextNode("Keyword"));
  legend.append(sem, kw);
  foot.append(legend, element("span", "", "-- p95"));
  container.replaceChildren(head, svg, foot);
}

function renderLiveActivity({ status, metrics }) {
  const pills = $("diag-live-pills");
  const container = $("diag-live");
  const sparkBox = $("diag-throughput-spark");
  const uptimeText = metrics.uptimeSeconds != null ? `Live · ${fmtElapsed(metrics.uptimeSeconds)}` : "Live · session";

  const indexing = metrics.indexing || {};
  const cur = indexing.current;
  const fpm = indexing.filesPerMinute || 0;
  const sessionFiles = indexing.sessionFiles || 0;
  const sessionFailed = indexing.sessionFailed || 0;
  const curText = cur ? `${cur.name} (${cur.kind}, ${fmtElapsed(cur.elapsedSeconds)})` : (status.line || "Idle");

  const sig = JSON.stringify({
    uptimeText, curText, fpm, sessionFiles, sessionFailed,
    kindAverages: indexing.kindAverages || null,
    helpers: diagLive.helpers || null,
    history: indexing.throughputHistory || null,
  });
  if (sig === lastLiveSig || hasSelectionInside(container)) return;
  lastLiveSig = sig;

  pills.replaceChildren(makePill(uptimeText, "ok", true));

  const rows = [
    factRow("Current activity", curText),
    factRow("Throughput (5 min)", fpm > 0
      ? `${fpm.toFixed(1)} files/min · ${sessionFiles.toLocaleString()} ${sessionFiles === 1 ? "file" : "files"}`
      : `${sessionFiles.toLocaleString()} ${sessionFiles === 1 ? "file" : "files"} this session`),
  ];

  if (sessionFailed > 0) {
    rows.push(factRow("Session failed", `${sessionFailed.toLocaleString()} ${sessionFailed === 1 ? "file" : "files"}`));
  }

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

  container.replaceChildren(...rows);
  renderThroughputSparkline(sparkBox, indexing.throughputHistory);
}

function renderSearchLatency({ metrics }) {
  const container = $("diag-search");
  const sparkBox = $("diag-latency-spark");
  const search = metrics.search || {};
  const last = search.last;
  const enc = search.encoder || {};

  const sig = JSON.stringify({
    last, enc,
    sampleCount: search.sampleCount,
    total: search.total,
    avgTotalMs: search.avgTotalMs,
    p95TotalMs: search.p95TotalMs,
    avgWallMs: search.avgWallMs,
    avgEmbedMs: search.avgEmbedMs,
    p95EmbedMs: search.p95EmbedMs,
    latencyHistory: search.latencyHistory || null,
  });
  if (sig === lastSearchSig || hasSelectionInside(container)) return;
  lastSearchSig = sig;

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

  const rows = [
    factRow("Last search", lastNode),
    factRow("Avg / p95 total", search.sampleCount
      ? `${fmtMs(search.avgTotalMs)} / ${fmtMs(search.p95TotalMs)} (${(search.total || search.sampleCount).toLocaleString()} ${(search.total || search.sampleCount) === 1 ? "query" : "queries"})`
      : "—"),
    factRow("Avg / p95 embed", search.avgEmbedMs != null ? `${fmtMs(search.avgEmbedMs)} / ${fmtMs(search.p95EmbedMs)}` : "—"),
  ];
  if (search.avgWallMs != null && search.sampleCount) {
    rows.push(factRow("Avg wall time", fmtMs(search.avgWallMs)));
  }
  rows.push(factRow("Query encoder", encText));

  container.replaceChildren(...rows);
  renderLatencySparkline(sparkBox, search.latencyHistory, search.p95TotalMs);
}

function renderBenchmark() {
  const doctor = diagDoctor || {};
  const benchBox = $("diag-benchmark");
  const pillsEl = $("diag-bench-pills");
  pillsEl.replaceChildren(makePill("Lower is faster", "muted"), makePill("Saved · on disk", "muted"));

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

  // Speedup callout comparing active/measured device against CPU (only claims "is active" if compareKey === activeDev!)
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
      const verb = compareKey === activeDev ? "is active" : "measured";
      callout.append(document.createTextNode(`${compareLabel} ${verb} — ${gains.join(" and ")} than CPU.`));
      children.push(callout);
    }
  }

  const wrap = element("div", "bench-wrap");
  const table = document.createElement("table");
  table.className = "bench-table";
  table.setAttribute("aria-label", "Hardware benchmark latencies by device (lower is faster)");
  const thead = document.createElement("thead");
  const headRow = document.createElement("tr");
  for (const title of ["Device", ...cols.map((c) => c.label), "Load"]) {
    const th = element("th", "", title);
    th.scope = "col";
    headRow.append(th);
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
    const pct = Math.max(0, Math.min(100, progress.pct));
    const bar = element("div", "health-progress");
    bar.setAttribute("role", "progressbar");
    bar.setAttribute("aria-valuemin", "0");
    bar.setAttribute("aria-valuemax", "100");
    bar.setAttribute("aria-valuenow", String(pct));
    bar.setAttribute("aria-label", `${title} progress`);
    const fill = element("div", "health-progress-fill" + (progress.warn ? " warn" : ""));
    fill.style.width = `${pct}%`;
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
  if (doctor.disk_free_bytes) pillsEl.append(makePill(`${bytes(doctor.disk_free_bytes)} free`, "muted"));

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
    npuDetail = npu.access_error || probe.error || "OpenVINO probe reported NPU unavailable.";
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
  const list = $("diag-errors-list");
  section.hidden = errs.length === 0;
  if (!errs.length) return;

  const sig = JSON.stringify(errs);
  if (sig === lastErrorsSig || hasSelectionInside(list)) return;
  lastErrorsSig = sig;

  const prevScroll = list.scrollTop;
  const summary = $("diag-errors-summary");
  summary.replaceChildren(
    element("span", "", `Recent Errors (${errs.length})`),
    makePill("Session log", "err", true),
  );
  list.replaceChildren(...errs.map((err) => {
    const item = element("div", "diag-err-item");
    item.append(
      element("span", "diag-err-clock", err.clock || "--:--"),
      makePill(err.source || "app", "muted"),
      element("span", "diag-err-msg", err.message || ""),
    );
    return item;
  }));
  list.scrollTop = prevScroll;
}

// MARK: F5 Live Failed & Skipped Files Inspector + 1-Click Retry

function openFailedFilesForFolder(folder) {
  issuesTab = "failed";
  issuesRoot = folder;
  issuesQuery = "";
  issuesReasonFilter = null;
  if ($("diag-issues-filter")) $("diag-issues-filter").value = "";
  showTab("diagnostics");
  loadIssues();
  requestAnimationFrame(() => {
    $("diag-failed-section")?.scrollIntoView({ behavior: "smooth", block: "start" });
  });
}

async function loadIssues() {
  const seq = ++issuesSeq;
  loadingIssues = true;
  const rootParam = issuesRoot ? shown(issuesRoot) : null;
  const reqBase = { code: false, limit: 100, offset: 0 };
  if (rootParam) reqBase.root = rootParam;

  const [failedRes, skippedRes] = await Promise.allSettled([
    ask({ op: "failed_files", ...reqBase }),
    ask({ op: "skipped_files", ...reqBase }),
  ]);
  if (seq !== issuesSeq) return;
  loadingIssues = false;

  if (failedRes.status === "fulfilled" && failedRes.value && Array.isArray(failedRes.value.files)) {
    issuesData.failed = {
      total: Number(failedRes.value.total) || failedRes.value.files.length,
      by_reason: failedRes.value.by_reason || {},
      files: failedRes.value.files,
      fallback: false,
    };
  } else {
    // Graceful fallback to doctor snapshot when search-service is unavailable
    const doctor = diagDoctor || {};
    const docFailed = !doctor.error ? (doctor.index?.failed_files || []) : [];
    const docTotal = !doctor.error ? (Number(doctor.index?.failed) || docFailed.length) : 0;
    issuesData.failed = {
      total: docTotal,
      by_reason: {},
      files: docFailed,
      fallback: true,
    };
  }

  if (skippedRes.status === "fulfilled" && skippedRes.value && Array.isArray(skippedRes.value.files)) {
    issuesData.skipped = {
      total: Number(skippedRes.value.total) || skippedRes.value.files.length,
      by_reason: skippedRes.value.by_reason || {},
      files: skippedRes.value.files,
      fallback: false,
    };
  } else {
    const doctor = diagDoctor || {};
    const docSkipped = !doctor.error ? (Number(doctor.index?.skipped) || 0) : 0;
    issuesData.skipped = {
      total: docSkipped,
      by_reason: {},
      files: [],
      fallback: true,
    };
  }

  renderIssuesInspector();
  renderHealthChecks();
}

async function retrySingleFile(path) {
  if (!path || retryingFilePaths.has(path)) return;
  clearProblem();
  retryingFilePaths.add(path);
  renderIssuesInspector();
  try {
    const res = await invoke("retry_failed_files", { paths: [path], code: false });
    const count = Number(res?.requeued) || 0;
    showDiagFeedback(count ? `Requeued ${nameOf(path)}` : `Queued retry for ${nameOf(path)}`, "ok");
    await loadIssues();
    loadSummaries().catch(() => {});
  } catch (error) {
    fail(error);
  } finally {
    retryingFilePaths.delete(path);
    renderIssuesInspector();
  }
}

function pathInsideRoot(path, root) {
  if (!path || !root) return false;
  const p = pathKey(path);
  const r = pathKey(root);
  return p === r || p.startsWith(r.endsWith("/") ? r : r + "/");
}

async function retryAllFailedFiles({ all = false } = {}) {
  if (retryingAllFailed) return;
  clearProblem();
  retryingAllFailed = true;
  renderIssuesInspector();
  try {
    const args = { code: false };
    if (!all && issuesRoot) {
      const scopedPaths = (issuesData.failed.files || [])
        .map((f) => f.path)
        .filter((p) => pathInsideRoot(p, issuesRoot));
      if (!scopedPaths.length) {
        showDiagFeedback("No failed files in this folder to requeue", "ok");
        return;
      }
      args.paths = scopedPaths;
    }
    const res = await invoke("retry_failed_files", args);
    const n = Number(res?.requeued) || 0;
    showDiagFeedback(n > 0 ? `Requeued ${n.toLocaleString()} failed ${n === 1 ? "file" : "files"}` : "No failed files to requeue", "ok");
    await loadIssues();
    loadSummaries().catch(() => {});
    loadDiagnostics(true);
  } catch (error) {
    fail(error);
  } finally {
    retryingAllFailed = false;
    renderIssuesInspector();
  }
}

function renderIssuesInspector() {
  const failedTabBtn = $("issues-tab-failed");
  const skippedTabBtn = $("issues-tab-skipped");
  const pillsSlot = $("diag-failed-pills");
  const retryAllBtn = $("diag-retry-all-failed");
  const toolbar = $("diag-issues-toolbar");
  const rootChip = $("diag-issues-root-chip");
  const rootLabel = $("diag-issues-root-label");
  const reasonsBar = $("diag-issues-reasons");
  const list = $("diag-failed");
  if (!list) return;

  const failedTotal = issuesData.failed.total || 0;
  const skippedTotal = issuesData.skipped.total || 0;
  if (failedTabBtn) {
    failedTabBtn.textContent = `Failed (${failedTotal.toLocaleString()})`;
    failedTabBtn.classList.toggle("active", issuesTab === "failed");
    failedTabBtn.setAttribute("aria-pressed", String(issuesTab === "failed"));
  }
  if (skippedTabBtn) {
    skippedTabBtn.textContent = `Skipped (${skippedTotal.toLocaleString()})`;
    skippedTabBtn.classList.toggle("active", issuesTab === "skipped");
    skippedTabBtn.setAttribute("aria-pressed", String(issuesTab === "skipped"));
  }

  const bucket = issuesTab === "skipped" ? issuesData.skipped : issuesData.failed;
  const rawFiles = bucket.files || [];
  const total = bucket.total || 0;

  if (retryAllBtn) {
    retryAllBtn.hidden = issuesTab !== "failed" || failedTotal === 0;
    retryAllBtn.disabled = retryingAllFailed;
    retryAllBtn.textContent = retryingAllFailed ? "Retrying…" : (issuesRoot ? "Retry Folder Failed" : "Retry All Failed");
  }

  if (rootChip && rootLabel) {
    rootChip.hidden = !issuesRoot;
    if (issuesRoot) {
      rootLabel.textContent = `Folder: ${nameOf(issuesRoot)}`;
      rootChip.title = shown(issuesRoot);
    }
  }

  const showToolbar = Boolean(issuesRoot) || total > 5 || Boolean(issuesQuery);
  if (toolbar) toolbar.hidden = !showToolbar;

  // Reason summary chips (clickable filter)
  const reasonEntries = Object.entries(bucket.by_reason || {}).sort((a, b) => b[1] - a[1]);
  if (reasonsBar) {
    reasonsBar.hidden = reasonEntries.length === 0;
    if (reasonEntries.length) {
      reasonsBar.replaceChildren(...reasonEntries.map(([reason, count]) => {
        const active = issuesReasonFilter === reason;
        const btn = element("button", "btn-chip" + (active ? " active" : ""), `${reason} (${count.toLocaleString()})`);
        btn.type = "button";
        btn.setAttribute("aria-pressed", String(active));
        btn.onclick = () => {
          issuesReasonFilter = active ? null : reason;
          renderIssuesInspector();
        };
        return btn;
      }));
    }
  }

  // Client-side filter by text + reason + folder (when in fallback mode without server root filter)
  const q = issuesQuery.trim().toLowerCase();
  const filtered = rawFiles.filter((item) => {
    if (issuesRoot && bucket.fallback && (!item.path || !pathInsideRoot(item.path, issuesRoot))) {
      return false;
    }
    if (issuesReasonFilter && (item.detail || "unreadable") !== issuesReasonFilter) return false;
    if (q) {
      const hay = `${item.name || ""} ${item.path || ""} ${item.detail || ""} ${item.kind || ""}`.toLowerCase();
      if (!hay.includes(q)) return false;
    }
    return true;
  });

  if (pillsSlot) {
    if (total === 0) {
      pillsSlot.replaceChildren(makePill("None", "ok"));
    } else if (rawFiles.length < total) {
      pillsSlot.replaceChildren(makePill(`Showing ${filtered.length} of ${total.toLocaleString()}`, issuesTab === "failed" ? "warn" : "muted"));
    } else if (filtered.length !== rawFiles.length) {
      pillsSlot.replaceChildren(makePill(`${filtered.length} matching of ${total.toLocaleString()}`, "muted"));
    } else {
      pillsSlot.replaceChildren(makePill(`${total.toLocaleString()} ${total === 1 ? "file" : "files"}`, issuesTab === "failed" ? "warn" : "muted"));
    }
  }

  if (loadingIssues && !rawFiles.length) {
    list.replaceChildren(element("div", "empty", "Loading file issues…"));
    return;
  }

  if (!filtered.length) {
    const emptyMsg = total === 0
      ? (issuesTab === "failed" ? "No unreadable files — everything indexed cleanly." : "No skipped files recorded.")
      : (bucket.fallback && issuesTab === "skipped"
        ? `${total.toLocaleString()} skipped ${total === 1 ? "file" : "files"} in index (start search service to inspect individual paths).`
        : "No files match the current filter.");
    list.replaceChildren(element("div", "empty", emptyMsg));
    return;
  }

  const rows = filtered.map((item) => {
    const row = element("div", "issue-row");
    const main = element("div", "issue-main");
    const title = element("div", "issue-title");
    title.append(element("span", "", item.name || (item.path ? nameOf(item.path) : "Unknown file")));
    if (item.kind) title.append(makePill(item.kind, "muted"));
    if (item.size > 0) title.append(makePill(bytes(item.size), "muted"));
    main.append(title);

    if (item.path) {
      const pEl = element("div", "issue-path", shown(item.path));
      pEl.title = shown(item.path);
      main.append(pEl);
    }
    const reasonText = item.detail || (issuesTab === "failed" ? "unreadable" : "skipped");
    main.append(element("div", "issue-reason" + (issuesTab === "skipped" ? " skipped" : ""), reasonText));

    const actions = element("div", "issue-actions");
    if (item.path) {
      const revealBtn = element("button", "btn-compact", "Reveal");
      revealBtn.type = "button";
      revealBtn.title = isWindows ? "Show in Explorer" : "Show in Files";
      revealBtn.onclick = () => { clearProblem(); invoke("reveal", { path: item.path }).catch(fail); };
      actions.append(revealBtn);
    }
    if (issuesTab === "failed" && item.path) {
      const busy = retryingFilePaths.has(item.path) || retryingAllFailed;
      const retryBtn = element("button", "btn-compact", busy ? "Retrying…" : "Retry");
      retryBtn.type = "button";
      retryBtn.disabled = busy;
      retryBtn.onclick = () => retrySingleFile(item.path);
      actions.append(retryBtn);
    }
    row.append(main, actions);
    return row;
  });
  list.replaceChildren(...rows);
}

for (const btn of document.querySelectorAll("button[data-issues-tab]")) {
  btn.addEventListener("click", () => {
    const tab = btn.dataset.issuesTab;
    if (tab === issuesTab) return;
    issuesTab = tab;
    issuesReasonFilter = null;
    renderIssuesInspector();
  });
}

$("diag-issues-filter")?.addEventListener("input", () => {
  issuesQuery = $("diag-issues-filter").value;
  renderIssuesInspector();
});

$("diag-issues-root-clear")?.addEventListener("click", () => {
  issuesRoot = null;
  loadIssues();
});

$("diag-retry-all-failed")?.addEventListener("click", () => retryAllFailedFiles({ all: false }));

// MARK: Upgraded Live-Tailing Log Viewer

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
  if (!node) return false;
  const sel = window.getSelection();
  if (!sel || sel.isCollapsed || !sel.rangeCount) return false;
  return node.contains(sel.anchorNode) || node.contains(sel.focusNode);
}

function classifyLogLine(line) {
  if (/\b(error|err|fatal|panic|failed|exception|traceback|crash)\b|⚠/i.test(line)) return "error";
  if (/\b(warn|warning|retry|retrying|timeout|fallback|slow|throttl)\b/i.test(line)) return "warn";
  return "info";
}

function filterLogLines(lines) {
  const q = logSearchQuery.trim().toLowerCase();
  const out = [];
  for (const line of lines) {
    const level = classifyLogLine(line);
    if (logLevelFilter === "error" && level !== "error") continue;
    if (logLevelFilter === "warn" && level === "info") continue;
    if (q && !line.toLowerCase().includes(q)) continue;
    out.push({ line, level });
  }
  return out;
}

async function pollActiveLogTail(forceScroll = false) {
  const name = $("diag-log-select")?.value;
  if (!name) return;
  const seq = ++logPollSeq;
  try {
    const entry = await invoke("read_log_tail", { name, lines: 150, redact: false });
    if (seq !== logPollSeq || activeTab !== "diagnostics") return;
    if (entry && typeof entry === "object") {
      diagLive.logs = { ...(diagLive.logs || {}), [name]: entry };
      renderLogTail(forceScroll);
    }
  } catch {
    // Keep existing doctor/cached log tail if command isn't available yet
  }
}

function scrollLogToBottom(el) {
  logProgrammaticScroll = true;
  el.scrollTop = el.scrollHeight;
  requestAnimationFrame(() => {
    logProgrammaticScroll = false;
  });
}

function renderLogTail(force = false) {
  const selected = $("diag-log-select").value;
  const logs = diagLive.logs || diagDoctor?.logs || {};
  const entry = logs[selected];
  const el = $("diag-log-tail");
  const meta = $("diag-log-meta");
  const copyBtn = $("diag-copy-log");

  let rawLines = [];
  let emptyText = "";
  let isEmpty = false;
  if (diagDoctor?.error && !entry) {
    emptyText = `(Unable to read ${selected}: diagnostic check failed)`;
    isEmpty = true;
    meta.textContent = "Unavailable";
  } else if (!entry || !entry.exists || !(entry.tail || []).length) {
    emptyText = `(${selected} is empty or not created yet)`;
    isEmpty = true;
    meta.textContent = entry?.exists ? `0 lines · ${bytes(entry.bytes || 0)}` : "Not created yet";
  } else {
    rawLines = entry.tail;
  }

  const filtered = isEmpty ? [] : filterLogLines(rawLines);
  if (!isEmpty) {
    const totalCount = rawLines.length;
    const matchCount = filtered.length;
    const suffix = (logLevelFilter !== "all" || logSearchQuery.trim())
      ? `${matchCount} matching of ${totalCount} ${totalCount === 1 ? "line" : "lines"}`
      : `${totalCount} ${totalCount === 1 ? "line" : "lines"}`;
    meta.textContent = `${suffix} · ${bytes(entry.bytes || 0)}`;
    if (!matchCount) {
      emptyText = "(No log lines match the current filter)";
      isEmpty = true;
    }
  }

  if (copyBtn) copyBtn.disabled = isEmpty;

  const renderSig = JSON.stringify({ selected, logLevelFilter, logSearchQuery, isEmpty, emptyText, filtered });
  const keyChanged = selected !== lastLogKey;
  const changed = renderSig !== lastLogRenderSig;
  const autoScroll = $("diag-log-autoscroll").checked;
  const visible = el.clientHeight > 0;

  if (!keyChanged && !changed) {
    if (visible && autoScroll && (force || logNeedsScrollSync)) {
      scrollLogToBottom(el);
      logNeedsScrollSync = false;
    }
    return;
  }

  // Never wipe an active text selection inside the same log file during a background update.
  if (!force && !keyChanged && hasSelectionInside(el)) return;

  const wasNearBottom = !visible || (el.scrollHeight - el.scrollTop - el.clientHeight) <= 28;
  const prevTop = el.scrollTop;

  lastLogKey = selected;
  lastLogRenderSig = renderSig;
  el.classList.toggle("empty", isEmpty);

  if (isEmpty) {
    el.textContent = emptyText;
  } else {
    const frag = document.createDocumentFragment();
    for (const { line, level } of filtered) {
      frag.append(element("div", `log-line log-${level}`, line));
    }
    el.replaceChildren(frag);
  }

  if (!visible) {
    logNeedsScrollSync = autoScroll;
  } else if (autoScroll && (keyChanged || wasNearBottom || force || logNeedsScrollSync)) {
    scrollLogToBottom(el);
    logNeedsScrollSync = false;
  } else {
    logProgrammaticScroll = true;
    el.scrollTop = prevTop;
    requestAnimationFrame(() => { logProgrammaticScroll = false; });
  }
}

$("diag-log-select").addEventListener("change", () => {
  renderLogTail(true);
  pollActiveLogTail(true);
});

$("diag-log-levels")?.addEventListener("click", (event) => {
  const btn = event.target.closest("button[data-log-level]");
  if (!btn || btn.dataset.logLevel === logLevelFilter) return;
  logLevelFilter = btn.dataset.logLevel;
  for (const b of $("diag-log-levels").querySelectorAll("button[data-log-level]")) {
    const active = b.dataset.logLevel === logLevelFilter;
    b.classList.toggle("active", active);
    b.setAttribute("aria-pressed", String(active));
  }
  renderLogTail(true);
});

$("diag-log-search")?.addEventListener("input", () => {
  logSearchQuery = $("diag-log-search").value;
  renderLogTail(true);
});

$("diag-log-autoscroll").addEventListener("change", () => {
  if ($("diag-log-autoscroll").checked) {
    const el = $("diag-log-tail");
    scrollLogToBottom(el);
    logNeedsScrollSync = false;
  }
});

$("diag-log-tail").addEventListener("scroll", () => {
  if (logProgrammaticScroll) return;
  const el = $("diag-log-tail");
  if (el.clientHeight === 0 || el.scrollHeight <= el.clientHeight + 2) return;
  const atBottom = (el.scrollHeight - el.scrollTop - el.clientHeight) <= 32;
  const box = $("diag-log-autoscroll");
  if (!atBottom && box.checked) box.checked = false;
  else if (atBottom && !box.checked) box.checked = true;
});

$("diag-copy-log").onclick = async () => {
  const btn = $("diag-copy-log");
  if (btn.disabled) return;
  clearProblem();
  const selected = $("diag-log-select").value;
  btn.disabled = true;
  try {
    let lines = null;
    try {
      const redacted = await invoke("read_log_tail", { name: selected, lines: 150, redact: true });
      if (redacted && Array.isArray(redacted.tail)) lines = redacted.tail;
    } catch {
      // Fallback to local redaction if backend command unavailable
    }
    if (!lines) {
      const logs = diagLive.logs || diagDoctor?.logs || {};
      const entry = logs[selected];
      lines = (entry?.tail || []).map(redactPathsLocal);
    }
    const filtered = filterLogLines(lines).map((item) => item.line);
    if (!filtered.length) return;
    await copyTextNative(filtered.join("\n"));
    showDiagFeedback("Redacted log copied!", "ok");
  } catch (error) {
    fail(error);
  } finally {
    renderLogTail(false);
  }
};

// MARK: Diagnostics Toolbar Actions

$("diag-health-check")?.addEventListener("click", () => {
  clearProblem();
  loadDiagnostics(true, { fromHealthCheck: true });
  pollMetricsOnce();
});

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
  const includeLogs = Boolean($("diag-include-logs")?.checked ?? true);
  $("diag-copy").disabled = true;
  try {
    await invoke("copy_diagnostics", { includeLogs, refresh: false });
    showDiagFeedback("Diagnostics copied!", "ok");
  } catch (error) {
    fail(error);
  } finally {
    $("diag-copy").disabled = false;
  }
};

$("diag-export")?.addEventListener("click", async () => {
  clearProblem();
  const includeLogs = Boolean($("diag-include-logs")?.checked ?? true);
  const btn = $("diag-export");
  btn.disabled = true;
  try {
    const savedPath = await invoke("export_diagnostics", { includeLogs });
    if (savedPath) showDiagFeedback(`Saved to ${nameOf(savedPath)}`, "ok");
  } catch (error) {
    fail(error);
  } finally {
    btn.disabled = false;
  }
});

async function triggerRerunBenchmark() {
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
}

$("diag-rerun-speed").onclick = triggerRerunBenchmark;

// MARK: Keyboard Shortcuts & Lifecycle Cleanup

document.addEventListener("keydown", (event) => {
  if ((event.ctrlKey || event.metaKey) && !event.altKey && event.key.toLowerCase() === "w") {
    event.preventDefault();
    invoke("close_window").catch(() => {});
    return;
  }
  if (event.key === "Escape" && !recording) {
    if (anyPauseMenuOpen()) {
      event.preventDefault();
      closePauseMenus(true);
      return;
    }
    if (removing && !removingInFlight) {
      event.preventDefault();
      const fKey = pathKey(removing);
      removing = null;
      renderFolders(`main-rm:${fKey}`);
      return;
    }
    if (removingCode && !removingInFlight) {
      event.preventDefault();
      const fKey = pathKey(removingCode);
      removingCode = null;
      renderCode(`code-rm:${fKey}`);
      return;
    }
    if (!$("code-off-confirm").hidden && !turningOffCode) {
      event.preventDefault();
      $("code-off-confirm").hidden = true;
      renderCode();
      if (!$("code-off").hidden) $("code-off").focus();
      return;
    }
    if (!$("problem-bar").hidden) {
      event.preventDefault();
      clearProblem();
    }
  }
});

window.addEventListener("beforeunload", () => {
  commitTypesInput();
  stopShortcutRecording(false);
  stopMetricsPolling();
  clearSummariesTimer();
  clearFeedbackTimer();
  if (pauseCountdownTimer) {
    clearInterval(pauseCountdownTimer);
    pauseCountdownTimer = null;
  }
  if (typesBadgeTimer) {
    clearTimeout(typesBadgeTimer);
    typesBadgeTimer = null;
  }
  if (copyCmdTimer) {
    clearTimeout(copyCmdTimer);
    copyCmdTimer = null;
  }
});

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
  if (!checking && info.state?.model?.state === "ready") deviceSwitching = false;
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
  if (activeTab === "storage") loadBreakdown();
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
  if (!info.state.measuring && info.state.model?.state === "ready" && deviceSwitching) {
    deviceSwitching = false;
    renderDeviceInfo(false);
  }

  renderStatus();
  renderStorage();
  renderUpdates();
  if (activeTab === "code") renderCode();
  if (activeTab === "diagnostics") renderDiagnosticsLive();

  // Refresh storage byte sizes & breakdown when model finishes or indexing settles to idle.
  const modelBecameReady = before.model?.state !== "ready" && info.state.model?.state === "ready";
  const becameIdle = before.activity !== "idle" && info.state.activity === "idle";
  if (modelBecameReady || becameIdle) {
    refresh().catch(() => {});
    if (activeTab === "storage" || activeTab === "diagnostics") loadBreakdown();
    if (activeTab === "diagnostics") loadIssues();
  }

  // The code index's progress isn't in the state: its folders are asked again while the tab is up.
  const counts = info.state.searchable !== before.searchable || info.state.pending !== before.pending;
  const load = activeTab === "folders" && counts ? loadSummaries : activeTab === "code" ? loadCodeSummaries : null;
  if (load && !summariesTimer) {
    summariesTimer = setTimeout(() => { summariesTimer = null; load(); }, 2000);
  }
});

tauri.event.listen("speed", ({ payload }) => {
  deviceSwitching = false;
  diagLive.speedChecking = false;
  info.speed_checking = false;
  if (info.state) info.state.measuring = false;
  syncBenchmarkButton();
  renderDeviceInfo(false);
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
