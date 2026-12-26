// DigUp's Settings window: General (behavior, compute hardware, shortcut, updates),
// Folders (indexing status with timed pause presets, watched/skipped folders, exclude-extension tag editor,
// scheduled hours), Code (code folders, timed pause, editor, turn off), Storage (model progress/OpenVINO track,
// index breakdown, privacy), and Diagnostics (health check & report export, hardware benchmark,
// live throughput & latency sparklines, health & environment, failed/skipped inspector, and live-tailing log viewer).
"use strict";

const tauri = window.__TAURI__;
const invoke = (command, args) => tauri.core.invoke(command, args);
const ask = (request) => invoke("ask", { request });
const isMac = /Mac/.test(navigator.platform);
const isWindows = /Win/.test(navigator.platform);
const $ = (id) => document.getElementById(id);

// Local stroke SVG icon helper (16px/18px, viewBox="0 0 24 24", stroke-width="1.75", DOM-constructed).
const SVG_NS = "http://www.w3.org/2000/svg";
const ICON_PATHS = {
  close: "M6 6l12 12M18 6L6 18",
  minus: "M5 12h14",
  chevronDown: "M6 9l6 6 6-6",
  chevronRight: "M9 6l6 6-6 6",
  folder: "M3 7a2 2 0 0 1 2-2h4l2 2h8a2 2 0 0 1 2 2v8a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z",
  bolt: "M13 2L4 14h7l-1 8 9-12h-7l1-8z",
};

function iconSvg(name, size = 16, className = "") {
  const svg = document.createElementNS(SVG_NS, "svg");
  if (className) svg.setAttribute("class", className);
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

const notes = {
  gnome: "Added to GNOME keyboard shortcuts. To change it: Settings > Keyboard > View and Customize " +
    "Shortcuts > Custom Shortcuts.",
  kde: "Added to KDE shortcuts. To change it: System Settings > Shortcuts > DigUp.",
  by_hand: "This desktop does not allow apps to register global shortcuts. Add a keyboard shortcut that runs:",
};

function openVinoTargetLabel(model) {
  if (model && typeof model.hardware === "string" && model.hardware.trim()) {
    return model.hardware.trim();
  }
  const hasNpu = Boolean(info.hasIntelNpu || diagLive.hasIntelNpu);
  const hasGpu = Boolean(info.hasIntelGpu || diagLive.hasIntelGpu);
  if (hasNpu && hasGpu) return "Intel NPU and GPU";
  if (hasGpu) return "Intel GPU";
  if (hasNpu) return "Intel NPU";
  return "OpenVINO";
}

function getOpenVinoStage(stageKey, hwLabel) {
  const target = hwLabel || "OpenVINO";
  const stages = {
    downloading_uv: { step: 1, text: `Setting up ${target}: step 1 of 4 (downloading installer)` },
    installing_python: { step: 2, text: `Setting up ${target}: step 2 of 4 (installing Python)` },
    installing_packages: { step: 3, text: `Setting up ${target}: step 3 of 4 (installing OpenVINO)` },
    probing: { step: 4, text: `Setting up ${target}: step 4 of 4 (checking hardware)` },
  };
  return stages[stageKey] || null;
}

function isOpenVinoSetupState(state) {
  return state === "npu_setup" || state === "openvino_setup";
}

const LOG_LABELS = {
  "index.log": "index.log (indexer)",
  "worker.log": "worker.log (OpenVINO / embedder)",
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
let bufferedStateEvent = null; // Bug #13b: buffer early "state" events arriving before initialized
let refreshSeq = 0;            // Bug #13a: monotonic sequence guard for refresh()
let summariesSeq = 0;          // Bug #13d: monotonic sequence guard for loadSummaries()
let codeSummariesSeq = 0;      // Bug #13d: monotonic sequence guard for loadCodeSummaries()

let activeTab = "general";
let info = {};
let summaries = null;          // what's indexed under each folder (search-service's summaries)
let removing = null;           // the folder whose removal is being confirmed
let removingInFlight = false;
let codeSummaries = null;      // what's indexed under each code folder
let removingCode = null;       // the code folder whose removal is being confirmed
let turningOffCode = false;
const expandedWhy = new Set(); // pathKey(folder) of folders whose reasons drawer is expanded
let lastEditorsKey = "";       // avoids rebuilding #code-editor options when unchanged
let lastDevicesKey = "";       // avoids rebuilding #device-select options when unchanged

// Updates / device / pause in-flight guards
let checkingUpdates = false;
let deviceSwitching = false;
let deviceSwitchSawBusy = false; // Bug #13c: prevents premature deviceSwitching clear on unrelated state ticks
let deviceSwitchTarget = null;
let pauseInFlight = false;
let indexNowInFlight = false;
let trayClickInFlight = false;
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

// Index breakdown state (Storage tab)
let breakdownData = null;
let breakdownMetric = "files"; // "files" | "vectors" | "source_bytes"
let loadingBreakdown = false;
let lastStorageBreakdownSig = "";

// Diagnostics state (split between sub-ms live metrics_snapshot and cached/on-demand diagnostics_info)
let diagDoctor = null;         // latest `doctor` section from diagnostics_info
let diagChecks = null;         // latest structured health checks array
let diagDoctorLoaded = false;
let diagLive = {
  metrics: null,
  status: null,
  activeDevice: null,
  activeBackend: null,
  devicePreference: "auto",
  hasIntelNpu: false,
  hasIntelGpu: false,
  hasVulkanGpu: false,
  usesOpenVino: false,
  availableDevices: null,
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
let lastLiveSig = "";
let lastSearchSig = "";
let lastErrorsSig = "";

// Diagnostics Failed & Skipped Files Inspector state
let issuesTab = "failed";      // "failed" | "skipped"
let issuesRoot = null;         // optional folder path filter (from Folders tab drill-down)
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
let logLevelFilter = "all";    // "all" | "warn" | "error"
let logSearchQuery = "";
let lastLogKey = "";
let lastLogRenderSig = "";
let logNeedsScrollSync = false;
let logProgrammaticScroll = false;
let logPollSeq = 0;

// Folder summary timer
let summariesTimer = null;

// MARK: Shared Badges, Live Indicators, and Skeletons

// Rule 06: Badges are ONLY for genuine exceptions (warn / error); zero OK/muted pills, zero static dots.
function makeBadge(text, level = "warn") {
  const cls = level === "error" ? "badge-error" : "badge-warn";
  return element("span", cls, text);
}

// Rule 13: Live dot ONLY when actively running right now.
function makeLiveIndicator(text) {
  const wrap = element("span", "live-status");
  const dot = element("span", "live-dot");
  dot.setAttribute("aria-hidden", "true");
  wrap.append(dot, document.createTextNode(text));
  return wrap;
}

function makeSkeletonRows(count = 3, withSide = true) {
  const wrap = element("div", "skel-stack");
  const nameWidths = ["w-40", "w-30", "w-45"];
  const subWidths = ["w-75", "w-60", "w-85"];
  for (let i = 0; i < count; i += 1) {
    const row = element("div", "skeleton-row");
    const col = element("div", "skel-col");
    col.append(
      element("span", `skeleton skel-line ${nameWidths[i % nameWidths.length]}`),
      element("span", `skeleton skel-line ${subWidths[i % subWidths.length]}`),
    );
    row.append(col);
    if (withSide) row.append(element("span", "skeleton skel-side"));
    wrap.append(row);
  }
  return wrap;
}

function makeLogSkeleton() {
  const wrap = element("div", "skel-log");
  for (const w of ["w-75", "w-60", "w-85", "w-45"]) {
    wrap.append(element("span", `skeleton skel-line ${w}`));
  }
  return wrap;
}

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

function hasTextSelection() {
  const sel = window.getSelection();
  return Boolean(sel && !sel.isCollapsed);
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

function applyVisibleTab(name, focusTab = false) {
  const valid = tabButtons.some((btn) => btn.dataset.tab === name) ? name : "general";
  activeTab = valid;
  for (const button of tabButtons) {
    const selected = button.dataset.tab === valid;
    button.setAttribute("aria-selected", String(selected));
    button.tabIndex = selected ? 0 : -1;
    if (selected && focusTab) button.focus();
  }
  for (const tab of document.querySelectorAll(".tab")) tab.hidden = tab.id !== valid;
  return valid;
}

function showTab(name, focusTab = false) {
  const prevTab = activeTab;
  const valid = tabButtons.some((btn) => btn.dataset.tab === name) ? name : "general";
  if (valid !== "general") stopShortcutRecording(false);
  if (valid !== prevTab) {
    clearSummariesTimer();
    clearFeedbackTimer();
    closePauseMenus();
  }
  clearProblem();
  applyVisibleTab(valid, focusTab);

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

// MARK: General & Unified Compute Device Selector

function deviceDisplayLabel(deviceId) {
  const list = info.availableDevices || diagLive.availableDevices || [];
  const match = list.find((item) => item && item.id === deviceId);
  if (match && match.label) return match.label;
  const fallback = {
    auto: "Auto",
    npu: "Intel NPU (OpenVINO)",
    "intel-gpu": "Intel GPU (OpenVINO)",
    intel_gpu: "Intel GPU (OpenVINO)",
    gpu: isMac ? "GPU (Metal)" : "GPU (Vulkan)",
    cpu: "CPU",
  };
  return fallback[deviceId] || deviceId || "Auto";
}

function resolvedAvailableDevices() {
  const raw = info.availableDevices || diagLive.availableDevices;
  if (Array.isArray(raw) && raw.length > 0) {
    return raw.map((d) => ({
      id: String(d.id || ""),
      label: String(d.label || deviceDisplayLabel(d.id)),
      backend: String(d.backend || ""),
    })).filter((d) => d.id);
  }
  // Fallback synthesis if backend omits availableDevices
  const devices = [];
  const hasNpu = Boolean(info.hasIntelNpu);
  const hasIntelGpu = Boolean(info.hasIntelGpu);
  const hasVulkan = info.hasVulkanGpu !== undefined ? Boolean(info.hasVulkanGpu) : (!hasNpu && !hasIntelGpu);
  if (hasNpu || hasIntelGpu || hasVulkan) {
    devices.push({ id: "auto", label: "Auto (fastest measured)", backend: "auto" });
  }
  if (hasNpu) devices.push({ id: "npu", label: "Intel NPU (OpenVINO)", backend: "openvino" });
  if (hasIntelGpu) devices.push({ id: "intel-gpu", label: "Intel GPU (OpenVINO)", backend: "openvino" });
  if (hasVulkan) devices.push({ id: "gpu", label: isMac ? "GPU (Metal)" : "GPU (Vulkan)", backend: isMac ? "metal" : "vulkan" });
  devices.push({ id: "cpu", label: "CPU", backend: "cpu" });
  return devices;
}

function renderDeviceInfo(switching = false) {
  const isBusy = switching || deviceSwitching || Boolean(info.speed_checking || info.state?.measuring);
  const hasOv = Boolean(
    info.usesOpenVino || info.hasIntelNpu || info.hasIntelGpu
    || (info.availableDevices || []).some((d) => d.backend === "openvino")
  );
  const devices = resolvedAvailableDevices();
  const hasAccelerators = devices.some((d) => d.id !== "cpu" && d.id !== "auto");

  const selectEl = $("device-select");
  if (selectEl) {
    selectEl.hidden = !hasAccelerators;
    if (hasAccelerators) {
      const pref = info.devicePreference || (info.processorOnly ? "cpu" : "auto");
      const opts = [...devices];
      if (pref && !opts.some((d) => d.id === pref)) {
        opts.push({ id: pref, label: deviceDisplayLabel(pref), backend: "" });
      }
      const sig = JSON.stringify(opts);
      if (sig !== lastDevicesKey) {
        lastDevicesKey = sig;
        selectEl.replaceChildren(...opts.map((opt) => {
          const el = element("option", "", opt.label);
          el.value = opt.id;
          return el;
        }));
      }
      if (document.activeElement !== selectEl) {
        selectEl.value = pref;
      }
    }
  }

  const liveSlot = $("general-device-status");
  if (liveSlot) {
    if (isBusy) {
      liveSlot.replaceChildren(makeLiveIndicator(deviceSwitching ? "Switching device" : "Measuring speed"));
    } else {
      liveSlot.replaceChildren();
    }
  }

  const infoEl = $("device-info");
  if (!infoEl) return;
  if (!hasAccelerators) {
    infoEl.textContent = "Using CPU. No supported GPU or NPU accelerator was detected.";
    return;
  }
  const base = hasOv
    ? "Benchmarks available devices and picks the fastest. Switching between OpenVINO and Vulkan or CPU reindexes once."
    : "Benchmarks available devices and picks the fastest.";
  if (isBusy) {
    infoEl.textContent = `${base} Updating compute device.`;
    return;
  }
  const active = info.activeDevice || (info.processorOnly ? "cpu" : null);
  infoEl.textContent = active ? `${base} Active: ${deviceDisplayLabel(active)}.` : base;
}

// Bug #15: delegate to shortcut.js splitHotkey() without shadowing it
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

function syncTrayClickControl() {
  const val = info.trayClick === "panel" ? "panel" : "window";
  for (const btn of document.querySelectorAll("#tray-click-control button[data-tray-click]")) {
    const active = btn.dataset.trayClick === val;
    btn.classList.toggle("active", active);
    btn.setAttribute("aria-pressed", String(active));
    btn.disabled = trayClickInFlight;
  }
}

function renderGeneral() {
  const showLogin = Boolean(info.canOpenAtLogin);
  const showTray = Boolean(info.canChooseTrayClick);
  const showCenter = Boolean(info.canCenter);
  $("login-option").hidden = !showLogin;
  $("login").checked = Boolean(info.openAtLogin);
  $("tray-click-option").hidden = !showTray;
  syncTrayClickControl();
  $("center-option").hidden = !showCenter;
  $("center").checked = Boolean(info.centered);
  const behaviorSec = $("general-behavior-section");
  if (behaviorSec) behaviorSec.hidden = !(showLogin || showTray || showCenter);

  renderDeviceInfo(deviceSwitching);

  const shortcut = info.shortcut || {};
  const byHand = shortcut.method === "by_hand";
  $("keys").hidden = byHand;
  $("keys").replaceChildren(...hotkeyParts(info.hotkey).map((k) => element("span", "key", k)));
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
    btn.textContent = "Copied";
    copyCmdTimer = setTimeout(() => {
      copyCmdTimer = null;
      btn.textContent = "Copy command";
    }, 1800);
  } catch (error) {
    fail(error);
  }
});

/// Updates: daily check and version display (plain text when no update available; button only when actionable).
function renderUpdates() {
  if (!initialized) return;
  $("update-checks").checked = Boolean(info.updateChecks);
  $("update-info").textContent = "Checks GitHub daily for new releases. Nothing about your files is sent."
    + (info.installsUpdates ? " Updates install automatically." : " Downloads from the release page.");
  const update = info.state && info.state.update;
  const textEl = $("update-version-text");
  const actionBtn = $("update-version-action");
  const isAvailable = Boolean(update && (!update.state || update.state === "available"));
  const isBusyUpdate = Boolean(update && (update.state === "downloading" || update.state === "installing"));

  if (isAvailable) {
    textEl.hidden = true;
    actionBtn.hidden = false;
    actionBtn.textContent = `Install DigUp ${update.version}`;
  } else {
    actionBtn.hidden = true;
    textEl.hidden = false;
    textEl.textContent = !update ? `DigUp ${info.version || ""}`
      : update.state === "downloading"
        ? `Downloading DigUp ${update.version}` + (update.percent != null ? ` (${update.percent}%)` : "")
        : `Installing DigUp ${update.version}`;
  }

  const checkBtn = $("check-now");
  checkBtn.disabled = checkingUpdates || isBusyUpdate;
  checkBtn.textContent = checkingUpdates ? "Checking"
    : update?.state === "downloading" ? "Downloading"
    : update?.state === "installing" ? "Installing"
    : "Check for updates";
}

$("licenses").onclick = () => { clearProblem(); invoke("open_licenses").catch(fail); };

$("update-version-action").onclick = () => {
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
  if (!box) return;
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
wire($("copilot-key"), "set_copilot_key", "copilotKey");
wire($("update-checks"), "set_update_checks", "updateChecks");

$("device-select").addEventListener("change", async () => {
  clearProblem();
  const previousPref = info.devicePreference || "auto";
  const chosen = $("device-select").value;
  $("device-select").disabled = true;
  deviceSwitching = true;
  deviceSwitchSawBusy = false;
  deviceSwitchTarget = chosen;
  renderDeviceInfo(true);
  try {
    await invoke("set_device_preference", { device: chosen });
    info.devicePreference = chosen;
    info.processorOnly = chosen === "cpu";
    diagLive.devicePreference = chosen;
    // OpenVINO model + runtime download can trigger for BOTH "npu" and "intel-gpu".
    const needsDownload = chosen === "npu" || chosen === "intel-gpu" || info.state?.model?.state !== "ready";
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
    deviceSwitchSawBusy = false;
    deviceSwitchTarget = null;
    info.devicePreference = previousPref;
    $("device-select").value = previousPref;
    renderDeviceInfo(false);
    fail(error);
  } finally {
    $("device-select").disabled = false;
  }
});

$("tray-click-control")?.addEventListener("click", async (event) => {
  const btn = event.target.closest("button[data-tray-click]");
  if (!btn || trayClickInFlight) return;
  const next = btn.dataset.trayClick;
  const previous = info.trayClick || "window";
  if (next === previous) return;
  clearProblem();
  trayClickInFlight = true;
  info.trayClick = next;
  syncTrayClickControl();
  try {
    await invoke("set_tray_click", { click: next });
  } catch (error) {
    info.trayClick = previous;
    fail(error);
  } finally {
    trayClickInFlight = false;
    syncTrayClickControl();
  }
});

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
  if (diffMin <= 0) return "resumes soon";
  if (diffMin < 60) return `resumes in ${diffMin}m`;
  const d = new Date(targetMs);
  return `resumes at ${d.toLocaleTimeString(undefined, { hour: "2-digit", minute: "2-digit" })}`;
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

function setPauseButtonContent(btn, paused, busy) {
  if (!btn) return;
  if (paused) {
    btn.replaceChildren(document.createTextNode(busy ? "Resuming" : "Resume indexing"));
    btn.removeAttribute("aria-haspopup");
  } else if (busy) {
    btn.replaceChildren(document.createTextNode("Pausing"));
    btn.setAttribute("aria-haspopup", "menu");
  } else {
    btn.replaceChildren(document.createTextNode("Pause indexing"), iconSvg("chevronDown", 14));
    btn.setAttribute("aria-haspopup", "menu");
  }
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

// Rule 06 & 13: Only badge when indexing is actually held outside scheduled hours (no routine "All day" / "Active window" pills).
function renderScheduleStatusPill() {
  const slot = $("hours-status-pills");
  if (!slot) return;
  const hours = info.indexHours || { on: false, start: 60, end: 420 };
  const state = info.state || {};
  if (hours.on && state.heldUntil) {
    slot.replaceChildren(makeBadge(`Held until ${state.heldUntil}`, "warn"));
  } else {
    slot.replaceChildren();
  }
}

function renderHoursHint(startMin, endMin) {
  const hint = $("hours-hint");
  if (!hint) return;
  if (startMin === endMin) {
    hint.textContent = "Same start and end time; indexes all day.";
    hint.classList.add("warn");
  } else if (endMin < startMin) {
    hint.textContent = `Overnight window: ${clock(startMin)} to ${clock(endMin)} next day (crosses midnight).`;
    hint.classList.remove("warn");
  } else {
    hint.textContent = `Indexes daily from ${clock(startMin)} to ${clock(endMin)}.`;
    hint.classList.remove("warn");
  }
}

/// How indexing goes: status line, exception badge or live indicator, progress bar with ARIA, counts, Index now, and Pause/Resume.
function renderStatus() {
  const state = info.state || {};
  const model = state.model || {};
  const hasMainFolders = Boolean(info.folders?.length);
  const hasCodeFolders = Boolean(info.code?.folders?.length);
  const hasAnyFolders = hasMainFolders || hasCodeFolders;

  $("status-line").textContent = state.line || (hasAnyFolders ? "" : "No folders chosen yet");

  // Exception badges or real live indicator only (no "Synced" pill, no static dots)
  const pillSlot = $("status-pill-slot");
  if (pillSlot) {
    const nodes = [];
    if (state.activity === "failed") {
      nodes.push(makeBadge("Error", "error"));
    } else if (state.paused) {
      const countdown = state.pausedUntil ? formatPausedUntil(state.pausedUntil) : "";
      nodes.push(makeBadge(countdown ? `Paused (${countdown})` : "Paused", "warn"));
    } else if (state.heldUntil) {
      nodes.push(makeBadge(`Held until ${state.heldUntil}`, "warn"));
    } else if (model.state === "downloading" || isOpenVinoSetupState(model.state)) {
      nodes.push(makeLiveIndicator("Setting up"));
    } else if (state.activity === "indexing" || state.activity === "finishing") {
      nodes.push(makeLiveIndicator("Indexing"));
    }
    pillSlot.replaceChildren(...nodes);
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

  // Detail line
  const modelReady = !model.state || model.state === "ready";
  const parts = [];
  if (hasMainFolders && (modelReady || (state.files || 0) > 0)) {
    parts.push(`${(state.searchable || 0).toLocaleString()} of ${(state.files || 0).toLocaleString()} files searchable`);
  } else if (!hasMainFolders && hasCodeFolders) {
    parts.push("Code search active");
  }
  if (state.pending) parts.push(`${state.pending.toLocaleString()} waiting`);
  if (state.unfinished) parts.push(`${state.unfinished.toLocaleString()} long ${state.unfinished === 1 ? "file" : "files"} finishing`);
  if (state.currentFile) parts.push(`Reading ${state.currentFile}`);
  $("status-detail").textContent = parts.join(", ");

  const errEl = $("status-error");
  if (state.lastError) {
    errEl.textContent = state.lastError;
    errEl.hidden = false;
  } else {
    errEl.hidden = true;
  }

  // Index now button (when not busy and folders exist)
  const indexNowBtn = $("index-now");
  if (indexNowBtn) {
    const canIndexNow = hasMainFolders && !state.busy && !state.paused && modelReady;
    indexNowBtn.hidden = !canIndexNow;
    indexNowBtn.disabled = indexNowInFlight;
    indexNowBtn.textContent = indexNowInFlight ? "Starting" : "Index now";
  }

  // Pause control visible whenever main OR code folders exist
  const pauseWrap = $("pause-wrap");
  const pauseBtn = $("pause");
  if (pauseWrap) pauseWrap.hidden = !hasAnyFolders;
  if (pauseBtn) {
    pauseBtn.disabled = pauseInFlight;
    if (state.paused) $("pause-menu").hidden = true;
    setPauseButtonContent(pauseBtn, Boolean(state.paused), pauseInFlight);
  }

  renderScheduleStatusPill();
  syncPauseCountdownTimer();
}

async function loadSummaries() {
  const seq = ++summariesSeq;
  try {
    const res = await ask({ op: "summaries" });
    if (seq !== summariesSeq) return;
    summaries = res.roots || [];
  } catch {
    if (seq !== summariesSeq) return;
    summaries = summaries || [];
  }
  renderFolders();
}

function emptyListCard(message, buttonLabel, onClick) {
  const wrap = element("div", "empty-rich");
  const left = element("div", "empty-rich-text");
  const icon = element("span", "empty-icon");
  icon.setAttribute("aria-hidden", "true");
  icon.append(iconSvg("folder", 16));
  left.append(icon, element("span", "", message));
  wrap.append(left);
  if (buttonLabel && onClick) {
    const btn = element("button", "btn btn-primary btn-sm", buttonLabel);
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
    rows.append(emptyListCard("No folders yet. Add the folders DigUp should search.", "Add folders", () => {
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
    skipped.append(element("div", "empty", "None. Code projects, app bundles, and caches are skipped automatically."));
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
    "other type": "of types DigUp does not read",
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
    reason.startsWith("folders ") ? `${count.toLocaleString()} folders were not opened (${reason.slice(8)})` : `${count.toLocaleString()} ${crawl[reason] || reason}`);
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
  if (summary?.missing || summary?.unreadable) {
    name.append(makeBadge(summary.missing ? "Not connected" : "No access", "warn"));
  }
  text.append(name, element("div", "path", shown(folder)));
  if (summary && Object.keys(summary.kinds || {}).length) text.append(element("div", "counts", countsText(summary.kinds)));
  const side = element("div", "side");
  let drawer = null;
  let hasDisclosure = false;

  if (summary) {
    side.append(element("div", "indexed", summary.missing || summary.unreadable ? "Offline (index kept)"
      : `${summary.indexed.toLocaleString()} of ${summary.files.toLocaleString()} indexed`));
    // What the last sync never queued from this folder, by reason (the helper's left_out, through the status).
    const leftOutKey = Object.keys((info.state || {}).leftOut || {}).find((path) => samePath(path, folder));
    const leftOut = code || !leftOutKey ? {} : info.state.leftOut[leftOutKey];
    const notRead = Object.values(leftOut).reduce((sum, count) => sum + count, 0);

    const stateNodes = [];
    if (summary.pending) stateNodes.push(document.createTextNode(`${summary.pending.toLocaleString()} waiting`));
    if (summary.unfinished) stateNodes.push(document.createTextNode(`${summary.unfinished.toLocaleString()} long ${summary.unfinished === 1 ? "file" : "files"} finishing`));
    if (summary.skipped) stateNodes.push(document.createTextNode(`${summary.skipped.toLocaleString()} skipped`));
    if (summary.failed) {
      if (!code) {
        const failLink = element("button", "issue-link", `${summary.failed.toLocaleString()} failed to index`);
        failLink.type = "button";
        failLink.title = "Inspect failed files in Diagnostics";
        failLink.dataset.focusId = `failed-link:${fKey}`;
        failLink.onclick = (event) => {
          event.stopPropagation();
          openFailedFilesForFolder(folder);
        };
        stateNodes.push(failLink);
      } else {
        stateNodes.push(document.createTextNode(`${summary.failed.toLocaleString()} failed to index`));
      }
    }
    if (notRead) stateNodes.push(document.createTextNode(`${notRead.toLocaleString()} not read`));

    if (stateNodes.length) {
      const line = element("div", "states");
      stateNodes.forEach((node, idx) => {
        if (idx > 0) line.append(document.createTextNode(", "));
        line.append(node);
      });
      side.append(line);

      // Rule 08: Full-row click/disclosure replaces the tiny 11px "why" button.
      const reasons = reasonLines(leftOut, summary.skipped_reasons || {});
      if (reasons.length) {
        hasDisclosure = true;
        const whyKey = `${code ? "code" : "main"}:${fKey}`;
        const isOpen = expandedWhy.has(whyKey);
        const drawerId = `reasons-${++whyDrawerCounter}`;

        drawer = element("div", "reasons-drawer");
        drawer.id = drawerId;
        drawer.hidden = !isOpen;
        for (const reason of reasons) drawer.append(element("div", null, reason));

        const toggleDrawer = () => {
          const next = !expandedWhy.has(whyKey);
          if (next) expandedWhy.add(whyKey); else expandedWhy.delete(whyKey);
          drawer.hidden = !next;
          row.setAttribute("aria-expanded", String(next));
        };

        row.classList.add("row-item", "clickable");
        row.tabIndex = 0;
        row.setAttribute("role", "button");
        row.setAttribute("aria-expanded", String(isOpen));
        row.setAttribute("aria-controls", drawerId);
        row.title = "Show why some files were not indexed";
        row.dataset.focusId = `why:${whyKey}`;
        row.onclick = (event) => {
          if (event.target.closest("button") || hasTextSelection()) return;
          toggleDrawer();
        };
        row.onkeydown = (event) => {
          if (event.target !== row) return;
          if (event.key === "Enter" || event.key === " ") {
            event.preventDefault();
            toggleDrawer();
          }
        };
      }
    }
  }

  const rmFocusId = `${code ? "code" : "main"}-rm:${fKey}`;
  const rmBtn = removeButton(code ? "Stop searching code in this folder" : "Stop searching this folder", (event) => {
    event.stopPropagation();
    clearProblem();
    if (code) {
      removingCode = folder;
      renderCode(`confirm-cancel:${fKey}`);
    } else {
      removing = folder;
      renderFolders(`confirm-cancel:${fKey}`);
    }
  }, rmFocusId);

  if (hasDisclosure) {
    row.append(text, side, iconSvg("chevronRight", 16, "folder-chevron"), rmBtn);
  } else {
    row.append(text, side, rmBtn);
  }
  item.append(row);
  if (drawer) item.append(drawer);
  if (!code && removing && samePath(removing, folder)) item.append(confirmRemoval(folder, summary, false));
  if (code && removingCode && samePath(removingCode, folder)) item.append(confirmRemoval(folder, summary, true));
  return item;
}

/// "Stop searching "Pictures"?", in place.
function confirmRemoval(folder, summary, code = false) {
  const fKey = pathKey(folder);
  const box = element("div", "confirm");
  const files = summary ? `Its ${summary.files.toLocaleString()} ${summary.files === 1 ? "file leaves" : "files leave"}` : "Its files leave";
  const last = code && (info.code?.folders || []).length === 1;
  box.append(element("p", "", code
    ? `Stop searching code in "${nameOf(folder)}"? ${files} the code index.${last ? " This turns code search off." : ""}`
    : `Stop searching "${nameOf(folder)}"? ${files} the index. Adding it back later indexes them again.`));
  const actions = element("div", "actions");
  const cancel = element("button", "btn btn-sm", "Cancel");
  cancel.type = "button";
  cancel.disabled = removingInFlight;
  cancel.dataset.focusId = `confirm-cancel:${fKey}`;
  cancel.onclick = () => {
    if (removingInFlight) return;
    removing = removingCode = null;
    if (code) renderCode(`code-rm:${fKey}`);
    else renderFolders(`main-rm:${fKey}`);
  };
  const remove = element("button", "btn btn-sm btn-danger", removingInFlight ? "Removing" : "Remove folder");
  remove.type = "button";
  remove.disabled = removingInFlight;
  remove.dataset.focusId = `confirm-rm:${fKey}`;
  remove.onclick = async () => {
    if (removingInFlight) return;
    clearProblem();
    removingInFlight = true;
    cancel.disabled = true;
    remove.disabled = true;
    remove.textContent = "Removing";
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
  const button = element("button", "remove");
  button.type = "button";
  button.title = title;
  button.setAttribute("aria-label", title);
  button.append(iconSvg("minus", 14));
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

// MARK: Exclude-Extension Tag Editor (serialized saves, chips, quick-add suggestions)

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
    const rm = element("button", "ext-chip-rm");
    rm.type = "button";
    rm.setAttribute("aria-label", `Stop skipping .${ext} files`);
    rm.append(iconSvg("close", 12));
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
  showTypesSaveStatus("Saving", true);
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
  const seq = ++codeSummariesSeq;
  if (!(info.code?.folders || []).length) {
    codeSummaries = [];
  } else {
    try {
      const res = await ask({ op: "summaries", code: true });
      if (seq !== codeSummariesSeq) return;
      codeSummaries = res.roots || [];
    } catch {
      if (seq !== codeSummariesSeq) return;
      codeSummaries = codeSummaries || [];
    }
  }
  renderCode();
}

function renderCode(focusTargetId = null) {
  const code = info.code || { folders: [], editors: [], editor: "default" };
  const state = info.state || {};
  const on = code.folders.length > 0;
  const waitingForSummaries = on && codeSummaries == null;

  // Rule 07 & 10: Keep #code-status visible with skeleton when folders exist and summaries haven't loaded yet.
  $("code-status").hidden = !on;
  const contentEl = $("code-status-content");
  const skelEl = $("code-status-skeleton");
  if (contentEl) contentEl.hidden = waitingForSummaries;
  if (skelEl) skelEl.hidden = !waitingForSummaries;

  if (!waitingForSummaries) {
    const total = { files: 0, indexed: 0, pending: 0 };
    for (const summary of codeSummaries || []) {
      for (const name of Object.keys(total)) total[name] += summary[name] || 0;
    }
    $("code-status-line").textContent = total.pending
      ? `Reading code: ${total.indexed.toLocaleString()} of ${total.files.toLocaleString()} files`
      : `${total.indexed.toLocaleString()} ${total.indexed === 1 ? "code file" : "code files"} searchable`;
    const size = info.storage?.codeBytes;
    $("code-status-detail").textContent = size ? `Code index size: ${bytes(size)}` : "";

    // Rule 06 & 13: No routine "Synced" pill; badge only when paused, live dot only while indexing.
    const codePillSlot = $("code-status-pill-slot");
    if (codePillSlot) {
      if (state.paused) {
        const cd = state.pausedUntil ? formatPausedUntil(state.pausedUntil) : "";
        codePillSlot.replaceChildren(makeBadge(cd ? `Paused (${cd})` : "Paused", "warn"));
      } else if (total.pending > 0) {
        codePillSlot.replaceChildren(makeLiveIndicator("Indexing"));
      } else {
        codePillSlot.replaceChildren();
      }
    }
  }

  const codePauseWrap = $("code-pause-wrap");
  const codePauseBtn = $("code-pause");
  if (codePauseWrap) codePauseWrap.hidden = !on;
  if (codePauseBtn) {
    codePauseBtn.disabled = pauseInFlight;
    if (state.paused) $("code-pause-menu").hidden = true;
    setPauseButtonContent(codePauseBtn, Boolean(state.paused), pauseInFlight);
  }

  const rows = $("code-rows");
  const savedFocus = focusTargetId || captureFocusId(rows);
  rows.replaceChildren();
  $("add-code").hidden = !on;
  if (!on) {
    rows.append(emptyListCard(
      "Code search is off. Choose the folders that hold your repositories to turn it on.",
      "Choose code folders",
      () => { clearProblem(); invoke("choose_code_folders").catch(fail); },
    ));
  }
  for (const folder of code.folders) {
    const summary = (codeSummaries || []).find((item) => samePath(item.path, folder)) || null;
    rows.append(folderItem(folder, summary, true));
  }
  if (savedFocus) restoreFocusId(rows, savedFocus);
  $("add-code").textContent = on ? "Add code folders" : "Choose code folders";

  const select = $("code-editor");
  const options = [...(code.editors || []), { id: "default", name: "System default" }];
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
    + " is deleted, and turning it on again indexes the repositories again.";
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
  $("code-off-go").textContent = "Turning off";
  try {
    await invoke("turn_off_code");
    $("code-off-confirm").hidden = true;
  } catch (error) {
    fail(error);
  } finally {
    turningOffCode = false;
    $("code-off-go").disabled = false;
    $("code-off-cancel").disabled = false;
    $("code-off-go").textContent = "Turn off code search";
  }
  await refresh().catch(fail);
};

// MARK: Storage

let retryingStorageModel = false;

function wireLocationRow(rowEl, textEl, path) {
  if (!rowEl || !textEl) return;
  textEl.replaceChildren();
  if (!path) {
    rowEl.disabled = true;
    rowEl.onclick = null;
    rowEl.title = "";
    return;
  }
  const inner = document.createElement("bdi");
  inner.textContent = shown(path);
  textEl.append(inner);
  rowEl.disabled = false;
  rowEl.title = isWindows ? "Show in Explorer" : "Show in Files";
  rowEl.onclick = () => { clearProblem(); invoke("reveal", { path }).catch(fail); };
}

function renderStorage() {
  if (!initialized) return;
  const storage = info.storage || {}, model = (info.state || {}).model || {};
  const hwLabel = openVinoTargetLabel(model);
  const ovStageInfo = getOpenVinoStage(model.stage, hwLabel);
  const ovStageText = ovStageInfo ? ovStageInfo.text : `Setting up ${hwLabel}`;
  const states = {
    ready: "Downloaded",
    checking: Number(model.total) > 0 ? "Verifying download" : "Checking",
    waiting: "Waiting for network",
    failed: model.message ? `Stopped: ${model.message}` : "Download stopped",
    npu_setup: ovStageText,
    openvino_setup: ovStageText,
  };
  const modelSize = storage.modelsBytes ? `, ${bytes(storage.modelsBytes)}` : "";
  $("model-summary").textContent = `Google (Apache 2.0)${modelSize}`;
  let dlPct = null;
  if (model.state === "downloading") {
    dlPct = model.total ? Math.max(0, Math.min(100, Math.floor((100 * model.bytes) / model.total))) : 0;
    $("model-status").textContent = `Downloading (${dlPct}%)`;
  } else {
    $("model-status").textContent = states[model.state] || "";
  }

  // Storage determinate download bar + 4-segment OpenVINO setup track
  const progRow = $("storage-model-progress");
  const dlBar = $("storage-model-bar");
  const dlFill = $("storage-model-fill");
  const ovTrack = $("storage-npu-track");
  if (progRow && dlBar && dlFill && ovTrack) {
    const showDl = model.state === "downloading";
    const showOv = isOpenVinoSetupState(model.state) && Boolean(ovStageInfo);
    progRow.hidden = !(showDl || showOv);
    dlBar.hidden = !showDl;
    ovTrack.hidden = !showOv;
    if (showDl) {
      dlFill.style.width = `${dlPct}%`;
      dlBar.setAttribute("aria-valuenow", String(dlPct));
      dlBar.setAttribute("aria-valuetext", `Downloading model ${dlPct}%`);
    }
    if (showOv) {
      ovTrack.setAttribute("aria-valuenow", String(ovStageInfo.step));
      ovTrack.setAttribute("aria-valuetext", ovStageInfo.text);
      ovTrack.querySelectorAll(".npu-stage-seg").forEach((seg, idx) => {
        const s = idx + 1;
        seg.className = "npu-stage-seg" + (s < ovStageInfo.step ? " done" : s === ovStageInfo.step ? " active" : "");
      });
    }
  }

  const retryBtn = $("storage-retry-model");
  retryBtn.hidden = model.state !== "failed";
  retryBtn.disabled = retryingStorageModel;
  retryBtn.textContent = retryingStorageModel ? "Retrying" : "Retry download";

  wireLocationRow($("model-path-row"), $("model-path"), storage.models);
  $("index-size").textContent = bytes(storage.indexBytes || 0) + (storage.codeBytes ? ` (code ${bytes(storage.codeBytes)})` : "");
  wireLocationRow($("index-path-row"), $("index-path"), storage.index);

  const usesOpenVino = info.activeBackend === "openvino"
    || (!info.activeBackend && (info.activeDevice === "npu" || info.activeDevice === "intel-gpu"));
  const runtime = usesOpenVino ? "OpenVINO (Apache 2.0) and llama.cpp (MIT)" : "llama.cpp (MIT)";
  $("version").textContent = `DigUp ${info.version || ""}, EmbeddingGemma 2 by Google (Apache 2.0), ${runtime}.`;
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

// MARK: Visual Index Breakdown (Storage tab)

async function loadBreakdown() {
  if (loadingBreakdown) return;
  loadingBreakdown = true;
  renderBreakdownCards();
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

function makeBreakdownSkeleton() {
  const frag = document.createDocumentFragment();
  const head = element("div", "breakdown-head");
  head.append(element("span", "skeleton skel-line w-30"), element("span", "skeleton skel-line w-25"));
  const bar = element("div", "skeleton skel-bar");
  const leg = element("div", "breakdown-legend");
  for (const w of ["w-25", "w-30", "w-25"]) {
    leg.append(element("span", `skeleton skel-line ${w}`));
  }
  frag.append(head, bar, leg);
  return frag;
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
    if (loadingBreakdown) {
      container.replaceChildren(makeBreakdownSkeleton());
    } else {
      container.replaceChildren(element("div", "diag-empty", "Index breakdown appears once files are indexed."));
    }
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
    element("span", "breakdown-sub", `${(data.total_files || 0).toLocaleString()} files, ${fmtCompact(data.total_vectors || 0)} vectors`),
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

  // Bug #14: Use native <button type="button"> for focusable interactive legend items.
  const legend = element("div", "breakdown-legend");
  for (const item of kinds) {
    const meta = KIND_META[item.kind] || { label: item.kind, cls: "kind-other" };
    const pct = (100 * item.val) / total;
    const pctText = pct >= 1 ? `${Math.round(pct)}%` : "<1%";
    const row = element("button", "breakdown-item");
    row.type = "button";
    row.setAttribute("aria-label", `${meta.label}: ${formatBreakdownValue(item.val, breakdownMetric)} (${pctText})`);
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
  if (footParts.length) children.push(element("div", "breakdown-foot", footParts.join(", ")));

  container.replaceChildren(...children);
}

function renderBreakdownCards() {
  syncBreakdownToggles();
  renderSingleBreakdown($("storage-breakdown"), (s) => { lastStorageBreakdownSig = s; }, lastStorageBreakdownSig);
}

// MARK: Diagnostics & Performance Metrics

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
  if (value == null || Number.isNaN(Number(value))) return "-";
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

function fmtCompact(n) {
  const v = Number(n) || 0;
  if (v >= 1_000_000) return `${(v / 1_000_000).toFixed(1)}M`;
  if (v >= 10_000) return `${(v / 1_000).toFixed(1)}k`;
  return v.toLocaleString();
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
    if (lastUpdatedAt) updated.textContent = `Updated ${fmtClockNow(lastUpdatedAt)}`;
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
        el.textContent = "Benchmark running";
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
  if (btn) {
    btn.disabled = checking;
    btn.textContent = checking ? "Benchmarking" : "Re-run benchmark";
  }
  if (checking && !$("diag-feedback").textContent) {
    showDiagFeedback("Benchmark running", "ok", true);
  } else if (!checking && $("diag-feedback").textContent === "Benchmark running" && !feedbackTimer) {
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
  const activeBackend = payload.activeBackend ?? payload.active_backend;
  if (activeBackend !== undefined) diagLive.activeBackend = activeBackend;
  const devPref = payload.device_preference ?? payload.devicePreference;
  if (devPref !== undefined) diagLive.devicePreference = devPref;
  const hasNpu = payload.has_npu ?? payload.hasIntelNpu;
  if (hasNpu !== undefined) diagLive.hasIntelNpu = Boolean(hasNpu);
  const hasIntelGpu = payload.has_intel_gpu ?? payload.hasIntelGpu;
  if (hasIntelGpu !== undefined) diagLive.hasIntelGpu = Boolean(hasIntelGpu);
  const hasVulkan = payload.has_vulkan_gpu ?? payload.hasVulkanGpu;
  if (hasVulkan !== undefined) diagLive.hasVulkanGpu = Boolean(hasVulkan);
  const usesOv = payload.uses_openvino ?? payload.usesOpenVino;
  if (usesOv !== undefined) diagLive.usesOpenVino = Boolean(usesOv);
  const avail = payload.available_devices ?? payload.availableDevices;
  if (Array.isArray(avail)) diagLive.availableDevices = avail;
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

// Poll whenever Diagnostics tab is open and window is visible (3s focused, 6s blurred)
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
  $("diag-retry-doctor").disabled = true;
  const hcBtn = $("diag-health-check");
  if (hcBtn) {
    hcBtn.disabled = true;
    if (isHealthCheck) hcBtn.textContent = "Checking";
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
    $("diag-retry-doctor").disabled = false;
    if (hcBtn) {
      hcBtn.disabled = false;
      hcBtn.textContent = "Run health check";
    }
    if (pendingDoctorRefresh) {
      pendingDoctorRefresh = false;
      loadDiagnostics(true);
    }
  }
}

function renderDiagnosticsSkeleton() {
  lastLiveSig = "";
  lastSearchSig = "";
  lastErrorsSig = "";
  const checksSec = $("diag-checks-section");
  if (checksSec) checksSec.hidden = false;
  $("diag-checks").replaceChildren(makeSkeletonRows(3, false));
  $("diag-benchmark").replaceChildren(makeSkeletonRows(3, true));
  $("diag-live").replaceChildren(makeSkeletonRows(3, true));
  $("diag-search").replaceChildren(makeSkeletonRows(3, true));
  $("diag-indexing-speed").replaceChildren(makeSkeletonRows(2, true));
  $("diag-health").replaceChildren(...Array.from({ length: 4 }, () => {
    const card = element("div", "health-card skeleton-card");
    card.append(
      element("span", "skeleton skel-line w-40"),
      element("span", "skeleton skel-line w-75"),
      element("span", "skeleton skel-line w-60"),
    );
    return card;
  }));
  const logTail = $("diag-log-tail");
  if (logTail && !lastLogKey) {
    logTail.replaceChildren(makeLogSkeleton());
  }
}

function renderDiagnosticsFull(forceLogScroll = false) {
  renderDiagnosticsLive();
  renderHealthChecks();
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

  // Dedicated doctor error banner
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
  const intelGpu = doctor.intel_gpu || {};
  const npuProbe = npu.probe || {};
  const gpuProbe = intelGpu.probe || {};
  const ovModels = doctor.models?.intel_npu || {};
  const idx = doctor.index || {};
  const perf = doctor.performance || {};
  const activeDev = diagLive.activeDevice || doctor.active_device || perf.device || "auto";
  const checks = [];

  const ggufOk = Boolean(gguf.complete || (gguf.total > 0 && gguf.present >= gguf.total));
  const npuAvail = Boolean(npu.detected && (npuProbe.npu_available ?? npuProbe.available));
  const igpuAvail = Boolean(intelGpu.detected && (gpuProbe.gpu_available ?? gpuProbe.available ?? npuProbe.gpu_available));
  const ovModelsNeeded = npuAvail || igpuAvail || activeDev === "npu" || activeDev === "intel-gpu";
  const ovModelsOk = !ovModelsNeeded || Boolean(ovModels.complete || (ovModels.total > 0 && ovModels.present >= ovModels.total));
  const modelState = status.model?.state;
  const modelsOk = ggufOk && ovModelsOk && modelState !== "failed";
  checks.push({
    id: "models",
    label: "AI models",
    status: modelState === "failed" ? "err" : modelsOk ? "ok" : "warn",
    summary: modelState === "failed"
      ? (status.model?.message || "Model download stopped.")
      : modelsOk ? "All required model files are present and verified." : "Some model files are missing or still downloading.",
    action: modelsOk ? null : "retry_model",
  });

  const hasBench = Boolean(perf.benchmark && (perf.benchmark.npu || perf.benchmark.intel_gpu || perf.benchmark.intelGpu || perf.benchmark.gpu || perf.benchmark.cpu));
  if (perf.doubtful || !hasBench) {
    checks.push({
      id: "benchmark",
      label: "Hardware benchmark",
      status: "warn",
      summary: perf.doubtful ? "Saved benchmark looks outdated. Re-running is suggested." : "No per-device benchmark saved yet.",
      action: "rerun_speed",
    });
  } else {
    checks.push({
      id: "benchmark",
      label: "Hardware benchmark",
      status: "ok",
      summary: `Active device: ${deviceDisplayLabel(activeDev)}.`,
      action: null,
    });
  }

  const failedCount = Math.max(Number(idx.failed) || 0, issuesData.failed.total || 0);
  checks.push({
    id: "index",
    label: "Index integrity",
    status: idx.error ? "err" : failedCount > 0 ? "warn" : "ok",
    summary: idx.error
      ? String(idx.error)
      : failedCount > 0 ? `${failedCount.toLocaleString()} ${failedCount === 1 ? "file" : "files"} failed to index.` : "Index database is healthy.",
    action: idx.error ? "open_logs" : failedCount > 0 ? "retry_failed" : null,
  });

  if (status.lastError || status.hotkeyError) {
    checks.push({
      id: "runtime",
      label: "Runtime and services",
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
      label: "Retry download",
      run: async (btn) => {
        btn.disabled = true;
        btn.textContent = "Retrying";
        try {
          await invoke("retry_model_download");
          showDiagFeedback("Model download restarted", "ok");
        } catch (error) {
          fail(error);
        } finally {
          btn.disabled = false;
          btn.textContent = "Retry download";
        }
      },
    },
    restart_encoder: {
      label: "Restart encoder",
      run: async (btn) => {
        btn.disabled = true;
        btn.textContent = "Restarting";
        try {
          await invoke("restart_search_encoder");
          showDiagFeedback("Search encoder restarted", "ok");
          await loadDiagnostics(true, { silent: true });
        } catch (error) {
          fail(error);
        } finally {
          btn.disabled = false;
          btn.textContent = "Restart encoder";
        }
      },
    },
    rerun_speed: {
      label: "Re-run benchmark",
      run: () => triggerRerunBenchmark(),
    },
    retry_failed: {
      label: "Retry failed files",
      run: () => retryAllFailedFiles({ all: true }),
    },
    open_logs: {
      label: "Open logs",
      run: () => { clearProblem(); invoke("open_logs_folder").catch(fail); },
    },
  };
  return map[action] || null;
}

// Rule 06 & 13: Only badge warnings and errors (no routine "All N checks passed" or "OK" green pills, no static dots).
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
  if (errs > 0) pills.replaceChildren(makeBadge(`${errs} ${errs === 1 ? "issue" : "issues"}`, "error"));
  else if (warns > 0) pills.replaceChildren(makeBadge(`${warns} ${warns === 1 ? "warning" : "warnings"}`, "warn"));
  else pills.replaceChildren(element("span", "section-meta-text", `All ${checks.length} checks passed`));

  list.replaceChildren(...checks.map((c) => {
    const row = element("div", "check-row");
    const main = element("div", "check-main");
    const head = element("div", "check-head");
    if (c.status === "err") head.append(makeBadge("Error", "error"));
    else if (c.status === "warn") head.append(makeBadge("Warning", "warn"));
    head.append(element("span", "", c.label));
    main.append(head);
    if (c.summary) main.append(element("div", "check-summary", c.summary));
    row.append(main);
    const act = checkActionMeta(c.action);
    if (act) {
      const btn = element("button", "btn btn-sm", act.label);
      btn.type = "button";
      btn.onclick = () => act.run(btn);
      row.append(btn);
    }
    return row;
  }));
}

// MARK: Inline SVG Sparklines (Throughput & Search Latency)

function svgEl(tag, attrs = {}) {
  const el = document.createElementNS(SVG_NS, tag);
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

  svg.append(svgEl("line", {
    x1: padX, y1: H - padY, x2: W - padX, y2: H - padY,
    stroke: "var(--line-strong)", "stroke-width": 1,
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
    svg.append(svgEl("polygon", { points: areaPoints, fill: "var(--ok-bg)" }));
    svg.append(svgEl("polyline", {
      points: linePoints,
      fill: "none",
      stroke: "var(--moss)",
      "stroke-width": 1.75,
      "stroke-linejoin": "round",
      "stroke-linecap": "round",
    }));
    const [lx, ly] = coords[coords.length - 1];
    svg.append(svgEl("circle", { cx: lx.toFixed(1), cy: ly.toFixed(1), r: 3, fill: "var(--moss)" }));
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
    stroke: "var(--line-strong)", "stroke-width": 1,
  }));

  if (pts.length > 0) {
    const scaleMax = maxVal * 1.18;
    const toY = (v) => H - padY - ((v / scaleMax) * (H - padY * 2));

    if (p95Ms != null && Number(p95Ms) > 0) {
      const py = toY(Number(p95Ms));
      svg.append(svgEl("line", {
        x1: padX, y1: py.toFixed(1), x2: W - padX, y2: py.toFixed(1),
        stroke: "var(--ember)", "stroke-width": 1, "stroke-dasharray": "3 3", opacity: 0.75,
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
        stroke: "var(--line-strong)",
        "stroke-width": 1.2,
      }));
    }

    for (const c of coords) {
      const dot = svgEl("circle", {
        cx: c.x.toFixed(1),
        cy: c.y.toFixed(1),
        r: 3.1,
        fill: c.meaning ? "var(--ember)" : "var(--subtle)",
      });
      const title = svgEl("title");
      title.textContent = `${fmtMs(c.val)}${c.embedMs != null ? ` (embed ${fmtMs(c.embedMs)})` : ""}, ${c.meaning ? "Semantic" : "Keyword"}`;
      dot.append(title);
      svg.append(dot);
    }
  }

  const foot = element("div", "spark-foot");
  const legend = element("span", "spark-legend");
  const sem = element("span", "spark-legend-item");
  sem.append(element("span", "spark-swatch semantic"), document.createTextNode("Semantic"));
  const kw = element("span", "spark-legend-item");
  kw.append(element("span", "spark-swatch keyword"), document.createTextNode("Keyword"));
  legend.append(sem, kw);
  foot.append(legend, element("span", "", "-- p95"));
  container.replaceChildren(head, svg, foot);
}

function renderLiveActivity({ status, metrics }) {
  const pills = $("diag-live-pills");
  const container = $("diag-live");
  const sparkBox = $("diag-throughput-spark");

  const indexing = metrics.indexing || {};
  const cur = indexing.current;
  const fpm = indexing.filesPerMinute || 0;
  const sessionFiles = indexing.sessionFiles || 0;
  const sessionFailed = indexing.sessionFailed || 0;
  const isActivelyRunning = fpm > 0 || Boolean(cur) || status.activity === "indexing" || status.activity === "finishing";
  const uptimeText = metrics.uptimeSeconds != null ? `Up ${fmtElapsed(metrics.uptimeSeconds)}` : "";
  const curText = cur ? `${cur.name} (${cur.kind}, ${fmtElapsed(cur.elapsedSeconds)})` : (status.line || "Idle");

  const sig = JSON.stringify({
    uptimeText, isActivelyRunning, curText, fpm, sessionFiles, sessionFailed,
    kindAverages: indexing.kindAverages || null,
    helpers: diagLive.helpers || null,
    history: indexing.throughputHistory || null,
  });
  if (sig === lastLiveSig || hasSelectionInside(container)) return;
  lastLiveSig = sig;

  // Rule 13: Show .live-dot ONLY while actively running; otherwise plain muted uptime text.
  if (isActivelyRunning) {
    pills.replaceChildren(makeLiveIndicator(uptimeText || "Active"));
  } else if (uptimeText) {
    pills.replaceChildren(element("span", "section-meta-text", uptimeText));
  } else {
    pills.replaceChildren();
  }

  const rows = [
    factRow("Current activity", curText),
    factRow("Throughput (5 min)", fpm > 0
      ? `${fpm.toFixed(1)} files/min (${sessionFiles.toLocaleString()} ${sessionFiles === 1 ? "file" : "files"})`
      : `${sessionFiles.toLocaleString()} ${sessionFiles === 1 ? "file" : "files"} this session`),
  ];

  if (sessionFailed > 0) {
    rows.push(factRow("Session failed", `${sessionFailed.toLocaleString()} ${sessionFailed === 1 ? "file" : "files"}`));
  }

  const kindEntries = Object.entries(indexing.kindAverages || {});
  if (kindEntries.length) {
    const text = kindEntries
      .map(([k, v]) => `${k}: ${fmtMs(v.avgMs)} (${v.samples})`)
      .join(", ");
    rows.push(factRow("Session per-kind avg", text));
  }

  if (diagLive.helpers && typeof diagLive.helpers === "object") {
    const parts = Object.entries(diagLive.helpers)
      .filter(([, pid]) => pid != null && pid !== false)
      .map(([name, pid]) => (typeof pid === "number" ? `${name} #${pid}` : name));
    rows.push(factRow("Active helpers", parts.length ? parts.join(", ") : "None running"));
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

  // Rule 06 & 13: Only badge encoder error, live dot only while starting/warming; zero "Encoder ready" pill.
  const searchPills = $("diag-search-pills");
  if (enc.error) {
    searchPills.replaceChildren(makeBadge("Encoder error", "error"));
  } else if (enc.state === "starting" || enc.state === "warming") {
    searchPills.replaceChildren(makeLiveIndicator("Starting encoder"));
  } else {
    searchPills.replaceChildren();
  }

  // Plain text for last search (no "Semantic"/"Keyword" pill)
  const lastText = last
    ? `${last.meaning ? "Semantic" : "Keyword"}, ${fmtMs(last.totalMs)} (${fmtMs(last.embedMs)} + ${fmtMs(last.searchMs)}, ${last.hits.toLocaleString()} ${last.hits === 1 ? "hit" : "hits"})`
    : "No searches yet this session";

  const encText = enc.state === "ready" && enc.loadSeconds != null
    ? `Ready, loaded in ${Number(enc.loadSeconds).toFixed(2)} s${enc.source ? ` (${enc.source})` : ""}`
    : (enc.error ? `${enc.state}: ${enc.error}` : (enc.state || "Stopped"));

  const rows = [
    factRow("Last search", lastText),
    factRow("Avg / p95 total", search.sampleCount
      ? `${fmtMs(search.avgTotalMs)} / ${fmtMs(search.p95TotalMs)} (${(search.total || search.sampleCount).toLocaleString()} ${(search.total || search.sampleCount) === 1 ? "query" : "queries"})`
      : "-"),
    factRow("Avg / p95 embed", search.avgEmbedMs != null ? `${fmtMs(search.avgEmbedMs)} / ${fmtMs(search.p95EmbedMs)}` : "-"),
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
  pillsEl.replaceChildren();

  if (doctor.error) {
    benchBox.replaceChildren(element("div", "diag-empty", "Unavailable because the diagnostic check failed. Run Retry diagnostics above to reload saved benchmarks."));
    return;
  }

  const perf = doctor.performance || {};
  const bench = perf.benchmark;
  // Rule 06: Only badge genuine warning (no "Lower is faster", "Saved", or date pills)
  if (perf.doubtful) pillsEl.append(makeBadge("Re-check suggested", "warn"));

  const gpuLabel = isMac ? "GPU (Metal)" : "GPU (Vulkan)";
  const deviceOrder = [
    ["npu", "Intel NPU (OpenVINO)"],
    ["intel_gpu", "Intel GPU (OpenVINO)"],
    ["gpu", gpuLabel],
    ["cpu", "CPU"],
  ];
  const rowForKey = (k) => {
    if (!bench) return null;
    if (k === "intel_gpu") return bench.intel_gpu || bench.intelGpu || null;
    return bench[k] || null;
  };
  const present = bench ? deviceOrder.filter(([k]) => Boolean(rowForKey(k))) : [];
  if (!present.length) {
    benchBox.replaceChildren(element("div", "diag-empty", "No per-device benchmark saved yet. Run \"Re-run benchmark\" to compare available devices."));
    return;
  }

  const rawActiveDev = diagLive.activeDevice || doctor.active_device || perf.device || "";
  const activeKey = rawActiveDev.replace("-", "_");
  const cols = [
    { key: "text_ms", label: "Text" },
    { key: "picture_ms", label: "Picture" },
    { key: "frame_ms", label: "Frame" },
    { key: "sound_ms", label: "Audio 30s" },
  ];

  // Column min/max for proportional bars
  const bounds = {};
  for (const col of cols) {
    const vals = present.map(([k]) => Number(rowForKey(k)?.[col.key])).filter((v) => Number.isFinite(v) && v > 0);
    bounds[col.key] = vals.length ? { min: Math.min(...vals), max: Math.max(...vals) } : { min: 0, max: 0 };
  }

  const children = [];

  // Speedup callout comparing active/measured device against CPU
  const baseline = bench.cpu ? { key: "cpu", label: "CPU", data: bench.cpu } : null;
  const compareKey = present.some(([k]) => k === activeKey) ? activeKey : present[0][0];
  const compareLabel = deviceOrder.find(([k]) => k === compareKey)?.[1] || compareKey;
  const compareData = rowForKey(compareKey);
  if (baseline && compareKey !== "cpu" && compareData) {
    const gains = [];
    if (compareData.picture_ms > 0 && baseline.data.picture_ms > 0) {
      const ratio = baseline.data.picture_ms / compareData.picture_ms;
      if (ratio >= 1.15) gains.push(`${ratio.toFixed(1)}x faster on pictures`);
    }
    if (compareData.text_ms > 0 && baseline.data.text_ms > 0) {
      const ratio = baseline.data.text_ms / compareData.text_ms;
      if (ratio >= 1.15) gains.push(`${ratio.toFixed(1)}x faster on text`);
    }
    if (compareData.sound_ms > 0 && baseline.data.sound_ms > 0 && gains.length < 2) {
      const ratio = baseline.data.sound_ms / compareData.sound_ms;
      if (ratio >= 1.15) gains.push(`${ratio.toFixed(1)}x faster on audio`);
    }
    if (gains.length) {
      const callout = element("div", "bench-callout");
      const verb = compareKey === activeKey ? "is active" : "measured";
      callout.append(iconSvg("bolt", 16), document.createTextNode(`${compareLabel} ${verb}: ${gains.join(" and ")} than CPU.`));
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
    const rowData = rowForKey(devKey);
    const isActive = devKey === activeKey;
    const tr = document.createElement("tr");
    if (isActive) tr.className = "active";

    const devTd = document.createElement("td");
    const devWrap = element("span", "bench-dev");
    devWrap.append(document.createTextNode(label));
    if (isActive) devWrap.append(element("span", "bench-active-note", "(active)"));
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
      ? "-"
      : `${Number(rowData.load_s).toFixed(2)} s`;
    tr.append(element("td", "", loadVal));
    tbody.append(tr);
  }
  table.append(tbody);
  wrap.append(table);
  children.push(wrap);

  // Footer with cosine agreements: plain text when >= 0.95, .badge-warn ONLY when < 0.95 (Rule 06/13).
  const agreementItems = [];
  const pushAgreement = (label, rawVal) => {
    if (rawVal == null) return;
    const v = Number(rawVal);
    if (!Number.isFinite(v)) return;
    const text = `${label} vs CPU cosine ${v.toFixed(4)}`;
    agreementItems.push(v < 0.95 ? makeBadge(text, "warn") : element("span", "bench-agreement-text", text));
  };
  pushAgreement("Intel NPU", bench.npu_agreement ?? bench.npuAgreement);
  pushAgreement("Intel GPU", bench.intel_gpu_agreement ?? bench.intelGpuAgreement);
  pushAgreement("GPU", bench.gpu_agreement ?? bench.gpuAgreement);

  if (agreementItems.length || bench.measured_at) {
    const foot = element("div", "bench-foot");
    const leftGroup = element("div", "bench-agreements");
    leftGroup.append(...agreementItems);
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
    box.replaceChildren(element("div", "diag-empty", "Unavailable because the diagnostic check failed."));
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
    row.append(track, element("span", "speed-val", `${fmtMs(item.ms_per_unit)} avg (${unitLabel})`));
    return row;
  });
  box.replaceChildren(...rows);
}

// Rule 06: Health cards only render a badge when `badge` is a genuine exception (warn/error).
function healthCard(title, badge, mainText, detailText, progress = null) {
  const card = element("div", "health-card");
  const top = element("div", "health-top");
  top.append(element("span", "health-title", title));
  if (badge) top.append(badge);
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
    pillsEl.replaceChildren(makeBadge("Check failed", "error"));
    grid.replaceChildren(
      healthCard("Models", makeBadge("Unavailable", "error"), "Unavailable (doctor check failed)", "Run Retry diagnostics above to verify model files."),
      healthCard("OpenVINO runtime", makeBadge("Unavailable", "error"), "Unavailable (doctor check failed)", "OpenVINO probe could not run."),
      healthCard("FFmpeg and FFprobe", makeBadge("Unavailable", "error"), "Unavailable (doctor check failed)", "Media tool status unknown."),
      healthCard("Index database", makeBadge("Unavailable", "error"), "Unavailable (doctor check failed)", "Database health could not be inspected."),
    );
    return;
  }

  // Plain metadata summary (no platform/RAM/disk pills, Rule 06)
  const metaParts = [];
  if (doctor.platform) metaParts.push(doctor.platform);
  if (doctor.memory_bytes) metaParts.push(`${bytes(doctor.memory_bytes)} RAM`);
  if (doctor.disk_free_bytes) metaParts.push(`${bytes(doctor.disk_free_bytes)} free`);
  pillsEl.replaceChildren(metaParts.length ? element("span", "section-meta-text", metaParts.join(", ")) : document.createTextNode(""));

  const npu = doctor.npu || {};
  const intelGpu = doctor.intel_gpu || {};
  const npuProbe = npu.probe || {};
  const gpuProbe = intelGpu.probe || {};
  const gguf = doctor.models?.gguf || {};
  const ovModels = doctor.models?.intel_npu || {};
  const idx = doctor.index || {};
  const ffmpeg = doctor.tools?.ffmpeg;
  const ffprobe = doctor.tools?.ffprobe;
  const hasAnyOvHardware = Boolean(npu.detected || intelGpu.detected);

  // 1. Models card
  const ggufOk = Boolean(gguf.complete || (gguf.total > 0 && gguf.present >= gguf.total));
  const npuAvail = Boolean(npu.detected && (npuProbe.npu_available ?? npuProbe.available));
  const igpuAvail = Boolean(intelGpu.detected && (gpuProbe.gpu_available ?? gpuProbe.available ?? npuProbe.gpu_available));
  const ovModelsNeeded = npuAvail || igpuAvail;
  const ovModelsOk = !ovModelsNeeded || Boolean(ovModels.complete || (ovModels.total > 0 && ovModels.present >= ovModels.total));
  const modelsOk = ggufOk && ovModelsOk;
  const modelsMain = `${gguf.present || 0}/${gguf.total || 0} GGUF`
    + (hasAnyOvHardware ? `, ${ovModels.present || 0}/${ovModels.total || 0} OpenVINO ONNX` : "");
  const missingList = [...(gguf.missing || []), ...(hasAnyOvHardware ? (ovModels.missing || []) : [])];
  const partialList = [...(gguf.partial || []), ...(hasAnyOvHardware ? (ovModels.partial || []) : [])];
  let modelsDetail = bytes((gguf.bytes || 0) + (hasAnyOvHardware ? (ovModels.bytes || 0) : 0)) + " on disk";
  if (partialList.length) modelsDetail = `In progress: ${partialList.slice(0, 2).join(", ")}`;
  else if (missingList.length) modelsDetail = `Missing: ${missingList.slice(0, 3).join(", ")}${missingList.length > 3 ? ` (+${missingList.length - 3} more)` : ""}`;

  const modelsCard = healthCard(
    "Models",
    modelsOk ? null : makeBadge("Incomplete", "warn"),
    modelsMain,
    modelsDetail,
  );

  // 2. OpenVINO Runtime card (generalized for BOTH Intel GPU and Intel NPU; no invented stage-count fallback, Rule 19)
  let ovBadge = null, ovMain = "", ovDetail = "", ovProg = null;
  if (!hasAnyOvHardware) {
    ovMain = "No Intel NPU or Intel GPU detected";
    const vulkanList = Array.isArray(doctor.vulkan_gpus) ? doctor.vulkan_gpus : [];
    if (vulkanList.length) {
      const names = vulkanList.map((g) => (typeof g === "string" ? g : g.name)).filter(Boolean);
      ovDetail = names.length ? `Vulkan GPU: ${names.join(", ")}` : "Using GPU (Vulkan) via llama.cpp.";
    } else {
      ovDetail = doctor.llama_has_gpu ? "Using GPU or CPU via llama.cpp." : "Using CPU via llama.cpp.";
    }
  } else {
    const hwParts = [];
    const issueParts = [];
    if (npu.detected) {
      const npuLabel = npuProbe.npu_name || npu.name || "Intel NPU";
      hwParts.push(npuAvail ? `NPU: ${npuLabel}` : `NPU: ${npuLabel} (unavailable)`);
      if (!npuAvail) issueParts.push(npu.access_error || npuProbe.error || "Intel NPU unavailable");
    }
    if (intelGpu.detected) {
      const igpuLabel = gpuProbe.gpu_name || npuProbe.gpu_name || intelGpu.name || "Intel GPU";
      hwParts.push(igpuAvail ? `GPU: ${igpuLabel}` : `GPU: ${igpuLabel} (unavailable)`);
      if (!igpuAvail) {
        issueParts.push(intelGpu.access_error || gpuProbe.gpu_error || gpuProbe.error || npuProbe.gpu_error || "Intel GPU unavailable");
      }
    }

    const ovVersion = npuProbe.openvino_version || gpuProbe.openvino_version;
    ovMain = hwParts.join("; ") + (ovVersion ? ` (OpenVINO ${ovVersion})` : "");

    if (!npuAvail && !igpuAvail) {
      ovBadge = makeBadge("Unavailable", "warn");
      ovDetail = issueParts.join("; ") || "OpenVINO probe reported no usable Intel device.";
    } else {
      if (issueParts.length) ovBadge = makeBadge("Partial", "warn");
      // Prefer active device's cache stats when present, otherwise whichever detected device has cache metadata
      const activeDev = diagLive.activeDevice || doctor.active_device || "";
      const cacheSrc = (activeDev === "intel-gpu" && intelGpu.detected) ? intelGpu
        : (activeDev === "npu" && npu.detected) ? npu
        : (npuAvail ? npu : intelGpu);
      const cached = Array.isArray(cacheSrc.cached_stages) ? cacheSrc.cached_stages.length : 0;
      const expected = Number(cacheSrc.expected_stages_count) || 0;
      const missingStages = Array.isArray(cacheSrc.missing_stages) ? cacheSrc.missing_stages : [];
      const detailParts = [];
      if (expected > 0) {
        ovProg = { pct: Math.round((100 * cached) / expected), warn: cached < expected };
        detailParts.push(`Compiled cache: ${cached}/${expected} stages (${bytes(cacheSrc.cache_bytes || 0)})`);
      } else if (cached > 0) {
        detailParts.push(`Compiled cache: ${cached} stages (${bytes(cacheSrc.cache_bytes || 0)})`);
      }
      if (missingStages.length) {
        detailParts.push(`uncompiled: ${missingStages.slice(0, 3).join(", ")}`);
      }
      if (issueParts.length) detailParts.push(issueParts.join("; "));
      ovDetail = detailParts.join(", ") || "OpenVINO runtime ready.";
    }
  }
  const ovCard = healthCard("OpenVINO runtime", ovBadge, ovMain, ovDetail, ovProg);

  // 3. FFmpeg and FFprobe card
  const mediaOk = Boolean(ffmpeg && ffprobe);
  const mediaPartial = Boolean(ffmpeg || ffprobe) && !mediaOk;
  const mediaCard = healthCard(
    "FFmpeg and FFprobe",
    mediaOk ? null : makeBadge(mediaPartial ? "Partial" : "Missing", "warn"),
    mediaOk ? "Audio and video indexing enabled" : mediaPartial ? "Partially available" : "Audio and video disabled",
    ffmpeg ? shown(ffmpeg) : "Install FFmpeg to index audio recordings and videos.",
  );

  // 4. Index database card
  let idxBadge = null, idxMain = "", idxDetail = "";
  if (idx.error) {
    idxBadge = makeBadge("Error", "error");
    idxMain = "Could not open index database";
    idxDetail = String(idx.error);
  } else if (!idx.exists) {
    idxMain = "No index database yet";
    idxDetail = "Created automatically once you choose folders to index.";
  } else {
    const hasStopped = Boolean(idx.stopped_file?.path);
    if (hasStopped) idxBadge = makeBadge("Warning", "warn");
    idxMain = `${bytes(idx.bytes || 0)}, ${idx.vector_source || "empty"}`;
    const details = [`${(idx.vectors || 0).toLocaleString()} vectors`];
    if (idx.unfinished_files) details.push(`${idx.unfinished_files.toLocaleString()} long ${idx.unfinished_files === 1 ? "file" : "files"} finishing`);
    if (idx.failed) details.push(`${idx.failed.toLocaleString()} failed`);
    if (hasStopped) details.push(`Watchdog: ${nameOf(idx.stopped_file.path)}`);
    idxDetail = details.join(", ");
  }
  const indexCard = healthCard("Index database", idxBadge, idxMain, idxDetail);

  grid.replaceChildren(modelsCard, ovCard, mediaCard, indexCard);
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
  summary.replaceChildren(element("span", "", `Recent errors (${errs.length})`));
  list.replaceChildren(...errs.map((err) => {
    const item = element("div", "diag-err-item");
    item.append(
      element("span", "diag-err-clock", err.clock || "--:--"),
      element("span", "diag-err-source", err.source || "app"),
      element("span", "diag-err-msg", err.message || ""),
    );
    return item;
  }));
  list.scrollTop = prevScroll;
}

// MARK: Live Failed & Skipped Files Inspector + 1-Click Retry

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
  renderIssuesInspector();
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
    retryAllBtn.textContent = retryingAllFailed ? "Retrying" : (issuesRoot ? "Retry folder failed" : "Retry all failed");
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
        const btn = element("button", "reason-chip" + (active ? " active" : ""), `${reason} (${count.toLocaleString()})`);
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

  // Bug #4: Match default empty reason to the active tab ("skipped" vs "unreadable")
  const defaultReason = issuesTab === "skipped" ? "skipped" : "unreadable";
  const q = issuesQuery.trim().toLowerCase();
  const filtered = rawFiles.filter((item) => {
    if (issuesRoot && bucket.fallback && (!item.path || !pathInsideRoot(item.path, issuesRoot))) {
      return false;
    }
    if (issuesReasonFilter && (item.detail || defaultReason) !== issuesReasonFilter) return false;
    if (q) {
      const hay = `${item.name || ""} ${item.path || ""} ${item.detail || ""} ${item.kind || ""}`.toLowerCase();
      if (!hay.includes(q)) return false;
    }
    return true;
  });

  // Rule 06: No routine "None" green pill; only badge failed count as warning, otherwise plain muted text.
  if (pillsSlot) {
    if (total === 0) {
      pillsSlot.replaceChildren();
    } else if (issuesTab === "failed") {
      const label = rawFiles.length < total
        ? `Showing ${filtered.length} of ${total.toLocaleString()}`
        : filtered.length !== rawFiles.length
          ? `${filtered.length} matching of ${total.toLocaleString()}`
          : `${total.toLocaleString()} failed`;
      pillsSlot.replaceChildren(makeBadge(label, "warn"));
    } else {
      const label = rawFiles.length < total
        ? `Showing ${filtered.length} of ${total.toLocaleString()}`
        : filtered.length !== rawFiles.length
          ? `${filtered.length} matching of ${total.toLocaleString()}`
          : `${total.toLocaleString()} ${total === 1 ? "file" : "files"}`;
      pillsSlot.replaceChildren(element("span", "section-meta-text", label));
    }
  }

  if (loadingIssues && !rawFiles.length) {
    list.replaceChildren(makeSkeletonRows(3, true));
    return;
  }

  if (!filtered.length) {
    const emptyMsg = total === 0
      ? (issuesTab === "failed" ? "No failed files. Everything indexed cleanly." : "No skipped files recorded.")
      : (bucket.fallback && issuesTab === "skipped"
        ? `${total.toLocaleString()} skipped ${total === 1 ? "file" : "files"} in index (start search service to inspect individual paths).`
        : "No files match the current filter.");
    list.replaceChildren(element("div", "empty", emptyMsg));
    return;
  }

  const revealLabel = isWindows ? "Show in Explorer" : "Show in Files";
  const rows = filtered.map((item) => {
    const row = element("div", "issue-row" + (item.path ? " row-item clickable" : ""));
    const main = element("div", "issue-main");
    const title = element("div", "issue-title");
    title.append(element("span", "", item.name || (item.path ? nameOf(item.path) : "Unknown file")));

    // Rule 06: Plain secondary metadata instead of muted kind/size pills.
    const metaParts = [];
    if (item.kind) metaParts.push(item.kind);
    if (item.size > 0) metaParts.push(bytes(item.size));
    if (metaParts.length) title.append(element("span", "issue-meta", metaParts.join(", ")));
    main.append(title);

    if (item.path) {
      const pEl = element("div", "issue-path", shown(item.path));
      pEl.title = shown(item.path);
      main.append(pEl);
    }
    const reasonText = item.detail || defaultReason;
    main.append(element("div", "issue-reason" + (issuesTab === "skipped" ? " skipped" : ""), reasonText));

    const actions = element("div", "issue-actions");
    if (item.path) {
      const revealFile = () => { clearProblem(); invoke("reveal", { path: item.path }).catch(fail); };
      // Rule 08: Full-row click reveals file while keeping explicit action buttons on the right.
      row.onclick = (event) => {
        if (event.target.closest("button") || hasTextSelection()) return;
        revealFile();
      };
      const revealBtn = element("button", "btn btn-sm", revealLabel);
      revealBtn.type = "button";
      revealBtn.onclick = (event) => {
        event.stopPropagation();
        revealFile();
      };
      actions.append(revealBtn);
    }
    if (issuesTab === "failed" && item.path) {
      const busy = retryingFilePaths.has(item.path) || retryingAllFailed;
      const retryBtn = element("button", "btn btn-sm", busy ? "Retrying" : "Retry file");
      retryBtn.type = "button";
      retryBtn.disabled = busy;
      retryBtn.onclick = (event) => {
        event.stopPropagation();
        retrySingleFile(item.path);
      };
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

// MARK: Live-Tailing Log Viewer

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
    meta.textContent = entry?.exists ? `0 lines, ${bytes(entry.bytes || 0)}` : "Not created yet";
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
    meta.textContent = `${suffix}, ${bytes(entry.bytes || 0)}`;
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
    showDiagFeedback("Redacted log copied", "ok");
  } catch (error) {
    fail(error);
  } finally {
    renderLogTail(false);
  }
};

// MARK: Diagnostics Toolbar & Card Header Actions

$("diag-health-check")?.addEventListener("click", () => {
  clearProblem();
  loadDiagnostics(true, { fromHealthCheck: true });
  pollMetricsOnce();
});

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
    showDiagFeedback("Diagnostics copied", "ok");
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
    showDiagFeedback("Benchmark running", "ok", true);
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
    part(kinds.code, "code file", "code files"),
  ].filter(Boolean).join(", ");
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

function syncDeviceSwitchingFromState(isChecking, modelState, activeDevice) {
  if (!deviceSwitching) return;
  if (isChecking || modelState === "downloading" || isOpenVinoSetupState(modelState)) {
    deviceSwitchSawBusy = true;
    return;
  }
  if (modelState === "failed") {
    deviceSwitching = false;
    deviceSwitchSawBusy = false;
    deviceSwitchTarget = null;
    return;
  }
  // Bug #13c: Only clear deviceSwitching once we observed the busy cycle or the active device settled to our target.
  const targetMatched = Boolean(deviceSwitchTarget && deviceSwitchTarget !== "auto" && activeDevice === deviceSwitchTarget);
  if (modelState === "ready" && (deviceSwitchSawBusy || targetMatched)) {
    deviceSwitching = false;
    deviceSwitchSawBusy = false;
    deviceSwitchTarget = null;
  }
}

function applyStateEvent(payload) {
  const before = info.state || {};
  info.state = payload || {};
  diagLive.status = info.state;
  const isChecking = info.state.measuring !== undefined ? Boolean(info.state.measuring) : Boolean(info.speed_checking);
  if (info.state.measuring !== undefined) {
    diagLive.speedChecking = isChecking;
    info.speed_checking = isChecking;
  }
  const wasSwitching = deviceSwitching;
  syncDeviceSwitchingFromState(isChecking, info.state.model?.state, info.activeDevice || diagLive.activeDevice);
  if (wasSwitching !== deviceSwitching) {
    renderDeviceInfo(deviceSwitching);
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
    if (activeTab === "storage") loadBreakdown();
    if (activeTab === "diagnostics") loadIssues();
  }

  // The code index's progress isn't in the state: its folders are asked again while the tab is up.
  const counts = info.state.searchable !== before.searchable || info.state.pending !== before.pending;
  const load = activeTab === "folders" && counts ? loadSummaries : activeTab === "code" ? loadCodeSummaries : null;
  if (load && !summariesTimer) {
    summariesTimer = setTimeout(() => { summariesTimer = null; load(); }, 2000);
  }
}

async function refresh() {
  const seq = ++refreshSeq;
  const nextInfo = await invoke("settings_info");
  if (seq !== refreshSeq) return; // Bug #13a: discard stale out-of-order settings_info response

  const wasInitialized = initialized;
  info = nextInfo || {};
  initialized = true;

  // Bug #13b: replay any live "state" event buffered before initial settings_info resolved
  if (!wasInitialized && bufferedStateEvent) {
    const buffered = bufferedStateEvent;
    bufferedStateEvent = null;
    info.state = buffered;
  }

  const checking = info.speed_checking !== undefined ? Boolean(info.speed_checking) : Boolean(info.state?.measuring);
  info.speed_checking = checking;
  diagLive.speedChecking = checking;
  syncDeviceSwitchingFromState(checking, info.state?.model?.state, info.activeDevice);

  if (info.activeDevice !== undefined) diagLive.activeDevice = info.activeDevice;
  if (info.activeBackend !== undefined) diagLive.activeBackend = info.activeBackend;
  if (info.devicePreference !== undefined) diagLive.devicePreference = info.devicePreference;
  if (info.hasIntelNpu !== undefined) diagLive.hasIntelNpu = Boolean(info.hasIntelNpu);
  if (info.hasIntelGpu !== undefined) diagLive.hasIntelGpu = Boolean(info.hasIntelGpu);
  if (info.hasVulkanGpu !== undefined) diagLive.hasVulkanGpu = Boolean(info.hasVulkanGpu);
  if (info.usesOpenVino !== undefined) diagLive.usesOpenVino = Boolean(info.usesOpenVino);
  if (Array.isArray(info.availableDevices)) diagLive.availableDevices = info.availableDevices;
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
  if (activeTab === "diagnostics" && diagDoctorLoaded) {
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
  if (!initialized) {
    bufferedStateEvent = payload || {};
    return;
  }
  applyStateEvent(payload);
});

tauri.event.listen("speed", ({ payload }) => {
  deviceSwitching = false;
  deviceSwitchSawBusy = false;
  deviceSwitchTarget = null;
  diagLive.speedChecking = false;
  info.speed_checking = false;
  if (info.state) info.state.measuring = false;
  syncBenchmarkButton();
  renderDeviceInfo(false);
  if (payload && payload.error) {
    showDiagFeedback("Benchmark failed", "error");
    fail(`Benchmark failed: ${payload.error}`);
  } else {
    showDiagFeedback("Benchmark updated", "ok");
  }
  refresh().catch(() => {});
  if (activeTab === "diagnostics" || diagDoctorLoaded) {
    loadDiagnostics(true);
  }
});

// Support switching tabs when open_settings({ tab }) focuses an already-open Settings window.
tauri.event.listen("settings-tab", ({ payload }) => {
  const tab = typeof payload === "string" ? payload : payload?.tab;
  if (tab) showTab(tab);
});

window.addEventListener("hashchange", () => {
  const hashTab = location.hash.replace(/^#/, "").trim();
  if (hashTab) showTab(hashTab);
});

async function start() {
  const asked = new URLSearchParams(location.search).get("tab") || location.hash.replace(/^#/, "").trim();
  applyVisibleTab(asked || "general", false);
  if (activeTab === "diagnostics") renderDiagnosticsSkeleton();
  try {
    await refresh();
  } catch (error) {
    fail(`Could not load settings: ${error}`);
  }
  // Debug runs (--debug-settings): the page is up.
  if (info.debug) {
    invoke("debug_report", { report: { settings: true, hotkey: info.hotkey, openAtLogin: info.openAtLogin,
                                       canOpenAtLogin: info.canOpenAtLogin, folders: info.folders } }).catch(() => {});
  }
  if (activeTab === "diagnostics") {
    if (!diagDoctorLoaded && !loadingDoctor) loadDiagnostics(false);
    loadIssues();
    startMetricsPolling(true);
  }
}

start();
