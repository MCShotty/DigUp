// DigUp's shell for Windows and Linux (tried out on the Mac first): the tray icon, the hotkey, the search panel, the
// window, and the setup and settings windows. The work is DigUp's helper, `digup`, run as processes speaking JSON lines
// (helper.rs): `search-service` answers the panel and the window, `index-service` keeps the index current,
// `download-model` fetches the model, `estimate` sizes up folders. The Mac app (Sources/DigUpApp) is the reference for
// behavior.
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod clipboard;
mod code;
mod editors;
mod helper;
mod history;
mod hotkey;
mod hours;
mod launch;
mod metrics;
mod moments;
mod options;
mod settings;
mod status;
mod tray_icon;
mod updates;
mod watcher;
mod wayland;
mod windows_apps;
mod windows_settings;

use helper::{IndexService, Launch, ModelDownload, SearchService};
use hotkey::Method;
use options::{Options, DEFAULT_HOTKEY};
use serde_json::{json, Value};
use settings::Settings;
use status::Status;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::time::{Duration, Instant, SystemTime};
use tauri::menu::{Menu, MenuItem, PredefinedMenuItem};
use tauri::tray::{MouseButton, MouseButtonState, TrayIconBuilder, TrayIconEvent};
use tauri::{AppHandle, Emitter, LogicalSize, Manager, PhysicalPosition, State, WebviewUrl, WebviewWindowBuilder, WindowEvent, Wry};
use tauri_plugin_autostart::ManagerExt;
use tauri_plugin_dialog::DialogExt;
use tauri_plugin_global_shortcut::{GlobalShortcutExt, Shortcut, ShortcutState};
use watcher::FolderWatcher;

const PANEL_WIDTH: f64 = 780.0;
/// The panel's window, under one name or the other: made anew when the person turns centering on or off.
const PANEL: &str = "panel";
const CENTERED_PANEL: &str = "panel-centered";
const FIELD_HEIGHT: f64 = 56.0;
/// The window's label.
const WINDOW: &str = "main";
/// Total size of pinned GGUF models (`ModelFiles.totalBytes` in ModelFiles.swift).
const GGUF_MODEL_BYTES: u64 = 309_855_456 + 554_821_024;
/// Additional size of pinned OpenVINO ONNX models downloaded on Intel NPU / Intel GPU PCs (`ModelFiles.IntelNPU.all`).
const INTEL_NPU_MODEL_BYTES: u64 = 32_170_510 + 273_296_384 + 713_465 + 713_467 + 713_473 + 713_476 + 713_476
    + 671_026_176 + 121_269 + 121_271 + 295_154_176 + 240_579;
/// Expected OpenVINO worker runtime tag (`RUNTIME_TAG` in `digup_npu_worker.py` / `IntelNPU.swift`).
const EXPECTED_OPENVINO_RUNTIME: &str = "openvino-intel-npu-v2";
/// TTL for cached `digup doctor --json` output (refreshed on demand or after device/benchmark changes).
const DOCTOR_CACHE_TTL: Duration = Duration::from_secs(60);
/// Hard wall-clock timeout for a single `digup doctor --json` invocation.
const DOCTOR_TIMEOUT: Duration = Duration::from_secs(35);
/// TTL for cached `dir_size(models)` computation (invalidated on model download/file events).
const MODELS_SIZE_CACHE_TTL: Duration = Duration::from_secs(30);
/// Coalescing window for high-rate indexing/download progress updates.
const CHANGED_COALESCE_INTERVAL: Duration = Duration::from_millis(120);

fn expected_model_bytes(uses_openvino: bool) -> u64 {
    if uses_openvino { GGUF_MODEL_BYTES + INTEL_NPU_MODEL_BYTES } else { GGUF_MODEL_BYTES }
}

/// Canonical `activeBackend` value for UI/IPC (`"openvino" | "vulkan" | "metal" | "cpu"`).
fn active_backend_for(
    active_device: Option<&str>,
    device_pref: &str,
    has_npu: bool,
    has_intel_gpu: bool,
    has_vulkan_gpu: bool,
    is_macos: bool,
) -> &'static str {
    let target = active_device.or_else(|| (device_pref != "auto" && !device_pref.is_empty()).then_some(device_pref));
    match target {
        Some("npu" | "intel-gpu") => "openvino",
        Some("gpu") => if is_macos { "metal" } else { "vulkan" },
        Some("cpu") => "cpu",
        _ => {
            if is_macos {
                "metal"
            } else if has_npu || has_intel_gpu {
                "openvino"
            } else if has_vulkan_gpu {
                "vulkan"
            } else {
                "cpu"
            }
        }
    }
}

/// Whether initial setup / model download will fetch OpenVINO runtime + ONNX models.
fn setup_uses_openvino(effective_device: Option<&str>, has_npu: bool, has_intel_gpu: bool) -> bool {
    match effective_device {
        Some("npu" | "intel-gpu") => true,
        Some("gpu" | "cpu") => false,
        _ => has_npu || has_intel_gpu,
    }
}

/// Dynamic device dropdown options (`[{ id, label, backend }]`) for Settings → General.
fn build_available_devices(
    has_npu: bool,
    has_intel_gpu: bool,
    has_vulkan_gpu: bool,
    is_macos: bool,
    current_pref: &str,
) -> Vec<Value> {
    let mut devices = vec![json!({"id": "auto", "label": "Automatic", "backend": "auto"})];
    if has_npu || current_pref == "npu" {
        devices.push(json!({"id": "npu", "label": "Intel NPU (OpenVINO)", "backend": "openvino"}));
    }
    if has_intel_gpu || current_pref == "intel-gpu" {
        devices.push(json!({"id": "intel-gpu", "label": "Intel GPU (OpenVINO)", "backend": "openvino"}));
    }
    if is_macos {
        devices.push(json!({"id": "gpu", "label": "GPU (Metal)", "backend": "metal"}));
    } else if has_vulkan_gpu || current_pref == "gpu" {
        devices.push(json!({"id": "gpu", "label": "GPU (Vulkan)", "backend": "vulkan"}));
    }
    devices.push(json!({"id": "cpu", "label": "CPU", "backend": "cpu"}));
    devices
}

/// Pending search or Find Similar handoff from Quick Panel to Search Window.
#[derive(Clone, Debug)]
struct WindowSearch {
    query: String,
    kind: Option<String>,
    similar_path: Option<String>,
    similar_segment_id: Option<i64>,
    similar_code: Option<bool>,
}

impl WindowSearch {
    fn to_value(&self) -> Value {
        json!({
            "query": self.query,
            "kind": self.kind,
            "similarPath": self.similar_path,
            "similarSegmentId": self.similar_segment_id,
            "similarCode": self.similar_code,
        })
    }
}

/// Last values pushed to native tray menu items & tooltip so unchanged fields don't trigger DBusMenu churn.
#[derive(Clone, Debug, Default, PartialEq)]
struct TrayMenuState {
    status_text: String,
    tooltip: String,
    index_enabled: Option<bool>,
    pause_text: String,
    pause_enabled: Option<bool>,
    timed_pause_enabled: Option<bool>,
}

/// Quantized tray icon visual state used to deduplicate icon redraws before invoking `tray_icon::for_status(...)`.
#[derive(Clone, Copy, Debug, PartialEq)]
struct TrayVisual {
    paused: bool,
    held: bool,
    error: bool,
    step: Option<u8>,
    update: bool,
}

impl TrayVisual {
    fn from_snapshot(snapshot: &Value) -> (TrayVisual, Option<f64>) {
        let paused = snapshot["paused"] == true;
        let held = snapshot["heldUntil"].is_string();
        let error = snapshot["activity"] == "failed" || snapshot.pointer("/model/state") == Some(&json!("failed"));
        let update = !snapshot["update"].is_null();
        let progress = snapshot["progress"].as_f64().filter(|p| p.is_finite());
        let step = if paused || held || error {
            None
        } else {
            progress.map(|p| {
                let raw = (p.clamp(0.0, 1.0) * 24.0).round() as u8;
                if p > 0.0 && raw == 0 {
                    1
                } else if p < 1.0 && raw >= 24 {
                    23
                } else {
                    raw.min(24)
                }
            })
        };
        (TrayVisual { paused, held, error, step, update }, progress)
    }
}

/// Coalescing state for high-frequency `changed_coalesced()` calls.
#[derive(Debug, Default)]
struct ChangedCoalesce {
    last_sent: Option<Instant>,
    scheduled: bool,
}

/// Consolidated state for speed checks so claim, supersede, rerun, and finish transitions are atomic (no lost wakeups).
#[derive(Debug, Default)]
struct SpeedState {
    measuring: bool,
    rerun: bool,
    gen: u64,
}

#[derive(Debug, PartialEq, Eq)]
enum SpeedFinish {
    Rerun(u64),
    Done { superseded: bool },
}

impl SpeedState {
    fn try_claim(&mut self, force: bool) -> Option<u64> {
        if self.measuring {
            if force {
                self.rerun = true;
                self.gen = self.gen.wrapping_add(1);
            }
            None
        } else {
            self.measuring = true;
            self.rerun = false;
            self.gen = self.gen.wrapping_add(1);
            Some(self.gen)
        }
    }

    fn supersede_without_rerun(&mut self) {
        self.rerun = false;
        self.gen = self.gen.wrapping_add(1);
    }

    fn finish(&mut self, my_gen: u64, allow_rerun: bool) -> SpeedFinish {
        let superseded = self.gen != my_gen;
        if self.rerun && allow_rerun {
            self.measuring = true;
            self.rerun = false;
            self.gen = self.gen.wrapping_add(1);
            SpeedFinish::Rerun(self.gen)
        } else {
            self.measuring = false;
            self.rerun = false;
            SpeedFinish::Done { superseded }
        }
    }

    fn abort(&mut self) {
        self.measuring = false;
        self.rerun = false;
    }
}

#[derive(Default)]
struct Watchers {
    main: Option<FolderWatcher>,
    code: Option<FolderWatcher>,
}

enum UiUpdate {
    Changed,
    StatusOverride(String),
    Shutdown,
}

type DoctorFlightSlot = Arc<(Mutex<Option<Value>>, Condvar)>;

/// What the commands and events share.
struct Shell {
    options: Options,
    settings: Mutex<Settings>,
    /// Serializes `Settings` clone -> save -> commit so concurrent edits never lose updates or race on `.bak`.
    settings_save: Mutex<()>,
    settings_path: PathBuf,
    /// Persisted Recent Searches & Pinned Files (F4).
    history: Mutex<history::History>,
    /// Serializes `History` save + commit + `"history-changed"` broadcast order.
    history_save: Mutex<()>,
    history_path: PathBuf,
    /// How the panel's shortcut reaches DigUp on this desktop (hotkey.rs).
    shortcut: Method,
    /// The desktop places windows itself (GTK on Wayland), so the panel sits where it puts it unless the person has it
    /// centered (Settings): its window then fills the screen and the page places the panel (wayland.rs).
    wayland: bool,
    /// The panel's window now: PANEL, or CENTERED_PANEL when it fills the screen.
    panel_label: Mutex<&'static str>,
    search: SearchService,
    index: IndexService,
    model: ModelDownload,
    /// Instant Windows `.exe` / Start Menu / Registry app catalog (background-refreshed on Windows).
    apps: Arc<windows_apps::AppCatalog>,
    /// The model for the setup window and the tray: {"state": "checking|downloading|waiting|ready|failed", …}.
    model_state: Mutex<Value>,
    /// Set only when `download-model` actually downloaded, unpacked, or failed/retried files so a clean startup check
    /// does not kill a warm `search-service`.
    models_changed: AtomicBool,
    /// What indexing is doing, from the index helper's events (status.rs).
    status: Mutex<Status>,
    /// Live search/indexing performance telemetry and recent errors (metrics.rs).
    metrics: Mutex<metrics::Metrics>,
    /// Monotonic invalidation counter preventing stale in-flight `doctor` runs from repopulating `doctor_cache`.
    doctor_gen: AtomicU64,
    /// Cached `digup doctor --json` output with timestamp (60s TTL; cleared on device switch / benchmark).
    doctor_cache: Mutex<Option<(Instant, Value)>>,
    /// Singleflight slot deduplicating concurrent fresh `digup doctor --json` invocations (tagged with `doctor_gen`).
    doctor_flight: Mutex<Option<(u64, DoctorFlightSlot)>>,
    /// Cached `costs.json` active device keyed by file mtime so 2 s `metrics_snapshot` polls avoid disk reads.
    active_device_cache: Mutex<Option<(Option<SystemTime>, Option<String>)>>,
    /// Cached `dir_size(models)` with 30 s TTL (invalidated on model download events).
    models_size_cache: Mutex<Option<(Instant, u64)>>,
    /// Serializes watcher teardown + rebuild so stale tasks never destroy newer watchers.
    watcher_lifecycle: Mutex<()>,
    watchers: Mutex<Watchers>,
    /// Serializes `folders` IPC requests sent to `search-service` so stale updates cannot arrive out of order.
    folders_ipc_lock: tokio::sync::Mutex<()>,
    /// User folder roots already registered in `asset_protocol_scope` (avoids redundant `allow_directory` calls).
    allowed_asset_roots: Mutex<Vec<String>>,
    /// Monotonic generation counters guarding async watcher rebuilds, folder/code switches, and pause/resume races.
    watch_gen: AtomicU64,
    folders_gen: AtomicU64,
    pause_gen: AtomicU64,
    /// The tray menu's lines: status, Search… (kept to sync accelerator), Index Now, Pause/Resume, and timed presets.
    status_item: Mutex<Option<MenuItem<Wry>>>,
    search_item: Mutex<Option<MenuItem<Wry>>>,
    index_item: Mutex<Option<MenuItem<Wry>>>,
    pause_item: Mutex<Option<MenuItem<Wry>>>,
    pause_30_item: Mutex<Option<MenuItem<Wry>>>,
    pause_120_item: Mutex<Option<MenuItem<Wry>>>,
    /// Cached tray text/enabled/tooltip values to skip redundant native menu/D-Bus writes.
    tray_menu_state: Mutex<TrayMenuState>,
    /// The tray's menu, and the waiting update's line in it with a line under it (while one waits).
    tray_menu: Mutex<Option<Menu<Wry>>>,
    update_item: Mutex<Option<(MenuItem<Wry>, PredefinedMenuItem<Wry>)>>,
    /// In-app updates (updates.rs).
    updates: updates::Updates,
    /// What the tray icon shows now: redrawn only when that changes.
    tray_visual: Mutex<Option<TrayVisual>>,
    /// Whether something draws the tray icon (Linux: a StatusNotifier host on the bus), and when that was last asked.
    #[allow(dead_code)]
    tray_host: Mutex<Option<(bool, std::time::Instant)>>,
    /// Single serialized worker channel for tray mutations, D-Bus host probes, and `"state"` event broadcasts.
    ui_tx: Mutex<Option<std::sync::mpsc::Sender<UiUpdate>>>,
    /// Timestamp when the panel was last hidden (debounces `tray_click == "panel"` blur-hide -> click-up bounce).
    last_hidden: Mutex<Option<Instant>>,
    /// Coalesces rapid `changed_coalesced()` updates during high-rate indexing/download bursts.
    changed_coalesce: Mutex<ChangedCoalesce>,
    /// When the search service last reloaded the index (while indexing, at most every few seconds).
    reloaded: Mutex<Instant>,
    /// When the index helper's watchdog ended it lately (on a file whose reading ran away).
    watchdog_stops: Mutex<Vec<Instant>>,
    /// When the index helper exited unexpectedly (non-zero crash), for bounded self-healing retries.
    crash_stops: Mutex<Vec<Instant>>,
    /// The window's size inside its frame, as its page last reported it (GTK's own counts its title bar and shadow).
    window_inner: Mutex<Option<(f64, f64)>>,
    /// True once `window.js` has called `window_info()` and registered its `"window-search"` listener.
    window_ready: AtomicBool,
    /// A search or similar-files handoff from the panel to the window: taken when the window opens.
    window_search: Mutex<Option<WindowSearch>>,
    /// Debug runs with setup: the panel's query waits until the first index is in.
    debug_query_sent: AtomicBool,
    /// Quit was chosen: no helper starts again (an index event arriving meanwhile would start the search service).
    quitting: AtomicBool,
    /// Wakes async background timers (`watch_hours`, `updates::start`) immediately on exit; `timers_gen` guarantees
    /// superseded timers exit even if `quitting` flips back to `false` during failed-update recovery.
    shutdown_notify: Arc<tokio::sync::Notify>,
    timers_gen: AtomicU64,
    /// True while Settings or Setup has temporarily unregistered the global shortcut for shortcut recording.
    hotkey_held: AtomicBool,
    /// Serializes `set_device_preference` and `rerun_speed_check` so concurrent switches never interleave.
    reconfig_lock: tokio::sync::Mutex<()>,
    /// True while switching compute devices (blocks concurrent `run_index` while helpers stop and restart).
    reconfiguring: AtomicBool,
    /// Consolidated speed-check state (`measuring`, `rerun`, `gen`) under one mutex.
    speed: Mutex<SpeedState>,
    /// User explicitly switched compute device in Settings: skip the 60 s quiet wait on the next speed check.
    device_switch: AtomicBool,
    /// The model download was run once more after it ended without a final word (model_event).
    model_rerun: AtomicBool,
    /// Folder estimates running (setup's list): the speed check waits for them, for the same reason.
    estimating: AtomicUsize,
    /// Monotonic generation counters for folder removal pruning (`--prune`): completed only on `"pruned"` / `"sync"`.
    prune_gen: AtomicU64,
    pruned_gen: AtomicU64,
    logs: PathBuf,
}

impl Shell {
    /// Serializes a settings mutation + atomic disk save, committing to in-memory `Settings` ONLY if `save()` succeeds.
    fn update_settings_sync<R>(&self, mutate: impl FnOnce(&mut Settings) -> R) -> Result<R, String> {
        self.update_settings_with_prune_sync(|settings| (false, mutate(settings)))
    }

    /// Like `update_settings_sync`, and if the closure requests a prune (`mark_prune == true`), persists
    /// `settings.needs_prune = true` and bumps `prune_gen` atomically *while still holding `settings_save`* so
    /// `index_event`'s async `needs_prune` clearer cannot race in between.
    fn update_settings_with_prune_sync<R>(&self, mutate: impl FnOnce(&mut Settings) -> (bool, R)) -> Result<R, String> {
        let _save_guard = self.settings_save.lock().unwrap();
        let mut candidate = self.settings.lock().unwrap().clone();
        let (should_prune, out) = mutate(&mut candidate);
        if should_prune {
            candidate.needs_prune = true;
        }
        candidate
            .save(&self.settings_path)
            .map_err(|error| format!("can't save the settings: {error}"))?;
        *self.settings.lock().unwrap() = candidate;
        if should_prune {
            self.mark_prune();
        }
        Ok(out)
    }

    fn is_measuring(&self) -> bool {
        self.speed.lock().unwrap().measuring
    }

    fn mark_prune(&self) {
        self.prune_gen.fetch_add(1, Ordering::SeqCst);
    }

    fn needs_prune(&self) -> bool {
        self.prune_gen.load(Ordering::SeqCst) > self.pruned_gen.load(Ordering::SeqCst)
    }

    fn complete_prune(&self, generation: u64) -> bool {
        let was_needed = self.needs_prune();
        self.pruned_gen.fetch_max(generation, Ordering::SeqCst);
        was_needed && !self.needs_prune()
    }

    fn folders_from(&self, settings: &Settings) -> Vec<String> {
        if !self.options.roots.is_empty() {
            return self.options.roots.iter().map(|root| root.display().to_string()).collect();
        }
        settings.folders.clone()
    }

    fn code_folders_from(&self, settings: &Settings) -> Vec<String> {
        if !self.options.code_roots.is_empty() {
            return self.options.code_roots.iter().map(|root| root.display().to_string()).collect();
        }
        settings.code_folders.clone()
    }

    fn helper_env_from(&self, settings: &Settings) -> Vec<(String, String)> {
        let mut env: Vec<(String, String)> =
            self.options.models.iter().map(|models| ("DIGUP_MODELS".to_string(), models.display().to_string())).collect();
        if let Some(device) = settings.effective_device() {
            env.push(("DIGUP_DEVICE".to_string(), device.to_string()));
        }
        env
    }
}

/// Runs a settings mutation + disk save off the UI/async thread under `settings_save`, committing only on success.
pub(crate) async fn update_settings<R: Send + 'static>(
    shell: &Arc<Shell>,
    mutate: impl FnOnce(&mut Settings) -> R + Send + 'static,
) -> Result<R, String> {
    let shell = shell.clone();
    tokio::task::spawn_blocking(move || shell.update_settings_sync(mutate))
        .await
        .map_err(|error| error.to_string())?
}

/// Runs a settings mutation + disk save off the UI/async thread, atomically marking `needs_prune` and bumping
/// `prune_gen` under `settings_save` when the closure returns `(true, out)`.
async fn update_settings_with_prune<R: Send + 'static>(
    shell: &Arc<Shell>,
    mutate: impl FnOnce(&mut Settings) -> (bool, R) + Send + 'static,
) -> Result<R, String> {
    let shell = shell.clone();
    tokio::task::spawn_blocking(move || shell.update_settings_with_prune_sync(mutate))
        .await
        .map_err(|error| error.to_string())?
}

/// Serializes history mutation + disk save + `"history-changed"` emit off the UI/async thread.
async fn update_history<R: Send + 'static>(
    app: &AppHandle,
    shell: &Arc<Shell>,
    mutate: impl FnOnce(&mut history::History) -> (bool, R) + Send + 'static,
) -> Result<(R, Value), String> {
    let shell = shell.clone();
    let app = app.clone();
    tokio::task::spawn_blocking(move || -> Result<(R, Value), String> {
        let _save_guard = shell.history_save.lock().unwrap();
        let mut candidate = shell.history.lock().unwrap().clone();
        let (modified, out) = mutate(&mut candidate);
        if modified {
            candidate
                .save(&shell.history_path)
                .map_err(|error| format!("can't save history: {error}"))?;
            *shell.history.lock().unwrap() = candidate.clone();
        }
        let value = candidate.to_value();
        if modified {
            let _ = app.emit("history-changed", value.clone());
        }
        Ok((out, value))
    })
    .await
    .map_err(|error| error.to_string())?
}

fn invalidate_doctor_cache(shell: &Shell) {
    shell.doctor_gen.fetch_add(1, Ordering::SeqCst);
    *shell.doctor_cache.lock().unwrap() = None;
    *shell.doctor_flight.lock().unwrap() = None;
}

impl Shell {

    /// The folders searched: the launch arguments' in dev runs, else the settings'.
    fn folders(&self) -> Vec<String> {
        if !self.options.roots.is_empty() {
            return self.options.roots.iter().map(|root| root.display().to_string()).collect();
        }
        self.settings.lock().unwrap().folders.clone()
    }

    /// Code search's folders: the launch arguments' in dev runs, else the settings'.
    fn code_folders(&self) -> Vec<String> {
        if !self.options.code_roots.is_empty() {
            return self.options.code_roots.iter().map(|root| root.display().to_string()).collect();
        }
        self.settings.lock().unwrap().code_folders.clone()
    }

    fn is_set_up(&self) -> bool {
        !self.options.roots.is_empty() || self.settings.lock().unwrap().set_up
    }

    fn hotkey(&self) -> String {
        let chosen = self.settings.lock().unwrap().hotkey.clone();
        self.options.hotkey.clone().unwrap_or(if chosen.is_empty() { DEFAULT_HOTKEY.to_string() } else { chosen })
    }

    /// The shortcut as people read it: the desktop's, once DigUp's is there (it may have been changed there).
    fn hotkey_text(&self) -> String {
        #[cfg(target_os = "linux")]
        match self.shortcut {
            Method::Gnome => {
                if let Some(binding) = hotkey::gnome::binding() {
                    return hotkey::gnome::shown(&binding);
                }
            }
            Method::Kde => {
                if let Some(key) = hotkey::kde::current() {
                    return key;
                }
            }
            _ => {}
        }
        shortcut_text(&self.hotkey())
    }

    /// A background helper (indexing, the download), below the person's own programs for the processor.
    /// `download-model`: fetches what's missing of the model, verifies what's there, says done.
    fn download_launch(&self) -> Launch {
        let mut download = vec!["download-model".to_string()];
        if let Some(models) = &self.options.models {
            download.extend(["--to".to_string(), models.display().to_string()]);
        }
        self.launch(download, "model.log")
    }

    /// What every helper gets: where the model is, and `DIGUP_DEVICE` when the person picked a specific device.
    fn helper_env(&self) -> Vec<(String, String)> {
        let settings = self.settings.lock().unwrap();
        self.helper_env_from(&settings)
    }

    fn launch(&self, args: Vec<String>, log: &str) -> Launch {
        Launch {
            program: self.options.helper.clone(),
            args,
            env: self.helper_env(),
            log: Some(self.logs.join(log)),
            background: true,
        }
    }

    fn index_arguments(&self) -> Vec<String> {
        self.options.index.iter().flat_map(|index| ["--index".to_string(), index.display().to_string()]).collect()
    }

    /// Arguments for `search-service` matching the current settings/options (kept in sync via `SearchService::set_args`).
    fn search_args(&self) -> Vec<String> {
        let settings = self.settings.lock().unwrap().clone();
        let mut args = vec!["search-service".to_string()];
        args.extend(self.index_arguments());
        args.extend(folder_arguments(&settings, &self.code_folders_from(&settings)));
        args.extend(self.folders_from(&settings));
        args
    }

    /// `index-service` for the folders as they are now, plus the prune generation if `--prune` was requested.
    fn index_launch(&self) -> (Launch, Option<u64>) {
        let settings = self.settings.lock().unwrap().clone();
        let generation = self.prune_gen.load(Ordering::SeqCst);
        let wants_prune = generation > self.pruned_gen.load(Ordering::SeqCst);
        let mut args = vec!["index-service".to_string(), "--backfill".to_string()];
        if wants_prune {
            args.push("--prune".into());
        }
        args.extend(self.index_arguments());
        args.extend(folder_arguments(&settings, &self.code_folders_from(&settings)));
        args.extend(self.folders_from(&settings));
        let launch = Launch {
            program: self.options.helper.clone(),
            args,
            env: self.helper_env_from(&settings),
            log: Some(self.logs.join("index.log")),
            background: true,
        };
        (launch, wants_prune.then_some(generation))
    }

    /// Where the code index is (deleted when code search is turned off).
    fn code_index_files(&self) -> Vec<PathBuf> {
        let Some(index) = self.options.index_folder() else { return Vec::new() };
        ["", "-wal", "-shm"].iter().map(|end| index.join(format!("code.sqlite{end}"))).collect()
    }

    fn model_ready(&self) -> bool {
        self.model_state.lock().unwrap()["state"] == "ready"
    }

    /// The panel sits centered in a window that fills the screen (Settings, on Wayland only).
    fn centers_panel(&self) -> bool {
        self.wayland && self.settings.lock().unwrap().center_panel
    }

    /// A dev run: its own index, folders or settings file. It leaves alone what an installed DigUp keeps outside its
    /// settings (the entry that opens it at login, GNOME's shortcut), which would otherwise point at the dev build.
    fn dev_run(&self) -> bool {
        self.options.index.is_some() || !self.options.roots.is_empty() || self.options.settings.is_some()
    }

    /// DigUp may open at login: not on a Mac (the DigUp app has its own login item) and not in a dev run.
    fn opens_at_login(&self) -> bool {
        !cfg!(target_os = "macos") && !self.dev_run()
    }

    /// What the pages show about indexing and the model (status.rs). Locks `settings`, `model_state`, `status`, and
    /// `updates` strictly one at a time to prevent lock-order inversions.
    fn snapshot(&self) -> Value {
        let (has_folders, has_code) = {
            let settings = self.settings.lock().unwrap();
            let folders = !self.folders_from(&settings).is_empty();
            let code = !self.code_folders_from(&settings).is_empty();
            (folders || code, code)
        };
        let model = self.model_state.lock().unwrap().clone();
        let mut snapshot = self.status.lock().unwrap().snapshot(has_folders, &model);
        snapshot["hasCode"] = json!(has_code);
        snapshot["update"] = self.updates.snapshot();
        snapshot
    }
}

/// Clears active indexing indicators in `status` and `metrics` whenever `index-service` is stopped intentionally.
fn clear_index_active(shell: &Shell) {
    shell.status.lock().unwrap().clear_active();
    shell.metrics.lock().unwrap().clear_current_file();
}

/// What both helpers are told besides the folders: what's skipped in them, and code search's folders.
fn folder_arguments(settings: &Settings, code_folders: &[String]) -> Vec<String> {
    let mut args = Vec::new();
    for folder in &settings.skipped {
        args.extend(["--exclude".to_string(), folder.clone()]);
    }
    for extension in &settings.skip_types {
        args.extend(["--exclude-ext".to_string(), extension.clone()]);
    }
    for folder in code_folders {
        args.extend(["--code-root".to_string(), folder.clone()]);
    }
    for folder in &settings.code_skipped {
        args.extend(["--code-exclude".to_string(), folder.clone()]);
    }
    args
}

// MARK: Commands

/// Returns true when `query` contains any unquoted inline file-scoped operator (including `-ext:`, `-in:`, `-folder:`,
/// `-kind:`, `-type:`, `after:`, `since:`, `before:`, `until:`, `larger:`, `smaller:`, `size:`).
fn has_inline_file_operator(query: &str) -> bool {
    let mut tokens = Vec::new();
    let mut current = String::new();
    let mut quote_char: Option<char> = None;
    for ch in query.chars() {
        if let Some(active) = quote_char {
            current.push(ch);
            if ch == active {
                quote_char = None;
            }
        } else if ch == '"' || (ch == '\'' && current.contains(':')) {
            quote_char = Some(ch);
            current.push(ch);
        } else if ch.is_whitespace() {
            if !current.is_empty() {
                tokens.push(std::mem::take(&mut current));
            }
        } else {
            current.push(ch);
        }
    }
    if !current.is_empty() {
        tokens.push(current);
    }
    let mut queue = std::collections::VecDeque::from(tokens);
    while let Some(token) = queue.pop_front() {
        if token.starts_with('"') || token.starts_with("-\"") {
            continue;
        }
        let Some((raw_key, raw_val)) = token.split_once(':') else {
            continue;
        };
        let unquoted_val = raw_val
            .strip_prefix('"')
            .and_then(|s| s.strip_suffix('"'))
            .or_else(|| raw_val.strip_prefix('\'').and_then(|s| s.strip_suffix('\'')))
            .unwrap_or(raw_val)
            .trim();
        if unquoted_val.is_empty() {
            continue;
        }
        let (negated, key_str) = match raw_key.strip_prefix('-') {
            Some(rest) => (true, rest),
            None => (false, raw_key),
        };
        match key_str.to_ascii_lowercase().as_str() {
            "code" if !negated => {
                let low = unquoted_val.to_ascii_lowercase();
                if !matches!(low.as_str(), "true" | "1" | "yes" | "false" | "0" | "no") {
                    queue.push_front(raw_val.to_string());
                }
            }
            "ext" | "in" | "folder" | "kind" | "type" => return true,
            "after" | "since" | "before" | "until" | "larger" | "smaller" | "size" if !negated => {
                return true;
            }
            _ => {}
        }
    }
    false
}

/// Attaches non-empty pinned file paths from `history` onto a `search` request when `pinned_paths` isn't already set.
fn attach_pinned_paths(request: &mut Value, pinned: &[history::PinnedFile]) {
    if request.get("pinned_paths").is_some_and(|v| !v.is_null()) {
        return;
    }
    let paths: Vec<String> = pinned
        .iter()
        .filter(|item| !item.path.is_empty())
        .map(|item| item.path.clone())
        .collect();
    if !paths.is_empty() {
        request["pinned_paths"] = json!(paths);
    }
}

/// Returns true when structured file filters, exclusions, inline file-scoped operators, or a non-relevance sort are
/// active without explicitly asking for apps or settings, so local Windows App/Settings hits don't pollute file results.
fn should_skip_local_search(request: &Value, query: &str, kinds: Option<&[String]>) -> bool {
    if query.trim().is_empty() {
        return true;
    }
    let has_array = |key: &str| request.get(key).and_then(Value::as_array).is_some_and(|a| !a.is_empty());
    let has_ext = has_array("ext");
    let has_excluded = has_array("excluded_kinds") || has_array("excluded_ext") || has_array("excluded_folders");
    let has_folder = request.get("folder").and_then(Value::as_str).is_some_and(|s| !s.is_empty());
    let has_date = request.get("modified_after").is_some_and(|v| !v.is_null())
        || request.get("modified_before").is_some_and(|v| !v.is_null());
    let has_size = request.get("min_size").is_some_and(|v| !v.is_null())
        || request.get("max_size").is_some_and(|v| !v.is_null());
    let non_default_sort = request
        .get("sort")
        .and_then(Value::as_str)
        .is_some_and(|s| !s.is_empty() && s != "relevance");
    let has_inline_op = has_inline_file_operator(query);
    if !(has_ext || has_excluded || has_folder || has_date || has_size || non_default_sort || has_inline_op) {
        return false;
    }
    let explicit_local = kinds.is_some_and(|k| k.iter().any(|x| x == "app" || x == "setting"));
    !explicit_local
}

/// The panel's and the window's questions for `search-service` (merged with instant Windows Apps & Settings on Windows).
#[tauri::command]
async fn ask(shell: State<'_, Arc<Shell>>, mut request: Value) -> Result<Value, String> {
    let op = request.get("op").and_then(Value::as_str).unwrap_or_default().to_string();
    if ![
        "search",
        "similar",
        "embed_ahead",
        "text",
        "render",
        "prewarm",
        "status",
        "summaries",
        "file_info",
        "failed_files",
        "skipped_files",
        "breakdown",
        "record_open",
    ]
    .contains(&op.as_str())
    {
        return Err(format!("not a question the panel asks: {op}"));
    }
    if op == "search" {
        let pinned = shell.history.lock().unwrap().pinned.clone();
        attach_pinned_paths(&mut request, &pinned);
    }
    let started = Instant::now();
    if op == "search" && request.get("code").and_then(Value::as_bool) != Some(true) {
        let query = request.get("q").and_then(Value::as_str).unwrap_or_default().to_string();
        let kinds: Option<Vec<String>> = request
            .get("kinds")
            .and_then(Value::as_array)
            .map(|arr| arr.iter().filter_map(Value::as_str).map(String::from).collect());
        let skip_local = should_skip_local_search(&request, &query, kinds.as_deref());
        let want_apps = cfg!(windows) && !skip_local && kinds.as_ref().map_or(true, |k| k.iter().any(|x| x == "app"));
        let want_settings = cfg!(windows) && !skip_local && kinds.as_ref().map_or(true, |k| k.iter().any(|x| x == "setting"));
        let want_files = kinds
            .as_ref()
            .map_or(true, |k| k.iter().any(|x| x != "app" && x != "setting"));

        if !want_files {
            let mut local_hits = Vec::new();
            if want_apps {
                local_hits.extend(shell.apps.search(&query, 40));
            }
            if want_settings {
                local_hits.extend(windows_settings::search(&query, 40));
            }
            local_hits.sort_by(|a, b| {
                let sa = a.get("score").and_then(Value::as_f64).unwrap_or(0.0);
                let sb = b.get("score").and_then(Value::as_f64).unwrap_or(0.0);
                sb.partial_cmp(&sa).unwrap_or(std::cmp::Ordering::Equal)
            });
            let count = local_hits.len();
            let mut counts_by_kind = serde_json::Map::new();
            let apps_count = local_hits.iter().filter(|h| h["kind"] == "app").count();
            let settings_count = local_hits.iter().filter(|h| h["kind"] == "setting").count();
            if apps_count > 0 {
                counts_by_kind.insert("app".into(), json!(apps_count));
            }
            if settings_count > 0 {
                counts_by_kind.insert("setting".into(), json!(settings_count));
            }
            let reply = json!({
                "hits": local_hits,
                "strong": count,
                "total_matches": count,
                "counts_by_kind": Value::Object(counts_by_kind),
                "meaning": true,
            });
            if !query.trim().is_empty() {
                shell.metrics.lock().unwrap().record_search(&reply, started.elapsed().as_millis() as u64);
            }
            return Ok(reply);
        }

        // Overlap Windows local App & Settings lookup with `search-service` IPC so Swift embeds/searches in parallel.
        let (file_reply, local_hits) = if want_apps || want_settings {
            let apps = shell.apps.clone();
            let q_local = query.clone();
            let local_task = tokio::task::spawn_blocking(move || {
                let mut hits = Vec::new();
                if want_apps {
                    hits.extend(apps.search(&q_local, 6));
                }
                if want_settings {
                    hits.extend(windows_settings::search(&q_local, 6));
                }
                hits
            });
            let file_reply = shell.search.ask(request).await;
            let local_res = local_task.await;
            (file_reply, local_res.unwrap_or_default())
        } else {
            (shell.search.ask(request).await, Vec::new())
        };

        if let Ok(ref reply) = file_reply {
            if !query.trim().is_empty() {
                shell.metrics.lock().unwrap().record_search(reply, started.elapsed().as_millis() as u64);
            }
        }
        if local_hits.is_empty() {
            return file_reply;
        }
        return Ok(merge_local_hits(file_reply, local_hits));
    }
    let non_empty_query = op == "similar"
        || !request.get("q").and_then(Value::as_str).unwrap_or_default().trim().is_empty();
    let reply = shell.search.ask(request).await;
    if (op == "search" || op == "similar") && non_empty_query {
        if let Ok(ref value) = reply {
            shell.metrics.lock().unwrap().record_search(value, started.elapsed().as_millis() as u64);
        }
    }
    reply
}

fn merge_local_hits(file_reply: Result<Value, String>, mut local_hits: Vec<Value>) -> Value {
    local_hits.sort_by(|a, b| {
        let sa = a.get("score").and_then(Value::as_f64).unwrap_or(0.0);
        let sb = b.get("score").and_then(Value::as_f64).unwrap_or(0.0);
        sb.partial_cmp(&sa).unwrap_or(std::cmp::Ordering::Equal)
    });
    let mut strong_apps = 0u64;
    let mut strong_settings = 0u64;
    for hit in &local_hits {
        if hit.get("score").and_then(Value::as_f64).unwrap_or(0.0) >= 0.75 {
            match hit.get("kind").and_then(Value::as_str) {
                Some("app") => strong_apps += 1,
                Some("setting") => strong_settings += 1,
                _ => {}
            }
        }
    }
    match file_reply {
        Ok(mut reply) => {
            let file_hits = reply.get("hits").and_then(Value::as_array).cloned().unwrap_or_default();
            let file_strong = reply
                .get("strong")
                .and_then(Value::as_u64)
                .map(|n| n as usize)
                .unwrap_or(file_hits.len())
                .min(file_hits.len());
            let (strong_files, weaker_files) = file_hits.split_at(file_strong);
            let mut top_local = Vec::new();
            let mut mid_local = Vec::new();
            let mut weak_local = Vec::new();
            for hit in local_hits {
                let score = hit.get("score").and_then(Value::as_f64).unwrap_or(0.0);
                if score >= 0.90 {
                    top_local.push(hit);
                } else if score >= 0.75 {
                    mid_local.push(hit);
                } else {
                    weak_local.push(hit);
                }
            }
            let added_strong = (top_local.len() + mid_local.len()) as u64;
            let strong_total = top_local.len() + strong_files.len() + mid_local.len();
            let mut merged = Vec::with_capacity(strong_total + weaker_files.len() + weak_local.len());
            merged.extend(top_local);
            merged.extend_from_slice(strong_files);
            merged.extend(mid_local);
            merged.extend_from_slice(weaker_files);
            merged.extend(weak_local);
            reply["hits"] = Value::Array(merged);
            reply["strong"] = json!(strong_total);
            if let Some(total) = reply.get("total_matches").and_then(Value::as_u64) {
                reply["total_matches"] = json!(total.saturating_add(added_strong));
            }
            if let Some(counts) = reply.get_mut("counts_by_kind").and_then(Value::as_object_mut) {
                if strong_apps > 0 {
                    let prev = counts.get("app").and_then(Value::as_u64).unwrap_or(0);
                    counts.insert("app".to_string(), json!(prev.saturating_add(strong_apps)));
                }
                if strong_settings > 0 {
                    let prev = counts.get("setting").and_then(Value::as_u64).unwrap_or(0);
                    counts.insert("setting".to_string(), json!(prev.saturating_add(strong_settings)));
                }
            }
            reply
        }
        Err(_) => {
            let strong = local_hits
                .iter()
                .take_while(|hit| hit.get("score").and_then(Value::as_f64).unwrap_or(0.0) >= 0.75)
                .count();
            let mut counts_by_kind = serde_json::Map::new();
            if strong_apps > 0 {
                counts_by_kind.insert("app".into(), json!(strong_apps));
            }
            if strong_settings > 0 {
                counts_by_kind.insert("setting".into(), json!(strong_settings));
            }
            json!({
                "hits": local_hits,
                "strong": strong,
                "total_matches": strong,
                "counts_by_kind": Value::Object(counts_by_kind),
                "meaning": false,
            })
        }
    }
}

/// F2: Instant multimodal semantic neighbor search via `search-service` `"similar"` op.
#[tauri::command]
#[allow(clippy::too_many_arguments)]
async fn find_similar(
    shell: State<'_, Arc<Shell>>,
    path: String,
    segment_id: Option<i64>,
    code: Option<bool>,
    kinds: Option<Vec<String>>,
    ext: Option<Vec<String>>,
    folder: Option<String>,
    modified_after: Option<f64>,
    modified_before: Option<f64>,
    sort: Option<String>,
    limit: Option<u32>,
) -> Result<Value, String> {
    let mut req = json!({ "op": "similar", "path": path });
    if let Some(id) = segment_id {
        req["segment_id"] = json!(id);
    }
    if let Some(is_code) = code {
        req["code"] = json!(is_code);
    }
    if let Some(k) = kinds {
        req["kinds"] = json!(k);
    }
    if let Some(e) = ext {
        req["ext"] = json!(e);
    }
    if let Some(f) = folder {
        req["folder"] = json!(f);
    }
    if let Some(after) = modified_after.filter(|v| v.is_finite()) {
        req["modified_after"] = json!(after);
    }
    if let Some(before) = modified_before.filter(|v| v.is_finite()) {
        req["modified_before"] = json!(before);
    }
    if let Some(s) = sort {
        req["sort"] = json!(s);
    }
    if let Some(lim) = limit {
        req["limit"] = json!(lim);
    }
    let started = Instant::now();
    let reply = shell.search.ask(req).await;
    if let Ok(ref value) = reply {
        shell.metrics.lock().unwrap().record_search(value, started.elapsed().as_millis() as u64);
    }
    reply
}

/// F5: Live Failed Files Inspector backed by `search-service` `"failed_files"`.
#[tauri::command]
async fn list_failed_files(
    shell: State<'_, Arc<Shell>>,
    code: Option<bool>,
    root: Option<String>,
    kind: Option<String>,
    limit: Option<u32>,
    offset: Option<u32>,
) -> Result<Value, String> {
    let mut req = json!({ "op": "failed_files" });
    if let Some(is_code) = code {
        req["code"] = json!(is_code);
    }
    if let Some(r) = root {
        req["root"] = json!(r);
    }
    if let Some(k) = kind {
        req["kind"] = json!(k);
    }
    if let Some(l) = limit {
        req["limit"] = json!(l);
    }
    if let Some(o) = offset {
        req["offset"] = json!(o);
    }
    shell.search.ask(req).await
}

const RETRY_PATH_CHUNK_ITEMS: usize = 64;
const RETRY_PATH_CHUNK_CHARS: usize = 24_000;

/// Splits `paths` into chunks bounded by both `max_items` and estimated CLI length (`--path "<p>"`), always making
/// forward progress with at least one item per chunk.
fn chunk_retry_paths(paths: &[String], max_items: usize, max_chars: usize) -> Vec<&[String]> {
    if paths.is_empty() {
        return Vec::new();
    }
    let cap_items = max_items.max(1);
    let mut chunks = Vec::new();
    let mut start = 0usize;
    let mut cur_chars = 0usize;
    for (idx, path) in paths.iter().enumerate() {
        // Reserve room for ` --path "..."` quoting overhead on Windows.
        let item_cost = path.len().saturating_add(12);
        let count = idx - start;
        if count > 0 && (count >= cap_items || cur_chars.saturating_add(item_cost) > max_chars) {
            chunks.push(&paths[start..idx]);
            start = idx;
            cur_chars = 0;
        }
        cur_chars = cur_chars.saturating_add(item_cost);
    }
    chunks.push(&paths[start..]);
    chunks
}

fn build_retry_failed_args(
    is_code: bool,
    root: Option<&str>,
    paths: &[String],
    index_args: &[String],
) -> Vec<String> {
    let mut args = vec!["retry-failed".to_string(), "--json".to_string()];
    if is_code {
        args.push("--code".to_string());
    }
    if let Some(r) = root {
        args.push("--root".to_string());
        args.push(r.to_string());
    }
    for path in paths {
        args.push("--path".to_string());
        args.push(path.clone());
    }
    args.extend(index_args.iter().cloned());
    args
}

fn normalize_retry_root(root: Option<String>) -> Result<Option<String>, String> {
    match root {
        None => Ok(None),
        Some(raw) => {
            let trimmed = raw.trim();
            if trimmed.is_empty() {
                Err("Root path cannot be empty.".to_string())
            } else {
                Ok(Some(trimmed.to_string()))
            }
        }
    }
}

/// F5: Requeues specific failed files, all failed files under `root`, or all failed files via `digup retry-failed --json`,
/// chunking large `paths` lists to stay safely under Windows' 32,767-char `CreateProcessW` command-line limit.
#[tauri::command]
async fn retry_failed_files(
    app: AppHandle,
    shell: State<'_, Arc<Shell>>,
    paths: Option<Vec<String>>,
    root: Option<String>,
    code: Option<bool>,
) -> Result<Value, String> {
    let is_code = code == Some(true);
    let helper = shell.options.helper.clone();
    let index_args = shell.index_arguments();
    let env = shell.helper_env();
    let root = normalize_retry_root(root)?;
    let paths: Vec<String> = paths
        .unwrap_or_default()
        .into_iter()
        .filter(|p| !p.is_empty())
        .collect();
    let reply = tokio::task::spawn_blocking(move || {
        let run_batch = |batch_root: Option<&str>, batch_paths: &[String]| -> Result<u64, String> {
            let mut command = helper::command(&helper);
            command.args(build_retry_failed_args(is_code, batch_root, batch_paths, &index_args));
            command.envs(env.iter().cloned());
            let (status, stdout) = helper::run_with_timeout(command, Duration::from_secs(15))?;
            let parsed = String::from_utf8_lossy(&stdout)
                .lines()
                .filter_map(|line| serde_json::from_str::<Value>(line).ok())
                .last();
            if !status.success() {
                let err = parsed
                    .as_ref()
                    .and_then(|v| v.get("error").and_then(Value::as_str))
                    .map(String::from)
                    .unwrap_or_else(|| format!("retry-failed exited {status}"));
                return Err(err);
            }
            Ok(parsed
                .as_ref()
                .and_then(|v| v.get("requeued").and_then(Value::as_u64))
                .unwrap_or(0))
        };

        let mut total_requeued = 0u64;
        if paths.is_empty() {
            total_requeued = run_batch(root.as_deref(), &[])?;
        } else {
            let chunks = chunk_retry_paths(&paths, RETRY_PATH_CHUNK_ITEMS, RETRY_PATH_CHUNK_CHARS);
            for (idx, chunk) in chunks.into_iter().enumerate() {
                let batch_root = if idx == 0 { root.as_deref() } else { None };
                total_requeued = total_requeued.saturating_add(run_batch(batch_root, chunk)?);
            }
        }
        Ok::<Value, String>(json!({ "ok": true, "requeued": total_requeued, "code": is_code }))
    })
    .await
    .map_err(|error| error.to_string())??;

    invalidate_doctor_cache(&shell);
    if is_code {
        sync_code(&app);
    } else {
        run_index(&app);
    }
    changed(&app);
    Ok(reply)
}

/// F6: Visual Index Breakdown merging `search-service` `"breakdown"` with cached disk storage sizes.
#[tauri::command]
async fn index_breakdown(shell: State<'_, Arc<Shell>>, include_code: Option<bool>) -> Result<Value, String> {
    let req = json!({
        "op": "breakdown",
        "include_code": include_code.unwrap_or(true),
    });
    let mut reply = shell.search.ask(req).await?;
    let shell_bg = shell.inner().clone();
    let disk = tokio::task::spawn_blocking(move || storage(&shell_bg))
        .await
        .map_err(|error| error.to_string())?;
    if let Some(obj) = reply.as_object_mut() {
        obj.insert("models_bytes".to_string(), disk["modelsBytes"].clone());
        if !obj.contains_key("index_bytes") {
            obj.insert("index_bytes".to_string(), disk["indexBytes"].clone());
        }
        if !obj.contains_key("code_bytes") {
            obj.insert("code_bytes".to_string(), disk["codeBytes"].clone());
        }
    }
    Ok(reply)
}

struct EstimateGuard(Arc<Shell>);

impl Drop for EstimateGuard {
    fn drop(&mut self) {
        self.0.estimating.fetch_sub(1, Ordering::SeqCst);
    }
}

/// What indexing these folders would take, one answer per folder (`digup estimate --json`): files by kind, the first
/// pass's seconds, the rest of long files, subfolders. For setup.
#[tauri::command]
async fn estimate(shell: State<'_, Arc<Shell>>, folders: Vec<String>, code: Option<bool>) -> Result<Vec<Value>, String> {
    if folders.is_empty() {
        return Ok(Vec::new());
    }
    let helper = shell.options.helper.clone();
    // Code folders: what the code index would read in them (its time and size, repository by repository).
    let code = if code == Some(true) { vec!["--code".to_string()] } else { Vec::new() };
    // The index's costs.json: what indexing costs on this computer, once it has indexed enough.
    let index = shell.index_arguments();
    shell.estimating.fetch_add(1, Ordering::SeqCst);
    let _guard = EstimateGuard(shell.inner().clone());
    let answers = tauri::async_runtime::spawn_blocking(move || {
        let mut command = helper::command(&helper);
        command.arg("estimate").args(&folders).args(&index).args(&code).arg("--json");
        let (status, stdout) = helper::run_with_timeout(command, Duration::from_secs(60))
            .map_err(|error| format!("can't run {}: {error}", helper.display()))?;
        let parsed: Vec<Value> = String::from_utf8_lossy(&stdout)
            .lines()
            .filter_map(|line| serde_json::from_str(line).ok())
            .collect();
        if !status.success() && parsed.is_empty() {
            return Err(format!("estimate exited {status}"));
        }
        Ok(parsed)
    })
    .await;
    answers.map_err(|error| error.to_string())?
}

/// What the setup window starts from: the folders it offers, the hotkey, the model, the folders already chosen.
#[tauri::command]
async fn setup_info(app: AppHandle, shell: State<'_, Arc<Shell>>) -> Result<Value, String> {
    let shell = shell.inner().clone();
    tokio::task::spawn_blocking(move || {
        let offered: Vec<PathBuf> = match &shell.options.offered {
            Some(folders) => folders.clone(),
            None => {
                let paths = app.path();
                [paths.document_dir(), paths.picture_dir(), paths.video_dir(), paths.audio_dir(), paths.desktop_dir(),
                 paths.download_dir()]
                    .into_iter()
                    .filter_map(Result::ok)
                    .filter(|folder| folder.is_dir())
                    .collect()
            }
        };
        let has_npu = has_intel_npu();
        let has_intel_gpu_hw = has_intel_gpu();
        let has_vulkan_gpu_hw = has_vulkan_gpu();
        let (set_up, skipped, effective_device) = {
            let settings = shell.settings.lock().unwrap();
            (
                !shell.options.roots.is_empty() || settings.set_up,
                settings.skipped.clone(),
                settings.effective_device().map(String::from),
            )
        };
        let uses_openvino = setup_uses_openvino(effective_device.as_deref(), has_npu, has_intel_gpu_hw);
        json!({
            "offered": offered.iter().map(|folder| folder.display().to_string()).collect::<Vec<_>>(),
            "chosen": shell.folders(),
            "skipped": skipped,
            // A first launch asks about code search too when there's code (a step after the folders).
            "codeOffered": if set_up { Vec::new() } else { offered_code(&app, &shell) },
            "setUp": set_up,
            "hotkey": shell.hotkey_text(),
            "shortcut": {"method": shell.shortcut.name(), "command": hotkey::toggle_command()},
            "model": shell.model_state.lock().unwrap().clone(),
            "hasIntelNpu": has_npu,
            "hasIntelGpu": has_intel_gpu_hw,
            "hasVulkanGpu": has_vulkan_gpu_hw,
            "usesOpenVino": uses_openvino,
            "expectedModelBytes": expected_model_bytes(uses_openvino),
            "state": shell.snapshot(),
            "auto": shell.options.debug_setup,
        })
    })
    .await
    .map_err(|error| error.to_string())
}

/// Folders chosen in the system's folder picker (none when it's cancelled).
#[tauri::command]
async fn pick_folders(app: AppHandle) -> Vec<String> {
    let (sender, receiver) = tokio::sync::oneshot::channel();
    app.dialog().file().set_title("Add Folders").pick_folders(move |folders| {
        let _ = sender.send(folders);
    });
    let picked = receiver.await.ok().flatten().unwrap_or_default();
    picked.into_iter().filter_map(|folder| folder.into_path().ok()).map(|path| path.display().to_string()).collect()
}

/// Setup's folders, kept on leaving its folders step (or on Save, choosing folders later): indexing starts on them at
/// once (once the model is in), while the rest of setup goes on, as on the Mac. `skipped`: folders inside them that
/// aren't searched.
#[tauri::command]
async fn apply_setup_folders(app: AppHandle, shell: State<'_, Arc<Shell>>, folders: Vec<String>, skipped: Vec<String>)
    -> Result<(), String> {
    update_settings_with_prune(shell.inner(), move |settings| {
        let removed = settings.folders.iter().any(|old| !folders.iter().any(|cur| watcher::same_path(old, cur)));
        settings.folders = folders;
        settings.skipped = skipped;
        (removed, ())
    })
    .await?;
    apply_folders(&app);
    Ok(())
}

/// Setup's last step, Done (indexing has started already): the first time, DigUp opens at login from now on, gets its
/// shortcut on GNOME, and its window comes up.
#[tauri::command]
async fn finish_setup(app: AppHandle, shell: State<'_, Arc<Shell>>) -> Result<(), String> {
    let first = !shell.is_set_up();
    if first {
        update_settings(shell.inner(), |settings| {
            settings.set_up = true;
        })
        .await?;
    }
    // The first setup has DigUp open at login (it lives in the tray; Settings turns that off), as the Mac app does.
    if first && shell.opens_at_login() {
        if let Err(error) = app.autolaunch().enable() {
            eprintln!("digup-shell: can't open at login: {error}");
        }
        #[cfg(any(target_os = "linux", windows))]
        repair_login_entry(&app);
    }
    // The first setup adds the shortcut to GNOME's settings; a later one (Choose Folders…) leaves it as the person has
    // it there.
    #[cfg(target_os = "linux")]
    if first && shell.shortcut == Method::Gnome && !shell.dev_run() {
        if let Err(error) = hotkey::gnome::bind(&shell.hotkey(), &hotkey::toggle_command()) {
            let msg = format!("The shortcut couldn't be added to GNOME's settings: {error}");
            shell.status.lock().unwrap().hotkey_error = Some(msg.clone());
            set_status(&app, &msg);
        }
    }
    if let Some(window) = app.get_webview_window("setup") {
        let _ = window.close();
    }
    // The first time, the window comes up: searching starts there while indexing goes on.
    if first && !shell.options.debug_setup {
        later(&app, |app| {
            let _ = show_window(app);
        });
    }
    Ok(())
}

/// Sends a fire-and-forget `record_open` event to `search-service` if it is already running (never spawns or blocks).
fn record_open_best_effort(shell: Arc<Shell>, path: String) {
    if path.trim().is_empty() || path.starts_with("ms-settings:") {
        return;
    }
    tauri::async_runtime::spawn(async move {
        let _ = shell
            .search
            .ask_if_running(json!({ "op": "record_open", "path": path }))
            .await;
    });
}

/// Opens a result in its default app: at `page` (a PDF's, from 1) or at `seconds` (a recording's or video's) when that
/// app can be told where. Runs off the UI thread so ShellExecute/GIO never stutter the webview.
#[tauri::command]
async fn open_path(
    app: AppHandle,
    shell: State<'_, Arc<Shell>>,
    path: String,
    page: Option<u32>,
    seconds: Option<f64>,
) -> Result<(), String> {
    hide_panel(app.clone());
    let recorded_path = path.clone();
    let shell_bg = shell.inner().clone();
    let result = tokio::task::spawn_blocking(move || {
        if (page.is_some() || seconds.is_some()) && moments::open_at(&path, page, seconds) {
            return Ok(());
        }
        launch::open(&app, &path)
    })
    .await
    .map_err(|error| error.to_string())?;
    if result.is_ok() {
        record_open_best_effort(shell_bg, recorded_path);
    }
    result
}

/// Opens a code result at its line in the editor chosen in Settings (or the first one installed), else in its default
/// app. Runs off the UI thread so editor discovery/spawning never blocks UI.
#[tauri::command]
async fn open_code(app: AppHandle, shell: State<'_, Arc<Shell>>, path: String, line: u32) -> Result<(), String> {
    hide_panel(app.clone());
    let choice = shell.settings.lock().unwrap().code_editor.clone();
    let recorded_path = path.clone();
    let shell_bg = shell.inner().clone();
    let result = tokio::task::spawn_blocking(move || {
        if let Some((editor, program)) = editors::chosen(&choice) {
            match editor.open(&program, &path, line.max(1)) {
                Ok(()) => return Ok(()),
                Err(error) => eprintln!("digup-shell: {} didn't start: {error}", program.display()),
            }
        }
        launch::open(&app, &path)
    })
    .await
    .map_err(|error| error.to_string())?;
    if result.is_ok() {
        record_open_best_effort(shell_bg, recorded_path);
    }
    result
}

/// Ctrl+C on a result: the file on the clipboard, to paste in a file manager, a mail or a chat.
#[tauri::command]
async fn copy_file(window: tauri::WebviewWindow, path: String) -> Result<(), String> {
    tokio::task::spawn_blocking(move || {
        clipboard::copy_file(&window, Path::new(&path))
            .inspect_err(|error| eprintln!("digup-shell: can't copy {path}: {error}"))
    })
    .await
    .map_err(|error| error.to_string())?
}

/// F3: Native UTF-8 text copy (Copy Path, Copy Text, Copy Log, Wayland shortcut command).
#[tauri::command]
async fn copy_text(window: tauri::WebviewWindow, text: String) -> Result<(), String> {
    tokio::task::spawn_blocking(move || clipboard::copy_text(&window, &text))
        .await
        .map_err(|error| error.to_string())?
}

/// A result dragged out of the window (to a file manager, a mail, a chat) on Windows and the Mac: the system's own drag
/// of the file, with its thumbnail (`icon`, a picture already rendered) or DigUp's icon under the pointer, started while
/// the button is down. On Linux the page drags it itself (WebKit's drag starts from the press, as Wayland wants).
#[cfg(target_os = "linux")]
#[tauri::command]
fn drag_out() {}

#[cfg(not(target_os = "linux"))]
#[tauri::command]
fn drag_out(window: tauri::WebviewWindow, path: String, icon: Option<String>) -> Result<(), String> {
    let file = PathBuf::from(if cfg!(windows) { path.replace('/', "\\") } else { path });
    let image = match icon {
        Some(icon) => drag::Image::File(icon.into()),
        None => drag::Image::Raw(include_bytes!("../icons/128x128.png").to_vec()),
    };
    let source = window.clone();
    window
        .run_on_main_thread(move || {
            let started = drag::start_drag(&source, drag::DragItem::Files(vec![file]), image, |_, _| {},
                                           drag::Options::default());
            if let Err(error) = started {
                eprintln!("digup-shell: can't drag the file out: {error}");
            }
        })
        .map_err(|error| error.to_string())
}

/// The licenses of what DigUp ships (THIRD-PARTY-NOTICES.txt, which the packages put beside the app; dev builds
/// have none).
fn licenses_file(app: &AppHandle) -> Option<PathBuf> {
    let file = app.path().resource_dir().ok()?.join("THIRD-PARTY-NOTICES.txt");
    file.is_file().then_some(file)
}

/// Settings → Storage → Licenses: the notices, in the system's text viewer.
#[tauri::command]
async fn open_licenses(app: AppHandle) -> Result<(), String> {
    let file = licenses_file(&app).ok_or("this build has no license notices")?;
    let path = file.display().to_string();
    tokio::task::spawn_blocking(move || launch::open(&app, &path))
        .await
        .map_err(|error| error.to_string())?
}

/// Shows a result in the file manager, selected. Runs off the UI thread so D-Bus/COM calls never freeze the webview.
#[tauri::command]
async fn reveal(app: AppHandle, path: String) -> Result<(), String> {
    hide_panel(app.clone());
    tokio::task::spawn_blocking(move || launch::reveal(&app, &path))
        .await
        .map_err(|error| error.to_string())?
}

/// Opens a folder directly (or the parent folder if `path` is a file) in the system file manager.
#[tauri::command]
async fn open_folder(app: AppHandle, path: String) -> Result<(), String> {
    hide_panel(app.clone());
    tokio::task::spawn_blocking(move || launch::open_folder(&path))
        .await
        .map_err(|error| error.to_string())?
}

#[tauri::command]
fn hide_panel(app: AppHandle) {
    if let Some(panel) = panel_window(&app) {
        let was_visible = panel.is_visible().unwrap_or(false);
        let _ = panel.emit("panel-hidden", ());
        wayland::clear_area();
        let _ = panel.hide();
        if was_visible {
            *app.state::<Arc<Shell>>().last_hidden.lock().unwrap() = Some(Instant::now());
        }
    }
}

/// Maximum logical height for the quick panel on the monitor currently containing it (or primary monitor).
fn max_panel_height(app: &AppHandle, panel: &tauri::WebviewWindow) -> f64 {
    let screen = panel
        .current_monitor()
        .ok()
        .flatten()
        .or_else(|| app.cursor_position().ok().and_then(|p| app.monitor_from_point(p.x, p.y).ok().flatten()))
        .or_else(|| app.primary_monitor().ok().flatten());
    match screen {
        Some(screen) => {
            let work_h = screen.work_area().size.to_logical::<f64>(screen.scale_factor()).height;
            if work_h.is_finite() && work_h > FIELD_HEIGHT {
                (work_h - 48.0).clamp(FIELD_HEIGHT, 640.0)
            } else {
                640.0
            }
        }
        None => 640.0,
    }
}

/// The panel grows to show results and shrinks back to its field.
#[tauri::command]
fn panel_height(app: AppHandle, height: f64) {
    if !height.is_finite() {
        return;
    }
    if let Some(panel) = panel_window(&app) {
        let max_h = max_panel_height(&app, &panel);
        let _ = panel.set_size(LogicalSize::new(PANEL_WIDTH, height.clamp(FIELD_HEIGHT, max_h)));
    }
}

/// Where the page drew the panel in a window that fills the screen (wayland.rs): only there does it take the pointer.
#[tauri::command]
fn panel_area(app: AppHandle, x: f64, y: f64, width: f64, height: f64) {
    let Some(area) = wayland::valid_area_f64(x, y, width, height) else {
        return;
    };
    #[cfg(target_os = "linux")]
    if let Some(panel) = panel_window(&app) {
        wayland::set_area(&panel, area);
    }
    #[cfg(not(target_os = "linux"))]
    let _ = (app, area);
}

/// Debug runs: the query the panel types in when it loads (with setup, it comes later as a "debug-query" event).
#[tauri::command]
fn debug_query(shell: State<'_, Arc<Shell>>) -> Option<String> {
    if shell.options.debug_setup {
        return None;
    }
    shell.options.debug_query.clone()
}

/// Debug runs: what the page showed for the debug query, printed (and the shell quits, if asked).
#[tauri::command]
fn debug_report(app: AppHandle, shell: State<'_, Arc<Shell>>, report: Value) {
    println!("{report}");
    if shell.options.debug_quit {
        quit(&app);
    }
}

// MARK: The window's commands

/// What the window shows besides results: the folders searched, the shortcut (none where the person has to add one),
/// indexing, preview pane preferences, and a search/similar handoff from the panel (taken once).
#[tauri::command]
fn window_info(shell: State<'_, Arc<Shell>>) -> Value {
    shell.window_ready.store(true, Ordering::SeqCst);
    let search = shell.window_search.lock().unwrap().take();
    let (copilot_key, shows_preview, preview_width) = {
        let settings = shell.settings.lock().unwrap();
        let place = settings.window.as_ref();
        (
            cfg!(windows) && settings.copilot_key,
            place.and_then(|p| p.shows_preview),
            place.and_then(|p| p.preview_width).filter(|w| w.is_finite()),
        )
    };
    json!({
        "folders": shell.folders(),
        "hotkey": (shell.shortcut != Method::ByHand).then(|| shell.hotkey_text()),
        "copilotKey": copilot_key,
        "showsPreview": shows_preview,
        "previewWidth": preview_width,
        "state": shell.snapshot(),
        "search": search.map(|s| s.to_value()),
        "hasCode": !shell.code_folders().is_empty(),
        "debugQuery": shell.options.debug_window,
        "debugSettings": shell.options.debug_settings,
        "debugCopy": shell.options.debug_copy,
    })
}

/// Persists Search Window preview pane visibility and width (`showsPreview`, `previewWidth`) in `settings.json`.
#[tauri::command]
async fn set_window_prefs(
    shell: State<'_, Arc<Shell>>,
    shows_preview: Option<bool>,
    preview_width: Option<f64>,
) -> Result<(), String> {
    let clamped_width = match preview_width {
        Some(w) if w.is_finite() => Some(w.clamp(200.0, 800.0)),
        Some(_) => return Err("preview width must be finite".into()),
        None => None,
    };
    update_settings(shell.inner(), move |settings| {
        let place = settings.window.get_or_insert_with(Default::default);
        if let Some(show) = shows_preview {
            place.shows_preview = Some(show);
        }
        if let Some(width) = clamped_width {
            place.preview_width = Some(width);
        }
    })
    .await
}

/// F4: Returns recent searches and pinned files (with live filesystem `exists` check off the UI thread).
#[tauri::command]
async fn get_history(shell: State<'_, Arc<Shell>>) -> Result<Value, String> {
    let history = shell.history.lock().unwrap().clone();
    tokio::task::spawn_blocking(move || history.to_value())
        .await
        .map_err(|error| error.to_string())
}

/// F4: Records a recent search, persists `history.json`, and broadcasts `"history-changed"` to all windows.
#[tauri::command]
async fn record_recent_search(
    app: AppHandle,
    shell: State<'_, Arc<Shell>>,
    query: String,
    filter: Option<String>,
    code: Option<bool>,
) -> Result<Value, String> {
    let is_code = code.unwrap_or(false);
    let (_, value) = update_history(&app, shell.inner(), move |history| {
        let modified = history.record_recent(&query, filter, is_code);
        (modified, ())
    })
    .await?;
    Ok(value)
}

/// F4: Removes one recent search (optionally scoped by `filter` and `code`) or clears all when `query` is `None`.
#[tauri::command]
async fn remove_recent_search(
    app: AppHandle,
    shell: State<'_, Arc<Shell>>,
    query: Option<String>,
    filter: Option<String>,
    code: Option<bool>,
) -> Result<Value, String> {
    let (_, value) = update_history(&app, shell.inner(), move |history| {
        let modified = history.remove_recent(query.as_deref(), filter.as_deref(), code);
        (modified, ())
    })
    .await?;
    Ok(value)
}

/// F4: Toggles pinning/starring a file, persists `history.json`, and broadcasts `"history-changed"`.
#[tauri::command]
async fn toggle_pin_file(
    app: AppHandle,
    shell: State<'_, Arc<Shell>>,
    path: String,
    kind: String,
    title: Option<String>,
    segment_id: Option<i64>,
    loc: Option<f64>,
) -> Result<Value, String> {
    let (pinned, history_value) = update_history(&app, shell.inner(), move |history| {
        let pinned = history.toggle_pin(path, kind, title, segment_id, loc);
        (true, pinned)
    })
    .await?;
    Ok(json!({ "pinned": pinned, "history": history_value }))
}

/// Indexing and the model, as the pages show them (also sent as "state" events when they change).
#[tauri::command]
fn app_state(shell: State<'_, Arc<Shell>>) -> Value {
    shell.snapshot()
}

/// The panel's search (or Find Similar request) in the window, for a bigger look (Ctrl+O, "Show all…").
#[tauri::command]
fn open_window(
    app: AppHandle,
    shell: State<'_, Arc<Shell>>,
    query: String,
    kind: Option<String>,
    similar_path: Option<String>,
    similar_segment_id: Option<i64>,
    similar_code: Option<bool>,
) {
    hide_panel(app.clone());
    *shell.window_search.lock().unwrap() = Some(WindowSearch {
        query,
        kind,
        similar_path,
        similar_segment_id,
        similar_code,
    });
    later(&app, |app| {
        let _ = show_window(app);
    });
}

#[tauri::command]
fn open_settings(app: AppHandle, tab: Option<String>) {
    later(&app, move |app| {
        let _ = show_settings(app, tab.as_deref());
    });
}

#[tauri::command]
fn choose_folders(app: AppHandle) {
    later(&app, |app| {
        let _ = show_setup(app);
    });
}

#[tauri::command]
fn index_now(app: AppHandle) {
    run_index(&app);
}

#[tauri::command]
fn quit_app(app: AppHandle) {
    quit(&app);
}

/// F7: Pauses indexing indefinitely or for `minutes` (1..=1440), or resumes immediately when `paused == false`.
#[tauri::command]
fn pause_indexing(app: AppHandle, paused: bool, minutes: Option<u32>) -> Result<(), String> {
    let until = if paused {
        minutes.map(|m| hours::now_epoch_secs().saturating_add(u64::from(m.clamp(1, 1440)) * 60))
    } else {
        None
    };
    set_paused(&app, paused, until);
    Ok(())
}

/// The window's page, at its size now (its inside, in logical pixels).
#[tauri::command]
fn window_resized(shell: State<'_, Arc<Shell>>, width: f64, height: f64) {
    if width.is_finite() && height.is_finite() && width >= 100.0 && height >= 100.0 {
        *shell.window_inner.lock().unwrap() = Some((width, height));
    }
}

/// Ctrl+W in a window.
#[tauri::command]
fn close_window(window: tauri::WebviewWindow) {
    let _ = window.close();
}

/// Runs `work` on the main thread from its event loop, after whatever called this has returned. It's asked from another
/// thread: asked on the main thread, `run_on_main_thread` runs it at once, and a window made inside a page's command or
/// inside the message a second launch sends deadlocks WebView2 on Windows (a blank window and a frozen DigUp).
fn later(app: &AppHandle, work: impl FnOnce(&AppHandle) + Send + 'static) {
    let handle = app.clone();
    tauri::async_runtime::spawn(async move {
        let main = handle.clone();
        let _ = handle.run_on_main_thread(move || work(&main));
    });
}

/// The window, or setup while DigUp isn't set up (the tray's Open DigUp, a click on the tray icon, a second launch).
fn show_window_or_setup(app: &AppHandle) {
    later(app, |app| {
        let _ = if app.state::<Arc<Shell>>().is_set_up() { show_window(app) } else { show_setup(app) };
    });
}

fn main() {
    let options = match Options::from_args() {
        Ok(options) => options,
        Err(error) => {
            eprintln!("digup-shell: {error}");
            std::process::exit(2);
        }
    };
    // A desktop shortcut's `--toggle` while DigUp runs goes to it before this process starts GTK (hotkey.rs).
    #[cfg(target_os = "linux")]
    if options.toggle && hotkey::hand_over() {
        return;
    }
    let app = tauri::Builder::default()
        // A second launch (DigUp opened again from the app grid or the Start menu) shows the window, as on the Mac; a
        // desktop shortcut's `--toggle` shows or hides the panel. The window is made once the second launch's message
        // has been answered: on Windows it comes as a message the other process waits on.
        .plugin(tauri_plugin_single_instance::init(|app, args, _| {
            let activation_token = args
                .iter()
                .find_map(|arg| arg.strip_prefix("--activation-token="))
                .filter(|token| !token.is_empty())
                .map(String::from);
            if args.iter().any(|arg| arg == "--toggle") {
                later(app, move |app| toggle_panel_with_token(app, activation_token.as_deref()));
            } else if !args.iter().any(|arg| arg == "--at-login") {
                show_window_or_setup(app);
            }
        }))
        .plugin(tauri_plugin_opener::init())
        .plugin(tauri_plugin_dialog::init())
        .plugin(tauri_plugin_updater::Builder::new().build())
        // The launch at login says so: DigUp then waits in the tray instead of showing its window.
        .plugin(tauri_plugin_autostart::init(tauri_plugin_autostart::MacosLauncher::LaunchAgent, Some(vec!["--at-login"])))
        .plugin(
            tauri_plugin_global_shortcut::Builder::new()
                .with_handler(|app, _, event| {
                    if event.state == ShortcutState::Pressed {
                        toggle_panel(app);
                    }
                })
                .build(),
        )
        .setup(move |app| setup(app, options))
        .invoke_handler(tauri::generate_handler![
            ask, find_similar, estimate, setup_info, pick_folders, apply_setup_folders, finish_setup, open_path,
            open_code, open_folder, reveal, hide_panel, panel_height, panel_area, settings_info, set_open_at_login,
            set_center_panel, set_processor_only, set_device_preference, debug_query, debug_report, window_info,
            set_window_prefs, get_history, record_recent_search, remove_recent_search, toggle_pin_file, app_state,
            open_window, open_settings, choose_folders, index_now, quit_app, close_window, pause_indexing,
            remove_folder, set_skipped, set_skip_types, set_index_hours, code_setup_info, set_code_folders,
            choose_code_folders, remove_code_folder, turn_off_code, set_code_editor, window_resized, copy_file,
            copy_text, drag_out, set_hotkey, hold_hotkey, set_copilot_key, set_tray_click, check_for_updates,
            offer_update, set_update_checks, open_licenses, metrics_snapshot, diagnostics_info, diagnostics_snapshot,
            copy_diagnostics, export_diagnostics, read_log_tail, list_failed_files, retry_failed_files,
            index_breakdown, open_logs_folder, rerun_speed_check, retry_model_download, restart_search_encoder
        ])
        .build(tauri::generate_context!())
        .expect("DigUp couldn't start");
    app.run(|app, event| match event {
        tauri::RunEvent::Exit => {
            stop_helpers(app);
            #[cfg(windows)]
            hotkey::copilot::stop();
            #[cfg(target_os = "linux")]
            if app.state::<Arc<Shell>>().shortcut == Method::Kde {
                hotkey::kde::stop();
            }
        }
        // Closing the last window isn't quitting: DigUp lives in the tray.
        tauri::RunEvent::ExitRequested { code: None, api, .. } => api.prevent_exit(),
        _ => {}
    });
}

fn setup(app: &mut tauri::App, options: Options) -> Result<(), Box<dyn std::error::Error>> {
    #[cfg(target_os = "macos")]
    app.set_activation_policy(tauri::ActivationPolicy::Accessory); // the menu bar only, no Dock icon

    let handle = app.handle().clone();
    let logs = app.path().app_log_dir()?;
    std::fs::create_dir_all(&logs)?;
    let icon_cache = app
        .path()
        .app_cache_dir()
        .unwrap_or_else(|_| logs.clone())
        .join("app-icons");
    let apps = windows_apps::AppCatalog::new(icon_cache);
    let settings_path = match &options.settings {
        Some(path) => path.clone(),
        None => app.path().app_config_dir()?.join("settings.json"),
    };
    let history_path = settings_path
        .parent()
        .map(|dir| dir.join("history.json"))
        .unwrap_or_else(|| PathBuf::from("history.json"));
    let settings = Settings::load(&settings_path);
    let history = history::History::load(&history_path);
    let roots: Vec<String> = if options.roots.is_empty() {
        settings.folders.clone()
    } else {
        options.roots.iter().map(|root| root.display().to_string()).collect()
    };
    let code_folders: Vec<String> = if options.code_roots.is_empty() {
        settings.code_folders.clone()
    } else {
        options.code_roots.iter().map(|root| root.display().to_string()).collect()
    };
    let mut search_args = vec!["search-service".to_string()];
    search_args.extend(options.index.iter().flat_map(|index| ["--index".to_string(), index.display().to_string()]));
    search_args.extend(folder_arguments(&settings, &code_folders));
    search_args.extend(roots.iter().cloned());
    let mut search_env: Vec<(String, String)> =
        options.models.iter().map(|models| ("DIGUP_MODELS".to_string(), models.display().to_string())).collect();
    if let Some(device) = settings.effective_device() {
        search_env.push(("DIGUP_DEVICE".to_string(), device.to_string()));
    }
    let search = SearchService::new(
        Launch {
            program: options.helper.clone(),
            args: search_args,
            env: search_env,
            log: Some(logs.join("search.log")),
            background: false,   // it answers typing
        },
        {
            let app = handle.clone();
            move |event| search_event(&app, event)
        },
    );
    let index = IndexService::new({
        let app = handle.clone();
        move |event| index_event(&app, event)
    });
    let model = ModelDownload::new({
        let app = handle.clone();
        move |event| model_event(&app, event)
    });
    // Previews show files from the chosen folders (and the helper's renders, once it says where the index is).
    // Intentionally skip `forbid_directory` for mutable `settings.skipped` (see `asset_roots_to_allow`).
    let initial_allowed = asset_roots_to_allow(&[], &roots);
    for root in &initial_allowed {
        let _ = app.asset_protocol_scope().allow_directory(root, true);
    }
    let _ = app.asset_protocol_scope().allow_directory(apps.icon_cache_dir(), false);
    let initial_copilot = settings.copilot_key;
    let initial_prune_gen = u64::from(settings.needs_prune);
    let shell = Arc::new(Shell {
        options,
        settings: Mutex::new(settings),
        settings_save: Mutex::new(()),
        settings_path,
        history: Mutex::new(history),
        history_save: Mutex::new(()),
        history_path,
        shortcut: hotkey::method(),
        wayland: wayland::active(),
        panel_label: Mutex::new(PANEL),
        search,
        index,
        model,
        apps,
        model_state: Mutex::new(json!({"state": "checking"})),
        models_changed: AtomicBool::new(false),
        watcher_lifecycle: Mutex::new(()),
        watchers: Mutex::new(Watchers::default()),
        folders_ipc_lock: tokio::sync::Mutex::new(()),
        allowed_asset_roots: Mutex::new(initial_allowed),
        watch_gen: AtomicU64::new(0),
        folders_gen: AtomicU64::new(0),
        pause_gen: AtomicU64::new(0),
        status: Mutex::new(Status::default()),
        metrics: Mutex::new(metrics::Metrics::default()),
        doctor_gen: AtomicU64::new(0),
        doctor_cache: Mutex::new(None),
        doctor_flight: Mutex::new(None),
        active_device_cache: Mutex::new(None),
        models_size_cache: Mutex::new(None),
        status_item: Mutex::new(None),
        search_item: Mutex::new(None),
        index_item: Mutex::new(None),
        pause_item: Mutex::new(None),
        pause_30_item: Mutex::new(None),
        pause_120_item: Mutex::new(None),
        tray_menu_state: Mutex::new(TrayMenuState::default()),
        tray_menu: Mutex::new(None),
        update_item: Mutex::new(None),
        updates: updates::Updates::default(),
        tray_visual: Mutex::new(None),
        tray_host: Mutex::new(None),
        ui_tx: Mutex::new(None),
        last_hidden: Mutex::new(None),
        changed_coalesce: Mutex::new(ChangedCoalesce::default()),
        reloaded: Mutex::new(Instant::now()),
        watchdog_stops: Mutex::default(),
        crash_stops: Mutex::default(),
        window_inner: Mutex::new(None),
        window_ready: AtomicBool::new(false),
        window_search: Mutex::new(None),
        debug_query_sent: AtomicBool::new(false),
        quitting: AtomicBool::new(false),
        shutdown_notify: Arc::new(tokio::sync::Notify::new()),
        timers_gen: AtomicU64::new(0),
        hotkey_held: AtomicBool::new(false),
        reconfig_lock: tokio::sync::Mutex::new(()),
        reconfiguring: AtomicBool::new(false),
        speed: Mutex::new(SpeedState::default()),
        device_switch: AtomicBool::new(false),
        model_rerun: AtomicBool::new(false),
        estimating: AtomicUsize::new(0),
        prune_gen: AtomicU64::new(initial_prune_gen),
        pruned_gen: AtomicU64::new(0),
        logs,
    });
    app.manage(shell.clone());
    shell.apps.refresh_async(shell.folders(), shell.settings.lock().unwrap().skipped.clone());
    if shell.settings.lock().unwrap().delete_code_index {
        delete_code_index(&shell);
    }

    make_panel(&handle, shell.centers_panel())?;
    // No tray (a session without a taskbar, a Linux desktop without one): the hotkey and the panel still work.
    if let Err(error) = make_tray(&handle, &shell) {
        eprintln!("digup-shell: no tray icon: {error}");
    }
    start_ui_worker(&handle, &shell);
    match shell.shortcut {
        Method::Grab => {
            let hotkey = shell.hotkey();
            if let Err(error) = app.global_shortcut().register(hotkey.as_str()) {
                let msg = format!("The shortcut {} is taken", shortcut_text(&hotkey));
                shell.status.lock().unwrap().hotkey_error = Some(msg.clone());
                set_status(&handle, &msg);
                eprintln!("digup-shell: can't use {hotkey} as the shortcut: {error}");
            }
        }
        // GNOME runs DigUp's custom shortcut: bind it if missing (e.g. upgraded/migrated users), else refresh its path.
        #[cfg(target_os = "linux")]
        Method::Gnome if shell.is_set_up() && !shell.dev_run() => {
            if hotkey::gnome::binding().is_none() {
                if let Err(error) = hotkey::gnome::bind(&shell.hotkey(), &hotkey::toggle_command()) {
                    let msg = format!("The shortcut couldn't be added to GNOME's settings: {error}");
                    shell.status.lock().unwrap().hotkey_error = Some(msg.clone());
                    set_status(&handle, &msg);
                }
            } else {
                hotkey::gnome::refresh(&hotkey::toggle_command());
            }
        }
        // KDE signals DigUp while it runs (route toggle onto the main thread to avoid cross-thread UI deadlocks).
        #[cfg(target_os = "linux")]
        Method::Kde => {
            let pressed = handle.clone();
            if let Err(error) = hotkey::kde::listen(&shell.hotkey(), move || later(&pressed, toggle_panel)) {
                let msg = format!("The shortcut couldn't be added to KDE's settings: {error}");
                shell.status.lock().unwrap().hotkey_error = Some(msg.clone());
                set_status(&handle, &msg);
                eprintln!("digup-shell: can't add the shortcut to KDE's: {error}");
            }
        }
        _ => {}
    }
    #[cfg(windows)]
    if initial_copilot {
        let pressed = handle.clone();
        if let Err(error) = hotkey::copilot::start(move || later(&pressed, toggle_panel)) {
            eprintln!("digup-shell: can't listen for the Copilot key: {error}");
        }
    }
    #[cfg(not(windows))]
    let _ = initial_copilot;

    // Evaluate "Index only at set hours" synchronously before model verification or folder watching can trigger indexing.
    held_now(&handle);

    // The search service starts now (the first search is then quick); the model is checked (and fetched if it's
    // missing: on first launch that runs while setup is open, as on the Mac); indexing waits for both.
    let warm = shell.clone();
    let counted = handle.clone();
    tauri::async_runtime::spawn(async move {
        if let Ok(reply) = warm.search.ask(json!({"op": "status"})).await {
            // What's indexed already, before any index helper says (none runs while indexing is held or paused).
            {
                let mut status = warm.status.lock().unwrap();
                if status.files == 0 && reply["files"].is_u64() {
                    status.apply(&json!({"event": "counts", "files": reply["files"], "searchable": reply["searchable"],
                                         "pending": reply["pending"], "unfinished": reply["unfinished"]}));
                    if status.activity == status::Activity::Starting && (status.paused || status.held_until.is_some()) {
                        status.activity = status::Activity::Idle;
                    }
                }
            }
            changed(&counted);
        }
    });
    if let Err(error) = shell.model.run(&shell.download_launch()) {
        model_event(&handle, json!({"event": "error", "message": error}));
    }
    if !shell.folders().is_empty() || !shell.code_folders().is_empty() {
        watch_folders(&handle);
    } else {
        changed(&handle);
    }
    if !shell.is_set_up() {
        show_setup(&handle)?;
    }
    let options = &shell.options;
    if options.toggle || options.debug_show && options.debug_window.is_none() {
        // Started by the shortcut (DigUp wasn't running): the panel comes up as it would have.
        show_panel(&handle);
    } else if options.debug_window.is_some() || shell.is_set_up() && !options.at_login && options.debug_query.is_none() {
        // Opened by hand: the window, so opening DigUp never looks like nothing happened (at login it waits in the
        // tray).
        if let Err(error) = show_window(&handle) {
            eprintln!("digup-shell: can't open the window: {error}");
        }
    }
    watch_hours(&handle);
    updates::start(&handle);
    // The entry that opens DigUp at login is written again: it follows DigUp if it moved, and repairs unquoted paths.
    if shell.opens_at_login() && app.autolaunch().is_enabled().unwrap_or(false) {
        if let Err(error) = app.autolaunch().enable() {
            eprintln!("digup-shell: can't renew opening at login: {error}");
        }
        #[cfg(any(target_os = "linux", windows))]
        repair_login_entry(app);
    }
    Ok(())
}

/// Computes newly configured roots to add to Tauri's `asset_protocol_scope`.
///
/// We intentionally do NOT call `asset_protocol_scope().forbid_directory(...)` for mutable user folder removals or
/// `skipped` subfolders: Tauri 2's `FsScope::forbid_directory` permanently overrides `allow_directory` for the entire
/// process lifetime with no un-forbid API, which would leave previews and thumbnails broken if a folder is removed or
/// skipped and then re-added or un-skipped in the same session. Instead, `tauri.conf.json` starts with `scope: []`,
/// only explicitly chosen user roots (plus non-recursive `previews` and `icon_cache_dir`) are allowed, CSP blocks
/// remote scripts/origins, and `search-service` dynamically filters results against current roots and skips.
fn asset_roots_to_allow(already_allowed: &[String], cur_roots: &[String]) -> Vec<String> {
    let mut out = Vec::new();
    for root in cur_roots {
        let trimmed = root.trim();
        if trimmed.is_empty() {
            continue;
        }
        let known = already_allowed.iter().any(|p| watcher::same_path(p, trimmed))
            || out.iter().any(|p: &String| watcher::same_path(p, trimmed));
        if !known {
            out.push(trimmed.to_string());
        }
    }
    out
}

/// After setup or a change of folders: the search service, the watcher and indexing follow the new folders.
fn apply_folders(app: &AppHandle) {
    let shell = app.state::<Arc<Shell>>().inner().clone();
    let gen = shell.folders_gen.fetch_add(1, Ordering::SeqCst) + 1;
    let (folders, skipped) = {
        let settings = shell.settings.lock().unwrap();
        (shell.folders_from(&settings), settings.skipped.clone())
    };
    let to_allow = {
        let mut allowed = shell.allowed_asset_roots.lock().unwrap();
        let added = asset_roots_to_allow(&allowed, &folders);
        allowed.extend(added.iter().cloned());
        added
    };
    for folder in &to_allow {
        let _ = app.asset_protocol_scope().allow_directory(folder, true);
    }
    shell.apps.refresh_async(folders, skipped);
    // Keep SearchService's launch args up to date so any future idle restart or crash relaunches with current folders.
    shell.search.set_args(shell.search_args());
    let search = shell.clone();
    tauri::async_runtime::spawn(async move {
        let _ipc_guard = search.folders_ipc_lock.lock().await;
        if search.folders_gen.load(Ordering::SeqCst) != gen {
            return;
        }
        let request = folders_request(&search);
        let _ = search.search.ask_if_running(request).await;
    });
    watch_folders(app);
}

/// The search service's "folders": what it searches (without code folders, it closes the code index).
fn folders_request(shell: &Shell) -> Value {
    let settings = shell.settings.lock().unwrap().clone();
    json!({
        "op": "folders",
        "roots": shell.folders_from(&settings),
        "skipped": settings.skipped,
        "types": settings.skip_types,
        "code_roots": shell.code_folders_from(&settings),
        "code_skipped": settings.code_skipped,
    })
}

fn models_folder(shell: &Shell) -> Option<PathBuf> {
    shell.options.models.clone().or_else(|| {
        if cfg!(windows) {
            std::env::var_os("LOCALAPPDATA").map(|local| PathBuf::from(local).join("DigUp").join("Models"))
        } else {
            let data = std::env::var_os("XDG_DATA_HOME")
                .filter(|value| !value.is_empty())
                .map(PathBuf::from)
                .or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".local/share")));
            data.map(|data| data.join("digup").join("Models"))
        }
    })
}

/// Internal DigUp directories that the folder watcher must never react to (prevents self-triggering watch storms).
fn digup_ignore_dirs(shell: &Shell) -> Vec<PathBuf> {
    let mut dirs = Vec::new();
    if let Some(index) = shell.options.index_folder() {
        dirs.push(index);
    }
    dirs.push(shell.logs.clone());
    if let Some(models) = models_folder(shell) {
        dirs.push(models);
    }
    if let Some(config_dir) = shell.settings_path.parent() {
        dirs.push(config_dir.to_path_buf());
    }
    dirs.push(shell.apps.icon_cache_dir().to_path_buf());
    dirs
}

/// Watches the folders and code search's on a background thread (serialized through `watcher_lifecycle` so stale tasks
/// never destroy newer watchers or double Linux inotify watches), and starts indexing when the model is ready.
fn watch_folders(app: &AppHandle) {
    let shell = app.state::<Arc<Shell>>().inner().clone();
    if shell.quitting.load(Ordering::SeqCst) {
        return;
    }
    let gen = shell.watch_gen.fetch_add(1, Ordering::SeqCst) + 1;
    let (folders, code_folders, skipped, code_skipped, skip_types) = {
        let settings = shell.settings.lock().unwrap();
        (
            shell.folders_from(&settings).into_iter().map(PathBuf::from).collect::<Vec<_>>(),
            shell.code_folders_from(&settings).into_iter().map(PathBuf::from).collect::<Vec<_>>(),
            settings.skipped.iter().map(PathBuf::from).collect::<Vec<_>>(),
            settings.code_skipped.iter().map(PathBuf::from).collect::<Vec<_>>(),
            settings.skip_types.clone(),
        )
    };
    let should_index = !folders.is_empty() || !code_folders.is_empty() || shell.needs_prune();
    changed(app);

    let bg_app = app.clone();
    let bg_shell = shell.clone();
    tauri::async_runtime::spawn_blocking(move || {
        let _lifecycle = bg_shell.watcher_lifecycle.lock().unwrap();
        if bg_shell.quitting.load(Ordering::SeqCst) || bg_shell.watch_gen.load(Ordering::SeqCst) != gen {
            return;
        }
        // Drop previous watchers before creating new ones to avoid doubling Linux inotify watches.
        let (old_main, old_code) = {
            let mut slots = bg_shell.watchers.lock().unwrap();
            (slots.main.take(), slots.code.take())
        };
        drop(old_main);
        drop(old_code);

        if bg_shell.quitting.load(Ordering::SeqCst) || bg_shell.watch_gen.load(Ordering::SeqCst) != gen {
            return;
        }
        let ignore_dirs = digup_ignore_dirs(&bg_shell);
        let new_main = (!folders.is_empty()).then(|| {
            let cb_app = bg_app.clone();
            // Bound `longest` to 30 s so continuous background writes (downloads/logs) never starve indexing forever.
            FolderWatcher::start(
                &folders,
                skipped,
                ignore_dirs.clone(),
                skip_types,
                Duration::from_secs(2),
                Duration::from_secs(30),
                false,
                move || run_index(&cb_app),
            )
        });
        let new_code = (!code_folders.is_empty()).then(|| {
            let cb_app = bg_app.clone();
            FolderWatcher::start(
                &code_folders,
                code_skipped,
                ignore_dirs,
                Vec::new(),
                Duration::from_secs(60),
                Duration::from_secs(600),
                true,
                move || sync_code(&cb_app),
            )
        });

        let (prev_main, prev_code) = {
            let mut slots = bg_shell.watchers.lock().unwrap();
            // Re-check `quitting` and `watch_gen` while holding `watchers` so `stop_helpers` can never miss a new watcher.
            if bg_shell.quitting.load(Ordering::SeqCst) || bg_shell.watch_gen.load(Ordering::SeqCst) != gen {
                drop(slots);
                drop(new_main);
                drop(new_code);
                return;
            }
            (
                std::mem::replace(&mut slots.main, new_main),
                std::mem::replace(&mut slots.code, new_code),
            )
        };
        drop(prev_main);
        drop(prev_code);
    });

    if should_index {
        run_index(app);
    }
}

/// Indexing may run: there's a model and a folder (from setup's folders step on), the speed check / device switch
/// isn't running, and indexing isn't paused or waiting for its hours.
fn may_index(shell: &Shell) -> bool {
    let has_any_folders = {
        let settings = shell.settings.lock().unwrap();
        !shell.folders_from(&settings).is_empty() || !shell.code_folders_from(&settings).is_empty()
    };
    // Removing the last folder still needs a helper to prune the index, even without a model.
    (shell.needs_prune() || (has_any_folders && shell.model_ready()))
        && !shell.is_measuring()
        && !shell.reconfiguring.load(Ordering::SeqCst)
        && !shell.quitting.load(Ordering::SeqCst)
        && {
            let status = shell.status.lock().unwrap();
            !status.paused && status.held_until.is_none()
        }
}

/// Has the index helper sync and index (off the main thread; launch args and `may_index` are evaluated inside
/// `IndexService::lifecycle` so concurrent calls never double-spawn or prematurely mark `--prune` complete).
fn run_index(app: &AppHandle) {
    let shell = app.state::<Arc<Shell>>().inner().clone();
    if !may_index(&shell) {
        return;
    }
    let app = app.clone();
    tauri::async_runtime::spawn_blocking(move || {
        let run_shell = shell.clone();
        let result = shell.index.run_with(move || {
            if !may_index(&run_shell) {
                return None;
            }
            run_shell.status.lock().unwrap().clear_failed();
            Some(run_shell.index_launch())
        });
        if let Err(error) = result {
            let message = format!("Indexing couldn't start: {error}");
            shell.metrics.lock().unwrap().record_error("index", &message);
            set_status(&app, &message);
        }
    });
}

/// Code changed in code search's folders: the code index syncs (off the main thread, serialized inside `lifecycle`).
fn sync_code(app: &AppHandle) {
    let shell = app.state::<Arc<Shell>>().inner().clone();
    if !may_index(&shell) {
        return;
    }
    let app = app.clone();
    tauri::async_runtime::spawn_blocking(move || {
        let run_shell = shell.clone();
        let result = shell.index.sync_code_with(move || {
            if !may_index(&run_shell) {
                return None;
            }
            run_shell.status.lock().unwrap().clear_failed();
            Some(run_shell.index_launch())
        });
        if let Err(error) = result {
            let message = format!("Indexing couldn't start: {error}");
            shell.metrics.lock().unwrap().record_error("index", &message);
            set_status(&app, &message);
        }
    });
}

/// Deletes the code index once code search is off (the helpers have let it go: the search service closes it when its
/// code folders go, an index helper without code folders never opens it). Tried for a while (Windows won't delete a
/// file still open), then at the next start.
fn delete_code_index(shell: &Arc<Shell>) {
    let shell = shell.clone();
    std::thread::spawn(move || {
        for _ in 0..30 {
            if !shell.code_folders().is_empty() || shell.quitting.load(Ordering::SeqCst) {
                return;   // turned on again meanwhile, or quitting
            }
            let files = shell.code_index_files();
            if files.iter().all(|file| std::fs::remove_file(file).is_ok() || !file.exists()) {
                if shell.settings.lock().unwrap().delete_code_index {
                    let _ = shell.update_settings_sync(|settings| {
                        settings.delete_code_index = false;
                    });
                }
                return;
            }
            std::thread::sleep(Duration::from_secs(2));
        }
    });
}

fn stop_helpers(app: &AppHandle) {
    let shell = app.state::<Arc<Shell>>();
    // Mark quitting, bump `watch_gen`, wake background timers, and drop watchers outside locks before stopping helpers
    // so nothing can respawn or leak a watcher during quit or update installation.
    shell.quitting.store(true, Ordering::SeqCst);
    shell.watch_gen.fetch_add(1, Ordering::SeqCst);
    shell.timers_gen.fetch_add(1, Ordering::SeqCst);
    shell.search.set_quitting(true);
    shell.shutdown_notify.notify_waiters();
    if let Some(tx) = shell.ui_tx.lock().unwrap().take() {
        let _ = tx.send(UiUpdate::Shutdown);
    }
    let (old_main, old_code) = {
        let mut slots = shell.watchers.lock().unwrap();
        (slots.main.take(), slots.code.take())
    };
    drop(old_main);
    drop(old_code);
    shell.model.stop();
    shell.index.stop();
    shell.search.stop();
}

fn quit(app: &AppHandle) {
    if let Some(window) = app.get_webview_window(WINDOW) {
        remember_place_with(&window, true);
    }
    stop_helpers(app);
    app.exit(0);
}

// MARK: Windows

/// The panel's window, hidden: fitted to the panel, or filling the screen with the panel centered in it.
fn make_panel(app: &AppHandle, centered: bool) -> tauri::Result<()> {
    let (label, page) = if centered { (CENTERED_PANEL, "index.html?fills") } else { (PANEL, "index.html") };
    let panel = WebviewWindowBuilder::new(app, label, WebviewUrl::App(page.into()))
        .title("DigUp")
        .inner_size(PANEL_WIDTH, FIELD_HEIGHT)
        .decorations(false)
        .transparent(true)
        .shadow(true)
        // GTK 3 makes a window that can't be resized at least 200 px tall when its content has no height of its own (a
        // web view's), so the field alone wouldn't fit; resizable, it takes the size asked for. It has no edges to drag.
        .resizable(cfg!(target_os = "linux"))
        .maximizable(false)
        .minimizable(false)
        .always_on_top(true)
        .visible_on_all_workspaces(true)
        .skip_taskbar(true)
        .visible(false)
        .build()?;
    #[cfg(target_os = "linux")]
    if centered {
        wayland::track(&panel);
    }
    *app.state::<Arc<Shell>>().panel_label.lock().unwrap() = label;
    let app = app.clone();
    panel.on_window_event(move |event| {
        // Like Spotlight: it steps away when you click elsewhere.
        if let WindowEvent::Focused(false) = event {
            if !app.state::<Arc<Shell>>().options.debug_show {
                hide_panel(app.clone());
            }
        }
    });
    Ok(())
}

fn panel_window(app: &AppHandle) -> Option<tauri::WebviewWindow> {
    let label = *app.state::<Arc<Shell>>().panel_label.lock().unwrap();
    app.get_webview_window(label)
}

/// Settings turned centering on or off: the panel's window is made the other way (a window can't change between the
/// two), then the old one goes.
fn remake_panel(app: &AppHandle) {
    let shell = app.state::<Arc<Shell>>().inner().clone();
    let old = panel_window(app);
    if old.as_ref().is_some_and(|panel| (panel.label() == CENTERED_PANEL) == shell.centers_panel()) {
        return;
    }
    if let Err(error) = make_panel(app, shell.centers_panel()) {
        eprintln!("digup-shell: can't make the panel: {error}");
        return;
    }
    if let Some(old) = old {
        let _ = old.destroy();
    }
}

fn show_panel(app: &AppHandle) {
    show_panel_with_token(app, None);
}

fn show_panel_with_token(app: &AppHandle, activation_token: Option<&str>) {
    let shell = app.state::<Arc<Shell>>().inner().clone();
    if !shell.is_set_up() {
        later(app, |app| {
            let _ = show_setup(app);
        });
        return;
    }
    let Some(panel) = panel_window(app) else { return };
    // Prewarm the query encoder in parallel with showing the panel (no-op if `search-service` isn't running).
    let warm = shell.clone();
    tauri::async_runtime::spawn(async move {
        let _ = warm.search.ask_if_running(json!({"op": "prewarm"})).await;
    });
    // On the screen with the pointer (falling back to primary), centered within `work_area`, a fifth of the way down.
    if panel.label() == CENTERED_PANEL {
        let _ = panel.maximize();
    } else {
        let screen = app
            .cursor_position()
            .ok()
            .and_then(|pointer| app.monitor_from_point(pointer.x, pointer.y).ok().flatten())
            .or_else(|| app.primary_monitor().ok().flatten());
        if let Some(screen) = screen {
            let scale = screen.scale_factor();
            let work = screen.work_area();
            let width = (PANEL_WIDTH * scale).round() as i32;
            let cur_h = panel
                .inner_size()
                .ok()
                .and_then(|s| panel.scale_factor().ok().map(|sf| s.to_logical::<f64>(sf).height))
                .filter(|h| h.is_finite() && *h >= FIELD_HEIGHT)
                .unwrap_or(FIELD_HEIGHT);
            let max_h = {
                let work_h = work.size.to_logical::<f64>(scale).height;
                if work_h.is_finite() && work_h > FIELD_HEIGHT {
                    (work_h - 48.0).clamp(FIELD_HEIGHT, 640.0)
                } else {
                    640.0
                }
            };
            let clamped_h = cur_h.clamp(FIELD_HEIGHT, max_h);
            let x = work.position.x + ((work.size.width as i32 - width) / 2).max(0);
            let y_max = work.position.y + (work.size.height as i32 - (clamped_h * scale).round() as i32).max(0);
            let y = (work.position.y + (work.size.height as f64 * 0.2) as i32).clamp(work.position.y, y_max);
            let _ = panel.set_position(PhysicalPosition::new(x, y));
            // Resync logical size after moving across monitors with different DPI scale factors.
            let _ = panel.set_size(LogicalSize::new(PANEL_WIDTH, clamped_h));
        }
    }
    #[cfg(target_os = "linux")]
    if let Some(token) = activation_token.filter(|t| !t.is_empty()) {
        use gtk::prelude::GtkWindowExt;
        if let Ok(gtk_win) = panel.gtk_window() {
            gtk_win.set_startup_id(token);
        }
    }
    #[cfg(not(target_os = "linux"))]
    let _ = activation_token;
    let _ = panel.show();
    let _ = panel.set_focus();
    let _ = panel.emit("panel-shown", ());
    if cfg!(debug_assertions) {
        println!("panel: shown");
    }
}

fn toggle_panel(app: &AppHandle) {
    toggle_panel_with_token(app, None);
}

fn toggle_panel_with_token(app: &AppHandle, activation_token: Option<&str>) {
    match panel_window(app) {
        Some(panel) if panel.is_visible().unwrap_or(false) => hide_panel(app.clone()),
        _ => show_panel_with_token(app, activation_token),
    }
}

/// The window: searches bigger than the panel (kind filters, a grid of pictures, the preview beside it), the home
/// DigUp opens to by hand, and its menu (Choose Folders, Index Now, Settings, Quit) where a desktop has no tray. It's
/// made when it opens and gone when it closes, so a closed window costs nothing. A search the panel hands over is in
/// `window_search`: a new window takes it as it loads, an open one is told once ready.
fn show_window(app: &AppHandle) -> tauri::Result<()> {
    let shell = app.state::<Arc<Shell>>().inner().clone();
    if let Some(window) = app.get_webview_window(WINDOW) {
        // Only emit `"window-search"` if `window.js` has already registered its listener via `window_info()`;
        // otherwise keep `window_search` queued so `window_info()` picks it up on boot.
        if shell.window_ready.load(Ordering::SeqCst) {
            let search = shell.window_search.lock().unwrap().take();
            if let Some(search) = search {
                let _ = window.emit("window-search", search.to_value());
            }
        }
        let _ = window.unminimize();
        let _ = window.show();
        let _ = window.set_focus();
        return Ok(());
    }
    shell.window_ready.store(false, Ordering::SeqCst);
    *shell.window_inner.lock().unwrap() = None;
    // Debug runs look at it hidden: a window on screen takes the keyboard.
    let hidden = shell.options.debug_window.is_some() && !shell.options.debug_show;
    let mut builder = WebviewWindowBuilder::new(app, WINDOW, WebviewUrl::App("window.html".into()))
        .title("DigUp")
        .min_inner_size(820.0, 520.0)
        .visible(false);
    // Where it was left, at the size it had, clamped to the target monitor's `work_area()`.
    let place = shell
        .settings
        .lock()
        .unwrap()
        .window
        .clone()
        .filter(|place| {
            place.width.is_finite()
                && place.height.is_finite()
                && place.width >= 820.0
                && place.height >= 520.0
        });
    let target_monitor_and_pos = place.as_ref().and_then(|place| {
        let (x, y) = place.x.zip(place.y)?;
        let mon = app.monitor_from_point(f64::from(x) + 40.0, f64::from(y) + 20.0).ok().flatten()?;
        Some((mon, (x, y)))
    });
    let position = target_monitor_and_pos.as_ref().map(|(_, pos)| *pos);
    let was_maximized = place.as_ref().is_some_and(|p| p.maximized);
    let (width, height) = match &place {
        Some(place) => {
            let monitor = target_monitor_and_pos
                .as_ref()
                .map(|(m, _)| m.clone())
                .or_else(|| app.cursor_position().ok().and_then(|p| app.monitor_from_point(p.x, p.y).ok().flatten()))
                .or_else(|| app.primary_monitor().ok().flatten());
            if let Some(screen) = monitor {
                let area = screen.work_area().size.to_logical::<f64>(screen.scale_factor());
                let max_w = area.width.max(820.0);
                let max_h = area.height.max(520.0);
                (place.width.clamp(820.0, max_w), place.height.clamp(520.0, max_h))
            } else {
                (place.width.max(820.0), place.height.max(520.0))
            }
        }
        None => window_size(app),
    };
    builder = builder.inner_size(width, height);
    if position.is_none() {
        builder = builder.center();
    }
    let window = builder.build()?;
    // Position before maximizing so a previously maximized window maximizes on its saved monitor, not the primary one.
    if let Some((x, y)) = position {
        let _ = window.set_position(PhysicalPosition::new(x, y));
    }
    if was_maximized {
        let _ = window.maximize();
    }
    if !hidden {
        let _ = window.show();
        let _ = window.set_focus();
    }
    let closing = window.clone();
    let event_shell = shell.clone();
    window.on_window_event(move |event| match event {
        WindowEvent::CloseRequested { .. } => {
            remember_place_with(&closing, false);
            *event_shell.window_inner.lock().unwrap() = None;
            event_shell.window_ready.store(false, Ordering::SeqCst);
        }
        WindowEvent::Destroyed => {
            *event_shell.window_inner.lock().unwrap() = None;
            event_shell.window_ready.store(false, Ordering::SeqCst);
        }
        _ => {}
    });
    Ok(())
}

/// Keeps the window's place as it closes (and as DigUp quits with it open), for the next time; skips hidden or
/// minimized windows (on Windows a minimized window reports `(-32000, -32000)`).
fn remember_place_with(window: &tauri::WebviewWindow, sync_save: bool) {
    let shell = window.state::<Arc<Shell>>().inner().clone();
    if !window.is_visible().unwrap_or(false) || window.is_minimized().unwrap_or(false) {
        return;
    }
    let maximized = window.is_maximized().unwrap_or(false);
    // Gather geometry outside `shell.settings` so no lock is held across window queries or disk I/O.
    let (dims, pos) = if !maximized {
        let reported = *shell.window_inner.lock().unwrap();
        let measured = || {
            window
                .inner_size()
                .ok()
                .zip(window.scale_factor().ok())
                .map(|(size, scale)| size.to_logical::<f64>(scale))
                .map(|size| (size.width, size.height))
        };
        let dims = reported
            .or_else(measured)
            .filter(|(w, h)| w.is_finite() && h.is_finite() && *w >= 820.0 && *h >= 520.0);
        let pos = if !shell.wayland {
            window
                .outer_position()
                .ok()
                .filter(|p| p.x > -30_000 && p.y > -30_000)
                .map(|p| (p.x, p.y))
        } else {
            None
        };
        (dims, pos)
    } else {
        (None, None)
    };

    let apply_place = move |settings: &mut Settings| {
        let mut place = settings.window.clone().unwrap_or_default();
        place.maximized = maximized;
        if let Some((width, height)) = dims {
            (place.width, place.height) = (width, height);
        }
        if let Some((x, y)) = pos {
            (place.x, place.y) = (Some(x), Some(y));
        }
        settings.window = Some(place);
    };
    if sync_save {
        let _ = shell.update_settings_sync(apply_place);
    } else {
        tauri::async_runtime::spawn_blocking(move || {
            let _ = shell.update_settings_sync(apply_place);
        });
    }
}

/// The window's size: 1040 × 700, or less on a small screen (a laptop's 1366 × 768 at 125% has 1093 × 614 to show
/// it in), but never under its least, 820 × 520.
fn window_size(app: &AppHandle) -> (f64, f64) {
    let screen = app.cursor_position().ok().and_then(|pointer| app.monitor_from_point(pointer.x, pointer.y).ok().flatten())
        .or_else(|| app.primary_monitor().ok().flatten());
    let Some(screen) = screen else { return (1040.0, 700.0) };
    let area = screen.work_area().size.to_logical::<f64>(screen.scale_factor());
    ((area.width * 0.9).clamp(820.0, 1040.0), (area.height * 0.9).clamp(520.0, 700.0))
}

/// Code search's folders: setup's folder list for code, with Save.
fn show_code_folders(app: &AppHandle) -> tauri::Result<()> {
    if let Some(window) = app.get_webview_window("code-folders") {
        let _ = window.unminimize();
        let _ = window.show();
        let _ = window.set_focus();
        return Ok(());
    }
    WebviewWindowBuilder::new(app, "code-folders", WebviewUrl::App("setup.html?code".into()))
        .title("Code Folders")
        .inner_size(720.0, 600.0)
        .resizable(false)
        .maximizable(false)
        .center()
        .build()?;
    Ok(())
}

/// The setup window (first launch, and Choose Folders… later). Debug runs that click through it keep it hidden.
fn show_setup(app: &AppHandle) -> tauri::Result<()> {
    if let Some(window) = app.get_webview_window("setup") {
        let _ = window.unminimize();
        let _ = window.show();
        let _ = window.set_focus();
        return Ok(());
    }
    let hidden = app.state::<Arc<Shell>>().options.debug_setup;
    let window = WebviewWindowBuilder::new(app, "setup", WebviewUrl::App("setup.html".into()))
        .title("Set Up DigUp")
        .inner_size(720.0, 600.0)
        .resizable(false)
        .maximizable(false)
        .center()
        .visible(!hidden)
        .build()?;
    // Restore the global shortcut if Setup is closed while the user was recording a new shortcut.
    let app_handle = app.clone();
    window.on_window_event(move |event| {
        if matches!(event, WindowEvent::CloseRequested { .. } | WindowEvent::Destroyed) {
            restore_held_hotkey(&app_handle);
        }
    });
    Ok(())
}

fn valid_settings_tab(tab: Option<&str>) -> Option<&'static str> {
    match tab.map(str::trim) {
        Some("general") => Some("general"),
        Some("folders") => Some("folders"),
        Some("code") => Some("code"),
        Some("storage") => Some("storage"),
        Some("diagnostics") => Some("diagnostics"),
        _ => None,
    }
}

/// Settings: opening at login, centering the panel (where the desktop places windows), and where the shortcut is.
fn show_settings(app: &AppHandle, tab: Option<&str>) -> tauri::Result<()> {
    let tab = valid_settings_tab(tab);
    if let Some(window) = app.get_webview_window("settings") {
        if let Some(tab) = tab {
            let _ = window.emit("settings-tab", tab);
        }
        let _ = window.unminimize();
        let _ = window.show();
        let _ = window.set_focus();
        return Ok(());
    }
    let shell = app.state::<Arc<Shell>>().inner().clone();
    let options = &shell.options;
    let url = match tab {
        Some(tab) => format!("settings.html?tab={tab}"),
        None => "settings.html".to_string(),
    };
    let window = WebviewWindowBuilder::new(app, "settings", WebviewUrl::App(url.into()))
        .title("DigUp Settings")
        .inner_size(680.0, 640.0)
        .min_inner_size(580.0, 520.0)
        .resizable(true)
        .maximizable(true)
        .center()
        .visible(!options.debug_settings || options.debug_show)
        .build()?;
    // Restore the global shortcut if Settings is closed while the user was recording a new shortcut.
    let app_handle = app.clone();
    window.on_window_event(move |event| {
        if matches!(event, WindowEvent::CloseRequested { .. } | WindowEvent::Destroyed) {
            restore_held_hotkey(&app_handle);
        }
    });
    Ok(())
}

/// What the Settings window shows (offloaded off the main thread so storage sizing and editor discovery never stall UI).
#[tauri::command]
async fn settings_info(app: AppHandle, shell: State<'_, Arc<Shell>>) -> Result<Value, String> {
    let shell = shell.inner().clone();
    tokio::task::spawn_blocking(move || {
        let settings = shell.settings.lock().unwrap().clone();
        let device_pref = settings.effective_device().unwrap_or("auto");
        let has_npu = has_intel_npu();
        let has_intel_gpu_hw = has_intel_gpu();
        let has_vulkan_gpu_hw = has_vulkan_gpu();
        let active = active_device(&shell);
        let active_backend = active_backend_for(
            active.as_deref(),
            device_pref,
            has_npu,
            has_intel_gpu_hw,
            has_vulkan_gpu_hw,
            cfg!(target_os = "macos"),
        );
        let uses_openvino = active_backend == "openvino";
        let available_devices = build_available_devices(
            has_npu,
            has_intel_gpu_hw,
            has_vulkan_gpu_hw,
            cfg!(target_os = "macos"),
            device_pref,
        );
        let speed_checking = shell.is_measuring();
        let folders = shell.folders_from(&settings);
        let code_folders = shell.code_folders_from(&settings);
        json!({
            "openAtLogin": shell.opens_at_login() && app.autolaunch().is_enabled().unwrap_or(false),
            "canOpenAtLogin": shell.opens_at_login(),
            "centered": settings.center_panel,
            "processorOnly": settings.processor_only || device_pref == "cpu",
            "devicePreference": device_pref,
            "device_preference": device_pref,
            "hasIntelNpu": has_npu,
            "has_npu": has_npu,
            "hasIntelGpu": has_intel_gpu_hw,
            "has_intel_gpu": has_intel_gpu_hw,
            "hasVulkanGpu": has_vulkan_gpu_hw,
            "has_vulkan_gpu": has_vulkan_gpu_hw,
            "usesOpenVino": uses_openvino,
            "uses_openvino": uses_openvino,
            "activeBackend": active_backend,
            "active_backend": active_backend,
            "availableDevices": available_devices,
            "available_devices": available_devices,
            "speed_checking": speed_checking,
            "speedChecking": speed_checking,
            "activeDevice": active,
            // Windows' tray reports clicks (Linux's open the menu, a Mac's too).
            "canChooseTrayClick": cfg!(windows),
            "trayClick": if settings.tray_click == "panel" { "panel" } else { "window" },
            "canCenter": shell.wayland,
            "hotkey": shell.hotkey_text(),
            "shortcut": {"method": shell.shortcut.name(), "command": hotkey::toggle_command()},
            "canUseCopilotKey": cfg!(windows),
            "copilotKey": cfg!(windows) && settings.copilot_key,
            "folders": folders,
            "skipped": settings.skipped,
            "skipTypes": settings.skip_types,
            "indexHours": {"on": settings.index_hours_on, "start": settings.index_hours.start, "end": settings.index_hours.end},
            "storage": storage(&shell),
            "code": {
                "folders": code_folders,
                "skipped": settings.code_skipped,
                "editor": if settings.code_editor == "default" { "default" } else {
                    editors::chosen(&settings.code_editor).map(|(editor, _)| editor.id).unwrap_or("default")
                },
                "editors": editors::installed().iter().map(|(editor, _)| json!({"id": editor.id, "name": editor.name}))
                    .collect::<Vec<_>>(),
            },
            "state": shell.snapshot(),
            "updateChecks": !settings.update_checks_off,
            "installsUpdates": updates::installs_itself(),
            "version": app.package_info().version.to_string(),
            "licenses": licenses_file(&app).is_some(),
            "debug": shell.options.debug_settings,
        })
    })
    .await
    .map_err(|error| error.to_string())
}

/// Cached `dir_size(models)` (30 s TTL, invalidated on model download/file events).
fn cached_models_bytes(shell: &Shell, models: &Path) -> u64 {
    if let Some((at, bytes)) = *shell.models_size_cache.lock().unwrap() {
        if at.elapsed() < MODELS_SIZE_CACHE_TTL {
            return bytes;
        }
    }
    let bytes = dir_size(models);
    *shell.models_size_cache.lock().unwrap() = Some((Instant::now(), bytes));
    bytes
}

/// Where the model and the index are, and how big the index and models are on disk.
fn storage(shell: &Shell) -> Value {
    let index = shell.options.index_folder();
    let size = |name: &str| -> u64 {
        let Some(index) = &index else { return 0 };
        ["", "-wal", "-shm"]
            .iter()
            .filter_map(|end| std::fs::metadata(index.join(format!("{name}{end}"))).ok())
            .map(|file| file.len())
            .sum()
    };
    let models = models_folder(shell);
    let models_bytes = models.as_deref().map(|p| cached_models_bytes(shell, p)).unwrap_or(0);
    json!({
        "index": index.as_ref().map(|folder| folder.display().to_string()),
        "indexBytes": size("index.sqlite"),
        "codeBytes": size("code.sqlite"),
        "models": models.map(|folder| folder.display().to_string()),
        "modelsBytes": models_bytes,
        "logs": shell.logs.display().to_string(),
    })
}

fn dir_size(path: &Path) -> u64 {
    let mut total = 0u64;
    let Ok(entries) = std::fs::read_dir(path) else { return 0 };
    for entry in entries.flatten() {
        let Ok(file_type) = entry.file_type() else { continue };
        if file_type.is_symlink() {
            continue;
        }
        let entry_path = entry.path();
        if file_type.is_dir() {
            total = total.saturating_add(dir_size(&entry_path));
        } else if file_type.is_file() {
            if let Ok(meta) = std::fs::symlink_metadata(&entry_path) {
                if !meta.file_type().is_symlink() && meta.is_file() {
                    total = total.saturating_add(meta.len());
                }
            }
        }
    }
    total
}

const ALLOWED_LOG_NAMES: [&str; 7] = [
    "index.log",
    "search.log",
    "model.log",
    "speed.log",
    "worker.log",
    "worker-query.log",
    "updates.log",
];

/// Resolves an allowed log filename to its actual directory: Swift helpers write `worker.log` and `worker-query.log`
/// inside the index folder, while all shell-managed logs live in `logs_dir`.
fn resolve_log_path_in(logs_dir: &Path, index_dir: Option<&Path>, name: &str) -> Option<PathBuf> {
    if !ALLOWED_LOG_NAMES.contains(&name) {
        return None;
    }
    match name {
        "worker.log" | "worker-query.log" => index_dir.map(|dir| dir.join(name)),
        _ => Some(logs_dir.join(name)),
    }
}

fn resolve_log_path(shell: &Shell, name: &str) -> Option<PathBuf> {
    resolve_log_path_in(&shell.logs, shell.options.index_folder().as_deref(), name)
}

/// Reads the last `max_lines` lines (bounded to the trailing 32 KB) of a log file without scanning multi-MB logs.
fn read_log_tail_file(path: &Path, max_lines: usize, redact: bool) -> Value {
    use std::io::{Read, Seek, SeekFrom};
    let Ok(mut file) = std::fs::File::open(path) else {
        return json!({"exists": false, "bytes": 0, "tail": []});
    };
    let len = file.metadata().map(|m| m.len()).unwrap_or(0);
    const MAX_TAIL_BYTES: u64 = 32 * 1024;
    let offset = len.saturating_sub(MAX_TAIL_BYTES);
    if offset > 0 && file.seek(SeekFrom::Start(offset)).is_err() {
        return json!({"exists": true, "bytes": len, "tail": []});
    }
    let mut bytes = Vec::new();
    if file.read_to_end(&mut bytes).is_err() {
        return json!({"exists": true, "bytes": len, "tail": []});
    }
    let text = String::from_utf8_lossy(&bytes);
    let body = if offset > 0 {
        text.split_once('\n').map_or(text.as_ref(), |(_, rest)| rest)
    } else {
        text.as_ref()
    };
    let all_lines: Vec<&str> = body.lines().collect();
    let start = all_lines.len().saturating_sub(max_lines);
    let tail: Vec<Value> = all_lines[start..]
        .iter()
        .map(|line| {
            if redact {
                Value::String(metrics::redact_paths(line))
            } else {
                Value::String((*line).to_string())
            }
        })
        .collect();
    json!({"exists": true, "bytes": len, "tail": tail})
}

/// Live log tailing command for Diagnostics Log Viewer (whitelisted filenames only; optional home-path redaction).
#[tauri::command]
async fn read_log_tail(
    shell: State<'_, Arc<Shell>>,
    name: String,
    lines: Option<usize>,
    redact: Option<bool>,
) -> Result<Value, String> {
    if !ALLOWED_LOG_NAMES.contains(&name.as_str()) {
        return Err(format!("unknown log file: {name}"));
    }
    let Some(path) = resolve_log_path(&shell, &name) else {
        return Ok(json!({"exists": false, "bytes": 0, "tail": []}));
    };
    let max_lines = lines.unwrap_or(80).clamp(1, 500);
    let redact = redact.unwrap_or(false);
    tokio::task::spawn_blocking(move || read_log_tail_file(&path, max_lines, redact))
        .await
        .map_err(|error| error.to_string())
}

/// Lightweight, sub-millisecond live metrics & status snapshot purely from in-memory state (ZERO subprocesses).
#[tauri::command]
fn metrics_snapshot(shell: State<'_, Arc<Shell>>) -> Value {
    let device_pref = shell.settings.lock().unwrap().effective_device().unwrap_or("auto").to_string();
    let has_npu = has_intel_npu();
    let has_intel_gpu_hw = has_intel_gpu();
    let has_vulkan_gpu_hw = has_vulkan_gpu();
    let active = active_device(&shell);
    let active_backend = active_backend_for(
        active.as_deref(),
        &device_pref,
        has_npu,
        has_intel_gpu_hw,
        has_vulkan_gpu_hw,
        cfg!(target_os = "macos"),
    );
    let uses_openvino = active_backend == "openvino";
    let available_devices = build_available_devices(
        has_npu,
        has_intel_gpu_hw,
        has_vulkan_gpu_hw,
        cfg!(target_os = "macos"),
        &device_pref,
    );
    let speed_checking = shell.is_measuring();
    let metrics_snap = shell.metrics.lock().unwrap().snapshot();
    let status_snap = shell.snapshot();
    json!({
        "metrics": metrics_snap,
        "status": status_snap,
        "activeDevice": active,
        "device_preference": &device_pref,
        "devicePreference": &device_pref,
        "has_npu": has_npu,
        "hasIntelNpu": has_npu,
        "has_intel_gpu": has_intel_gpu_hw,
        "hasIntelGpu": has_intel_gpu_hw,
        "has_vulkan_gpu": has_vulkan_gpu_hw,
        "hasVulkanGpu": has_vulkan_gpu_hw,
        "uses_openvino": uses_openvino,
        "usesOpenVino": uses_openvino,
        "active_backend": active_backend,
        "activeBackend": active_backend,
        "available_devices": available_devices,
        "availableDevices": available_devices,
        "speed_checking": speed_checking,
        "speedChecking": speed_checking,
        "helpers": {
            "search": shell.search.pid(),
            "index": shell.index.pid(),
            "model": shell.model.pid(),
        },
    })
}

/// Singleflight wrapper around `digup doctor --json` so concurrent callers share one probe instead of spawning
/// duplicate 15 s subprocesses, while generation-tagging prevents stale results from repopulating `doctor_cache`
/// after a device switch, benchmark, or retry_failed invalidation.
fn run_doctor_singleflight(shell: &Arc<Shell>) -> Value {
    let (start_gen, slot, is_leader) = {
        let mut flight = shell.doctor_flight.lock().unwrap();
        let current_gen = shell.doctor_gen.load(Ordering::SeqCst);
        if let Some((slot_gen, existing)) = flight.as_ref() {
            if *slot_gen == current_gen {
                (*slot_gen, existing.clone(), false)
            } else {
                let created: DoctorFlightSlot = Arc::new((Mutex::new(None), Condvar::new()));
                *flight = Some((current_gen, created.clone()));
                (current_gen, created, true)
            }
        } else {
            let created: DoctorFlightSlot = Arc::new((Mutex::new(None), Condvar::new()));
            *flight = Some((current_gen, created.clone()));
            (current_gen, created, true)
        }
    };

    if !is_leader {
        let (lock, cv) = &*slot;
        let mut guard = lock.lock().unwrap();
        while guard.is_none() {
            guard = cv.wait(guard).unwrap();
        }
        return guard.clone().unwrap_or_else(|| json!({"error": "digup doctor failed"}));
    }

    struct FlightReset<'a> {
        shell: &'a Arc<Shell>,
        slot: &'a DoctorFlightSlot,
        finished: bool,
    }
    impl Drop for FlightReset<'_> {
        fn drop(&mut self) {
            if !self.finished {
                {
                    let mut flight = self.shell.doctor_flight.lock().unwrap();
                    if flight.as_ref().is_some_and(|(_, cur)| Arc::ptr_eq(cur, self.slot)) {
                        *flight = None;
                    }
                }
                let (lock, cv) = &**self.slot;
                let mut g = lock.lock().unwrap();
                if g.is_none() {
                    *g = Some(json!({"error": "digup doctor aborted"}));
                }
                cv.notify_all();
            }
        }
    }

    let mut reset = FlightReset { shell, slot: &slot, finished: false };
    let mut command = helper::command(&shell.options.helper);
    command.arg("doctor").arg("--json");
    command.args(shell.index_arguments());
    if let Some(models) = &shell.options.models {
        command.args(["--models", &models.display().to_string()]);
    }
    command.args(["--logs", &shell.logs.display().to_string()]);
    command.envs(shell.helper_env());
    let fresh = match helper::run_with_timeout(command, DOCTOR_TIMEOUT) {
        Ok((status, stdout)) => String::from_utf8_lossy(&stdout)
            .lines()
            .filter_map(|line| serde_json::from_str::<Value>(line).ok())
            .last()
            .unwrap_or_else(|| json!({"error": format!("digup doctor exited {status}")})),
        Err(error) => json!({"error": format!("digup doctor failed: {error}")}),
    };
    if fresh.get("error").is_none() {
        let mut cache = shell.doctor_cache.lock().unwrap();
        if shell.doctor_gen.load(Ordering::SeqCst) == start_gen {
            *cache = Some((Instant::now(), fresh.clone()));
        }
    }
    {
        let mut flight = shell.doctor_flight.lock().unwrap();
        if flight.as_ref().is_some_and(|(_, cur)| Arc::ptr_eq(cur, &slot)) {
            *flight = None;
        }
    }
    {
        let (lock, cv) = &*slot;
        *lock.lock().unwrap() = Some(fresh.clone());
        cv.notify_all();
    }
    reset.finished = true;
    fresh
}

/// Runs `digup doctor --json` (with a 60 s in-memory cache, singleflight deduplication, and hard 15 s timeout) and
/// merges live shell metrics, status, health checks, logs, and settings.
fn build_diagnostics(app: &AppHandle, shell: &Arc<Shell>, refresh: bool) -> Value {
    let cached = if !refresh {
        let guard = shell.doctor_cache.lock().unwrap();
        guard
            .as_ref()
            .and_then(|(at, value)| (at.elapsed() < DOCTOR_CACHE_TTL).then(|| value.clone()))
    } else {
        None
    };

    let mut doctor = match cached {
        Some(value) => value,
        None => run_doctor_singleflight(shell),
    };

    // Supplement log tails with shell-owned logs (`search.log`, `updates.log`) and fallbacks when doctor fails.
    let mut logs_map = doctor
        .get("logs")
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_default();
    for always_fresh in ["search.log", "updates.log"] {
        if let Some(path) = resolve_log_path(shell, always_fresh) {
            logs_map.insert(always_fresh.to_string(), read_log_tail_file(&path, 80, false));
        }
    }
    for fallback in ["index.log", "model.log", "speed.log", "worker.log", "worker-query.log"] {
        if !logs_map.contains_key(fallback) {
            let entry = resolve_log_path(shell, fallback)
                .map(|path| read_log_tail_file(&path, 80, false))
                .unwrap_or_else(|| json!({"exists": false, "bytes": 0, "tail": []}));
            logs_map.insert(fallback.to_string(), entry);
        }
    }
    if let Some(obj) = doctor.as_object_mut() {
        if !obj.contains_key("error") {
            obj.insert("logs".to_string(), Value::Object(logs_map.clone()));
        }
    }

    let device_pref = shell.settings.lock().unwrap().effective_device().unwrap_or("auto").to_string();
    let has_npu = has_intel_npu();
    let has_intel_gpu_hw = has_intel_gpu();
    let has_vulkan_gpu_hw = has_vulkan_gpu();
    let speed_checking = shell.is_measuring();
    let active = active_device(shell);
    let active_backend = active_backend_for(
        active.as_deref(),
        &device_pref,
        has_npu,
        has_intel_gpu_hw,
        has_vulkan_gpu_hw,
        cfg!(target_os = "macos"),
    );
    let uses_openvino = active_backend == "openvino";
    let available_devices = build_available_devices(
        has_npu,
        has_intel_gpu_hw,
        has_vulkan_gpu_hw,
        cfg!(target_os = "macos"),
        &device_pref,
    );
    let status_snap = shell.snapshot();
    let metrics_snap = shell.metrics.lock().unwrap().snapshot();
    let checks = metrics::build_health_checks(
        &status_snap,
        &doctor,
        &metrics_snap,
        has_npu,
        has_intel_gpu_hw,
        speed_checking,
        &device_pref,
        active.as_deref(),
    );
    json!({
        "version": app.package_info().version.to_string(),
        "activeDevice": active,
        "device_preference": &device_pref,
        "devicePreference": &device_pref,
        "has_npu": has_npu,
        "hasIntelNpu": has_npu,
        "has_intel_gpu": has_intel_gpu_hw,
        "hasIntelGpu": has_intel_gpu_hw,
        "has_vulkan_gpu": has_vulkan_gpu_hw,
        "hasVulkanGpu": has_vulkan_gpu_hw,
        "uses_openvino": uses_openvino,
        "usesOpenVino": uses_openvino,
        "active_backend": active_backend,
        "activeBackend": active_backend,
        "available_devices": available_devices,
        "availableDevices": available_devices,
        "speed_checking": speed_checking,
        "speedChecking": speed_checking,
        "status": status_snap,
        "storage": storage(shell),
        "metrics": metrics_snap,
        "checks": checks,
        "doctor": doctor,
        "logs": Value::Object(logs_map),
        "helpers": {
            "search": shell.search.pid(),
            "index": shell.index.pid(),
            "model": shell.model.pid(),
        },
    })
}

#[tauri::command]
async fn diagnostics_info(app: AppHandle, shell: State<'_, Arc<Shell>>, refresh: Option<bool>) -> Result<Value, String> {
    let shell = shell.inner().clone();
    let refresh = refresh.unwrap_or(false);
    tokio::task::spawn_blocking(move || build_diagnostics(&app, &shell, refresh))
        .await
        .map_err(|error| error.to_string())
}

#[tauri::command]
async fn diagnostics_snapshot(app: AppHandle, shell: State<'_, Arc<Shell>>) -> Result<Value, String> {
    diagnostics_info(app, shell, Some(false)).await
}

#[tauri::command]
async fn copy_diagnostics(
    window: tauri::WebviewWindow,
    app: AppHandle,
    shell: State<'_, Arc<Shell>>,
    include_logs: Option<bool>,
    refresh: Option<bool>,
) -> Result<String, String> {
    let shell = shell.inner().clone();
    let include_logs = include_logs.unwrap_or(true);
    let refresh = refresh.unwrap_or(false);
    let report = tokio::task::spawn_blocking(move || {
        let snap = build_diagnostics(&app, &shell, refresh);
        metrics::format_markdown_report_with_options(&snap, include_logs)
    })
    .await
    .map_err(|error| error.to_string())?;
    let report_copy = report.clone();
    tokio::task::spawn_blocking(move || clipboard::copy_text(&window, &report_copy))
        .await
        .map_err(|error| error.to_string())??;
    Ok(report)
}

/// Saves a redacted diagnostics report (`.md` or `.json`) via the native save dialog. Returns `Some(path)` or `None`
/// if the user cancelled.
#[tauri::command]
async fn export_diagnostics(
    app: AppHandle,
    shell: State<'_, Arc<Shell>>,
    include_logs: Option<bool>,
) -> Result<Option<String>, String> {
    let (tx, rx) = tokio::sync::oneshot::channel();
    app.dialog()
        .file()
        .set_title("Export Diagnostics Report")
        .set_file_name("digup-diagnostics.md")
        .add_filter("Markdown Report", &["md"])
        .add_filter("JSON Report", &["json"])
        .save_file(move |picked| {
            let _ = tx.send(picked);
        });
    let Some(picked) = rx.await.ok().flatten() else {
        return Ok(None);
    };
    let path = picked.into_path().map_err(|error| error.to_string())?;
    let shell = shell.inner().clone();
    let include_logs = include_logs.unwrap_or(true);
    let saved = tokio::task::spawn_blocking(move || -> Result<String, String> {
        let mut snap = build_diagnostics(&app, &shell, false);
        let is_json = path
            .extension()
            .and_then(|e| e.to_str())
            .is_some_and(|e| e.eq_ignore_ascii_case("json"));
        let contents = if is_json {
            if !include_logs {
                if let Some(obj) = snap.as_object_mut() {
                    obj.remove("logs");
                }
                if let Some(doc) = snap.get_mut("doctor").and_then(Value::as_object_mut) {
                    doc.remove("logs");
                }
            }
            metrics::redact_value(&mut snap);
            serde_json::to_string_pretty(&snap).map_err(|error| error.to_string())?
        } else {
            metrics::format_markdown_report_with_options(&snap, include_logs)
        };
        std::fs::write(&path, contents).map_err(|error| format!("couldn't write report: {error}"))?;
        Ok(path.display().to_string())
    })
    .await
    .map_err(|error| error.to_string())??;
    Ok(Some(saved))
}

#[tauri::command]
async fn open_logs_folder(app: AppHandle, shell: State<'_, Arc<Shell>>) -> Result<(), String> {
    let logs = shell.logs.clone();
    let _ = tokio::task::spawn_blocking(move || {
        let _ = std::fs::create_dir_all(&logs);
        launch::open_folder(&logs.display().to_string())
    })
    .await
    .map_err(|error| error.to_string())??;
    let _ = app;
    Ok(())
}

#[tauri::command]
async fn rerun_speed_check(app: AppHandle, shell: State<'_, Arc<Shell>>) -> Result<(), String> {
    let _reconfig_serial = shell.reconfig_lock.lock().await;
    if shell.quitting.load(Ordering::SeqCst) {
        return Ok(());
    }
    if shell.reconfiguring.load(Ordering::SeqCst) || !shell.model_ready() {
        return Err("Wait for the model download to finish before running a benchmark.".into());
    }
    let my_gen = {
        let mut speed = shell.speed.lock().unwrap();
        if speed.measuring {
            return Err("A benchmark is already running.".into());
        }
        speed.try_claim(true).expect("not measuring")
    };
    let mut guard = MeasuringGuard { shell: shell.inner().clone(), app: app.clone(), disarmed: false };
    shell.status.lock().unwrap().measuring = true;
    clear_index_active(&shell);
    changed(&app);
    let stopping = shell.inner().clone();
    tokio::task::spawn_blocking(move || {
        stopping.search.stop();
        stopping.index.stop();
    })
    .await
    .map_err(|error| error.to_string())?;
    let quitting = shell.quitting.load(Ordering::SeqCst);
    let reconfiguring = shell.reconfiguring.load(Ordering::SeqCst);
    let model_ready = shell.model_ready();
    let gen_matches = shell.speed.lock().unwrap().gen == my_gen;
    if quitting || reconfiguring || !model_ready || !gen_matches {
        let outcome = shell
            .speed
            .lock()
            .unwrap()
            .finish(my_gen, !quitting && !reconfiguring && model_ready);
        let still_measuring = matches!(outcome, SpeedFinish::Rerun(_));
        shell.status.lock().unwrap().measuring = still_measuring;
        guard.disarm();
        if !quitting {
            changed(&app);
        }
        if let SpeedFinish::Rerun(next_gen) = outcome {
            spawn_speed_check(&app, false, true, next_gen);
        }
        return Ok(());
    }
    guard.disarm();
    spawn_speed_check(&app, false, true, my_gen);
    Ok(())
}

/// Retries a failed or stalled model / OpenVINO runtime download (Setup & Settings).
#[tauri::command]
async fn retry_model_download(app: AppHandle, shell: State<'_, Arc<Shell>>) -> Result<(), String> {
    shell.model_rerun.store(false, Ordering::SeqCst);
    shell.models_changed.store(true, Ordering::SeqCst);
    let checking = json!({"state": "checking"});
    *shell.model_state.lock().unwrap() = checking.clone();
    let _ = app.emit("model", checking);
    changed(&app);
    let shell_bg = shell.inner().clone();
    let launch = shell_bg.download_launch();
    let result = tokio::task::spawn_blocking(move || {
        shell_bg.model.stop();
        shell_bg.model.run(&launch)
    })
    .await
    .map_err(|error| error.to_string())?;
    if let Err(error) = result {
        model_event(&app, json!({"event": "error", "message": &error}));
        return Err(error);
    }
    Ok(())
}

/// Restarts `search-service` and prewarms the query encoder (Settings → Diagnostics recovery action).
#[tauri::command]
async fn restart_search_encoder(app: AppHandle, shell: State<'_, Arc<Shell>>) -> Result<(), String> {
    if shell.quitting.load(Ordering::SeqCst) {
        return Err("DigUp is closing.".into());
    }
    if !shell.model_ready() {
        return Err("Wait for the model download to finish before restarting the encoder.".into());
    }
    if shell.is_measuring() || shell.reconfiguring.load(Ordering::SeqCst) {
        return Err("Wait for the current benchmark or device switch to finish before restarting the encoder.".into());
    }
    let shell_stop = shell.inner().clone();
    tokio::task::spawn_blocking(move || {
        shell_stop.search.stop();
    })
    .await
    .map_err(|error| error.to_string())?;
    changed(&app);
    if shell.quitting.load(Ordering::SeqCst)
        || !shell.model_ready()
        || shell.is_measuring()
        || shell.reconfiguring.load(Ordering::SeqCst)
    {
        return Err("Encoder restart cancelled while DigUp is busy.".into());
    }
    let reply = shell.search.ask(json!({"op": "prewarm"})).await?;
    changed(&app);
    if reply.get("encoder").and_then(Value::as_str) == Some("unavailable") {
        let err = shell
            .metrics
            .lock()
            .unwrap()
            .snapshot()
            .pointer("/search/encoder/error")
            .and_then(Value::as_str)
            .map(metrics::redact_paths)
            .unwrap_or_else(|| "Search encoder failed to start".to_string());
        return Err(err);
    }
    Ok(())
}

/// Restores the global shortcut if Settings or Setup closed while `hold_hotkey(true)` was active.
fn restore_held_hotkey(app: &AppHandle) {
    let shell = app.state::<Arc<Shell>>();
    if shell.hotkey_held.swap(false, Ordering::SeqCst) && shell.shortcut == Method::Grab {
        let hotkey = shell.hotkey();
        let shortcuts = app.global_shortcut();
        if !shortcuts.is_registered(hotkey.as_str()) {
            let _ = shortcuts.register(hotkey.as_str());
        }
    }
}

/// Settings → General, recording a new shortcut: the current one is let go meanwhile (`held`), so that pressing it
/// reaches the page instead of opening the panel, and taken again after.
#[tauri::command]
fn hold_hotkey(app: AppHandle, shell: State<'_, Arc<Shell>>, held: bool) {
    if shell.shortcut != Method::Grab {
        return;
    }
    shell.hotkey_held.store(held, Ordering::SeqCst);
    let hotkey = shell.hotkey();
    let shortcuts = app.global_shortcut();
    if held {
        let _ = shortcuts.unregister(hotkey.as_str());
    } else if !shortcuts.is_registered(hotkey.as_str()) {
        let _ = shortcuts.register(hotkey.as_str());
    }
}

/// Compares two accelerator strings semantically by parsed `Shortcut` (so `CommandOrControl+Shift+Space` matches
/// `Ctrl+Shift+Space` on Windows/Linux and `Cmd+Shift+Space` on macOS).
fn shortcuts_equal(a: &str, b: &str) -> bool {
    match (a.parse::<Shortcut>(), b.parse::<Shortcut>()) {
        (Ok(pa), Ok(pb)) => pa == pb,
        _ => a == b,
    }
}

/// Settings → General: a new shortcut for the panel, where DigUp grabs it itself (Windows, X11; GNOME and KDE keep it in
/// their own settings). Registers and saves before unregistering the old shortcut, rolling back cleanly if saving fails,
/// and keeps the tray's `Search…` accelerator in sync.
#[tauri::command]
async fn set_hotkey(app: AppHandle, shell: State<'_, Arc<Shell>>, hotkey: String) -> Result<String, String> {
    if shell.shortcut != Method::Grab {
        return Err("This desktop keeps the shortcut in its own settings.".into());
    }
    let new_parsed = hotkey
        .parse::<Shortcut>()
        .map_err(|_| format!("{} isn't a valid shortcut.", shortcut_text(&hotkey)))?;
    let old = shell.hotkey();
    let old_parsed = old.parse::<Shortcut>().ok();
    let same_shortcut = shortcuts_equal(&hotkey, &old);
    let shortcuts = app.global_shortcut();
    if !same_shortcut {
        shortcuts
            .register(new_parsed)
            .map_err(|_| format!("{} can't be used: another app may have it.", shortcut_text(&hotkey)))?;
        let new_hotkey = hotkey.clone();
        let save_result = update_settings(shell.inner(), move |settings| {
            settings.hotkey = new_hotkey;
        })
        .await;
        if let Err(error) = save_result {
            let _ = shortcuts.unregister(new_parsed);
            if let Some(old_sc) = old_parsed {
                if !shortcuts.is_registered(old_sc) {
                    let _ = shortcuts.register(old_sc);
                }
            }
            return Err(error);
        }
        if let Some(old_sc) = old_parsed {
            if shortcuts.is_registered(old_sc) {
                let _ = shortcuts.unregister(old_sc);
            }
        }
    } else {
        if !shortcuts.is_registered(new_parsed) {
            shortcuts
                .register(new_parsed)
                .map_err(|_| format!("{} can't be used: another app may have it.", shortcut_text(&hotkey)))?;
        }
        if hotkey != old {
            let new_hotkey = hotkey.clone();
            update_settings(shell.inner(), move |settings| {
                settings.hotkey = new_hotkey;
            })
            .await?;
        }
    }
    shell.hotkey_held.store(false, Ordering::SeqCst);
    shell.status.lock().unwrap().hotkey_error = None;
    if let Some(search_item) = shell.search_item.lock().unwrap().as_ref() {
        let _ = search_item.set_accelerator(Some(hotkey.as_str()));
    }
    changed(&app);
    Ok(shell.hotkey_text())
}

/// Settings → General (Windows): listen for the dedicated Copilot key (`Win+Shift+F23`) alongside the regular shortcut.
#[tauri::command]
async fn set_copilot_key(app: AppHandle, shell: State<'_, Arc<Shell>>, on: bool) -> Result<(), String> {
    #[cfg(windows)]
    {
        let prev = shell.settings.lock().unwrap().copilot_key;
        if on {
            let pressed = app.clone();
            hotkey::copilot::start(move || later(&pressed, toggle_panel))?;
        } else {
            hotkey::copilot::stop();
        }
        let save_result = update_settings(shell.inner(), move |settings| {
            settings.copilot_key = on;
        })
        .await;
        if let Err(error) = save_result {
            if prev {
                let pressed = app.clone();
                let _ = hotkey::copilot::start(move || later(&pressed, toggle_panel));
            } else {
                hotkey::copilot::stop();
            }
            return Err(error);
        }
        let _ = app.emit("copilot-key", on);
        Ok(())
    }
    #[cfg(not(windows))]
    {
        let _ = (app, shell, on);
        Err("The Copilot key option is available on Windows only.".into())
    }
}

/// Settings → Folders: stops searching a folder (and what's skipped inside it); its files leave the index.
#[tauri::command]
async fn remove_folder(app: AppHandle, shell: State<'_, Arc<Shell>>, folder: String) -> Result<(), String> {
    update_settings_with_prune(shell.inner(), move |settings| {
        settings.folders.retain(|path| !watcher::same_path(path, &folder));
        settings.skipped.retain(|path| !watcher::path_is_under(path, &folder));
        (true, ())
    })
    .await?;
    apply_folders(&app);
    Ok(())
}

/// The folders with code offered for code search: the home folder's (`code.rs`), or `--offer-code`'s; none in a dev run
/// without it, which never offers real folders. Uses Tauri's `document_dir()` and `desktop_dir()` so OneDrive Known
/// Folder Move and localized Windows installs are discovered cleanly.
fn offered_code(app: &AppHandle, shell: &Shell) -> Vec<String> {
    let folders = match (&shell.options.offered_code, shell.dev_run()) {
        (Some(folders), _) => folders.clone(),
        (None, true) => Vec::new(),
        (None, false) => app
            .path()
            .home_dir()
            .map(|home| {
                let mut parents = Vec::new();
                for dir in [
                    app.path().document_dir().ok(),
                    app.path().desktop_dir().ok(),
                    Some(home.join("Documents")),
                    Some(home.join("Desktop")),
                ]
                .into_iter()
                .flatten()
                {
                    if !parents.iter().any(|existing: &PathBuf| watcher::same_path(&existing.to_string_lossy(), &dir.to_string_lossy())) {
                        parents.push(dir);
                    }
                }
                code::candidates_with_dirs(&home, &parents)
            })
            .unwrap_or_default(),
    };
    folders.iter().map(|folder| folder.display().to_string()).collect()
}

/// The code folders window (setup's folder list for code): the folders with code it offers, those chosen, and the
/// folders skipped in them.
#[tauri::command]
async fn code_setup_info(app: AppHandle, shell: State<'_, Arc<Shell>>) -> Result<Value, String> {
    let shell = shell.inner().clone();
    let offered = {
        let (app, shell) = (app.clone(), shell.clone());
        tauri::async_runtime::spawn_blocking(move || offered_code(&app, &shell)).await.map_err(|error| error.to_string())?
    };
    Ok(json!({
        "code": true,
        "setUp": true,
        "offered": offered,
        "chosen": shell.code_folders(),
        "skipped": shell.settings.lock().unwrap().code_skipped.clone(),
    }))
}

/// The code folders window's Save: the folders whose code is searched (code search starts with the first; none turns
/// it off), and the folders skipped in them.
#[tauri::command]
async fn set_code_folders(app: AppHandle, shell: State<'_, Arc<Shell>>, folders: Vec<String>, skipped: Vec<String>)
    -> Result<(), String> {
    if folders.is_empty() {
        return turn_off_code(app, shell).await;
    }
    update_settings_with_prune(shell.inner(), move |settings| {
        let removed = settings
            .code_folders
            .iter()
            .any(|old| !folders.iter().any(|cur| watcher::same_path(old, cur)));
        settings.code_folders = folders;
        settings.code_skipped = skipped;
        settings.delete_code_index = false;
        (removed, ())
    })
    .await?;
    apply_folders(&app);
    Ok(())
}

#[tauri::command]
fn choose_code_folders(app: AppHandle) {
    later(&app, |app| {
        let _ = show_code_folders(app);
    });
}

/// Settings → Code: stops searching the code in a folder (its files leave the code index).
#[tauri::command]
async fn remove_code_folder(app: AppHandle, shell: State<'_, Arc<Shell>>, folder: String) -> Result<(), String> {
    let off = update_settings_with_prune(shell.inner(), move |settings| {
        settings.code_folders.retain(|path| !watcher::same_path(path, &folder));
        settings.code_skipped.retain(|path| !watcher::path_is_under(path, &folder));
        let off = settings.code_folders.is_empty();
        (!off, off)
    })
    .await?;
    if off {
        return turn_off_code(app, shell).await;
    }
    apply_folders(&app);
    Ok(())
}

/// Settings → Code → Turn Off Code Search: no code folders, and the code index is deleted once the helpers let it go
/// (the search service closes it on hearing there are none; the index helper starts again without it).
#[tauri::command]
async fn turn_off_code(app: AppHandle, shell: State<'_, Arc<Shell>>) -> Result<(), String> {
    update_settings(shell.inner(), |settings| {
        settings.code_folders.clear();
        settings.code_skipped.clear();
        settings.delete_code_index = true;
    })
    .await?;
    // Synchronously drop the code watcher so no in-flight debounce fires `sync_code` while code search is turning off.
    let old_code_watcher = shell.watchers.lock().unwrap().code.take();
    drop(old_code_watcher);
    let gen = shell.folders_gen.fetch_add(1, Ordering::SeqCst) + 1;
    let shell = shell.inner().clone();
    shell.search.set_args(shell.search_args());
    tauri::async_runtime::spawn(async move {
        {
            let _ipc_guard = shell.folders_ipc_lock.lock().await;
            if shell.folders_gen.load(Ordering::SeqCst) != gen || !shell.code_folders().is_empty() {
                return;
            }
            let request = folders_request(&shell);
            let _ = shell.search.ask_if_running(request).await;
        }
        // Stop `index-service` only if code search is still turned off (re-enabling code search bumps `folders_gen`).
        let stopping = shell.clone();
        let stopped = tokio::task::spawn_blocking(move || {
            stopping
                .index
                .stop_if(|| stopping.folders_gen.load(Ordering::SeqCst) == gen && stopping.code_folders().is_empty())
        })
        .await
        .unwrap_or(false);
        if !stopped || shell.folders_gen.load(Ordering::SeqCst) != gen || !shell.code_folders().is_empty() {
            return;
        }
        clear_index_active(&shell);
        watch_folders(&app);
        delete_code_index(&shell);
    });
    Ok(())
}

/// Settings → General: what a click on the tray icon does ("window" or "panel").
#[tauri::command]
async fn set_tray_click(shell: State<'_, Arc<Shell>>, click: String) -> Result<(), String> {
    update_settings(shell.inner(), move |settings| {
        settings.tray_click = if click == "panel" { click } else { String::new() };
    })
    .await
}

/// Check for Updates… (the tray, the window's ⋯, Settings): the answer is shown, and an update found is offered.
#[tauri::command]
async fn check_for_updates(app: AppHandle) {
    updates::check(&app, true).await;
}

/// "Update to DigUp X…" (the tray, the window's status bar and ⋯): what's new, then Install and Restart.
#[tauri::command]
fn offer_update(app: AppHandle) {
    updates::offer(&app);
}

/// Settings → General: "Check for updates automatically".
#[tauri::command]
async fn set_update_checks(shell: State<'_, Arc<Shell>>, on: bool) -> Result<(), String> {
    update_settings(shell.inner(), move |settings| {
        settings.update_checks_off = !on;
    })
    .await
}

/// Settings → Code: the editor code results open in (an editor's id, or "default" for the file's default app).
#[tauri::command]
async fn set_code_editor(shell: State<'_, Arc<Shell>>, editor: String) -> Result<(), String> {
    update_settings(shell.inner(), move |settings| {
        settings.code_editor = editor;
    })
    .await
}

/// Settings → Folders: the folders skipped inside the ones searched.
#[tauri::command]
async fn set_skipped(app: AppHandle, shell: State<'_, Arc<Shell>>, skipped: Vec<String>) -> Result<(), String> {
    update_settings(shell.inner(), move |settings| {
        settings.skipped = skipped;
    })
    .await?;
    apply_folders(&app);
    Ok(())
}

/// Settings → Folders: file types to leave out, as typed ("heic, .txt").
#[tauri::command]
async fn set_skip_types(app: AppHandle, shell: State<'_, Arc<Shell>>, types: String) -> Result<Vec<String>, String> {
    let list = settings::normalize_skip_types(&types);
    let list_for_save = list.clone();
    let changed_flag = update_settings(shell.inner(), move |settings| {
        if settings.skip_types == list_for_save {
            return false;
        }
        settings.skip_types = list_for_save;
        true
    })
    .await?;
    if changed_flag {
        apply_folders(&app);
    }
    Ok(list)
}

/// Settings → Folders: "Index only at set hours".
#[tauri::command]
async fn set_index_hours(app: AppHandle, shell: State<'_, Arc<Shell>>, on: bool, start: u32, end: u32) -> Result<(), String> {
    update_settings(shell.inner(), move |settings| {
        settings.index_hours_on = on;
        settings.index_hours = hours::Hours { start: start % 1440, end: end % 1440 };
    })
    .await?;
    held_now(&app);
    Ok(())
}

#[tauri::command]
fn set_open_at_login(app: AppHandle, shell: State<'_, Arc<Shell>>, on: bool) -> Result<(), String> {
    if !shell.opens_at_login() {
        return Err("not in a dev run".into());
    }
    let autolaunch = app.autolaunch();
    (if on { autolaunch.enable() } else { autolaunch.disable() }).map_err(|error| error.to_string())?;
    #[cfg(any(target_os = "linux", windows))]
    if on {
        repair_login_entry(&app);
    }
    Ok(())
}

/// Escapes an argument for inclusion inside double quotes in a FreeDesktop `.desktop` `Exec=` line.
#[cfg(any(target_os = "linux", test))]
fn escape_desktop_exec_arg(arg: &str) -> String {
    let mut out = String::with_capacity(arg.len() + 2);
    out.push('"');
    for ch in arg.chars() {
        if matches!(ch, '"' | '\\' | '$' | '`') {
            out.push('\\');
        }
        out.push(ch);
    }
    out.push('"');
    out
}

/// Repairs the Linux autostart `.desktop` entry: handles `$APPIMAGE`, unpacked `$APPDIR/AppRun`, and installed
/// binaries, escapes paths with spaces/metacharacters per the FreeDesktop `Exec=` spec, and checks `$XDG_CONFIG_HOME`
/// alongside `~/.config/autostart` (where `auto-launch` writes).
#[cfg(target_os = "linux")]
fn repair_login_entry<M: Manager<Wry>>(app: &M) {
    let target = std::env::var_os("APPIMAGE")
        .map(PathBuf::from)
        .filter(|p| p.is_file())
        .or_else(|| {
            std::env::var_os("APPDIR")
                .map(|dir| PathBuf::from(dir).join("AppRun"))
                .filter(|p| p.is_file())
        })
        .or_else(|| std::env::current_exe().ok().filter(|p| p.is_file()));
    let Some(target) = target else { return };

    let mut autostart_dirs = Vec::new();
    if let Some(xdg) = std::env::var_os("XDG_CONFIG_HOME").filter(|v| !v.is_empty()) {
        autostart_dirs.push(PathBuf::from(xdg).join("autostart"));
    }
    if let Ok(config) = app.path().config_dir() {
        let dir = config.join("autostart");
        if !autostart_dirs.contains(&dir) {
            autostart_dirs.push(dir);
        }
    }
    if let Some(home) = std::env::var_os("HOME").filter(|v| !v.is_empty()) {
        let dir = PathBuf::from(home).join(".config").join("autostart");
        if !autostart_dirs.contains(&dir) {
            autostart_dirs.push(dir);
        }
    }

    let filename = format!("{}.desktop", app.package_info().name);
    let exec = format!("{} --at-login", escape_desktop_exec_arg(&target.display().to_string()));
    for dir in autostart_dirs {
        let path = dir.join(&filename);
        let Ok(text) = std::fs::read_to_string(&path) else { continue };
        let fixed = with_exec(&text, &exec);
        if fixed != text {
            if let Err(error) = std::fs::write(&path, fixed) {
                eprintln!("digup-shell: can't fix the login entry {}: {error}", path.display());
            }
        }
    }
}

/// Repairs the Windows `HKCU\Software\Microsoft\Windows\CurrentVersion\Run` autostart value so executable paths
/// containing spaces (e.g. `C:\Users\First Last\...`) are always properly double-quoted.
#[cfg(windows)]
fn repair_login_entry<M: Manager<Wry>>(app: &M) {
    use windows_sys::Win32::Foundation::ERROR_SUCCESS;
    use windows_sys::Win32::System::Registry::{
        RegCloseKey, RegOpenKeyExW, RegSetValueExW, HKEY, HKEY_CURRENT_USER, KEY_SET_VALUE, REG_SZ,
    };
    let Ok(exe) = std::env::current_exe() else { return };
    let value = format!("\"{}\" --at-login", exe.display());
    let subkey: Vec<u16> = "Software\\Microsoft\\Windows\\CurrentVersion\\Run\0".encode_utf16().collect();
    let name: Vec<u16> = app.package_info().name.encode_utf16().chain([0]).collect();
    let data: Vec<u16> = value.encode_utf16().chain([0]).collect();
    let mut hkey: HKEY = std::ptr::null_mut();
    unsafe {
        if RegOpenKeyExW(HKEY_CURRENT_USER, subkey.as_ptr(), 0, KEY_SET_VALUE, &mut hkey) == ERROR_SUCCESS
            && !hkey.is_null()
        {
            let _ = RegSetValueExW(
                hkey,
                name.as_ptr(),
                0,
                REG_SZ,
                data.as_ptr().cast::<u8>(),
                (data.len() * 2) as u32,
            );
            RegCloseKey(hkey);
        }
    }
}

/// A desktop entry with its Exec line replaced.
#[cfg(any(target_os = "linux", test))]
fn with_exec(text: &str, exec: &str) -> String {
    let mut lines: Vec<String> = text
        .lines()
        .map(|line| if line.starts_with("Exec=") { format!("Exec={exec}") } else { line.to_string() })
        .collect();
    lines.push(String::new());
    lines.join("\n")
}

/// The model on the processor from now on (the running search service and indexing helper are ended; they start
/// again with the new environment when next needed).
#[tauri::command]
async fn set_processor_only(app: AppHandle, shell: State<'_, Arc<Shell>>, on: bool) -> Result<(), String> {
    set_device_preference(app, shell, if on { "cpu".into() } else { "auto".into() }).await
}

struct ReconfigGuard(Arc<Shell>);

impl Drop for ReconfigGuard {
    fn drop(&mut self) {
        self.0.reconfiguring.store(false, Ordering::SeqCst);
    }
}

fn normalize_device_preference(device: &str) -> Result<String, String> {
    let trimmed = device.trim();
    let lower = trimmed.to_ascii_lowercase();
    match lower.as_str() {
        "npu" | "intel-gpu" | "gpu" | "cpu" => Ok(lower),
        "intel_gpu" | "igpu" | "openvino-gpu" | "ov-gpu" => Ok("intel-gpu".to_string()),
        "" | "auto" => Ok(String::new()),
        _ => Err(format!("unknown device preference: {trimmed}")),
    }
}

/// Preferred compute device ("auto", "npu", "intel-gpu", "gpu", or "cpu"): updates settings, refreshes helper env,
/// restarts running helpers off the main thread while blocking concurrent `run_index`, and re-runs the speed check
/// (without `--if-needed`) so switching back to `"auto"` re-compares devices and restarts `search-service` on the
/// chosen device.
#[tauri::command]
async fn set_device_preference(app: AppHandle, shell: State<'_, Arc<Shell>>, device: String) -> Result<(), String> {
    let normalized = normalize_device_preference(&device)?;
    let _reconfig_serial = shell.reconfig_lock.lock().await;
    let saved_pref = normalized.clone();
    update_settings(shell.inner(), move |settings| {
        settings.device_preference = saved_pref.clone();
        settings.processor_only = saved_pref == "cpu";
    })
    .await?;
    invalidate_doctor_cache(&shell);
    *shell.active_device_cache.lock().unwrap() = None;
    shell.search.set_env(shell.helper_env());

    // Block concurrent `run_index` while old helpers stop and supersede any in-flight speed check via `SpeedState`
    // (without setting `rerun`, so an aborted check never spawns a premature benchmark during OpenVINO download or
    // reconfiguration; either `download-model`'s "done" or the branch below triggers the single fresh check).
    shell.reconfiguring.store(true, Ordering::SeqCst);
    let reconfig = ReconfigGuard(shell.inner().clone());
    shell.speed.lock().unwrap().supersede_without_rerun();
    clear_index_active(&shell);
    changed(&app);
    let stopping = shell.inner().clone();
    tokio::task::spawn_blocking(move || {
        stopping.search.stop();
        stopping.index.stop();
    })
    .await
    .map_err(|error| error.to_string())?;
    clear_index_active(&shell);

    if matches!(normalized.as_str(), "npu" | "intel-gpu") || !shell.model_ready() {
        shell.device_switch.store(true, Ordering::SeqCst);
        shell.models_changed.store(true, Ordering::SeqCst);
        let checking = json!({"state": "checking"});
        *shell.model_state.lock().unwrap() = checking.clone();
        let _ = app.emit("model", checking);
        changed(&app);
        let shell_bg = shell.inner().clone();
        let launch = shell_bg.download_launch();
        let run_result = tokio::task::spawn_blocking(move || shell_bg.model.run(&launch))
            .await
            .map_err(|error| error.to_string())?;
        drop(reconfig);
        if let Err(error) = run_result {
            shell.device_switch.store(false, Ordering::SeqCst);
            model_event(&app, json!({"event": "error", "message": &error}));
            return Err(error);
        }
    } else {
        shell.device_switch.store(false, Ordering::SeqCst);
        drop(reconfig);
        // Omit `--if-needed` so switching to/from a forced device (especially back to "auto") re-compares devices.
        trigger_speed_check(&app, false, true);
    }
    Ok(())
}

/// Active device recorded by `digup speed --model` in `costs.json` (or overridden in settings), cached by file mtime so
/// frequent `metrics_snapshot` polls never re-parse `costs.json` unnecessarily.
fn active_device(shell: &Shell) -> Option<String> {
    let forced = shell.settings.lock().unwrap().effective_device().map(String::from);
    if forced.is_some() {
        return forced;
    }
    let index = shell.options.index_folder()?;
    let path = index.join("costs.json");
    let mtime = std::fs::metadata(&path).ok().and_then(|m| m.modified().ok());
    if let Some((cached_mtime, cached_device)) = shell.active_device_cache.lock().unwrap().clone() {
        if cached_mtime == mtime {
            return cached_device;
        }
    }
    let device = std::fs::read(&path)
        .ok()
        .and_then(|data| serde_json::from_slice::<Value>(&data).ok())
        .and_then(|json| json.get("speed")?.get("device")?.as_str().map(String::from));
    *shell.active_device_cache.lock().unwrap() = Some((mtime, device.clone()));
    device
}

/// Computes `MeasuredCosts.pace` from `costs.json`'s `tallies` and `speed.kinds` (matching `MeasuredCosts.swift` &
/// `Estimator.swift`), because `pace` is a computed Swift property that is not serialized to `costs.json`.
fn compute_costs_pace(json: &Value, kinds: &serde_json::Map<String, Value>) -> Option<f64> {
    const FIELDS: [(&str, f64, f64); 7] = [
        ("image", 0.12, 20.0),
        ("screenshot", 0.32, 20.0),
        ("pdfPage", 0.09, 30.0),
        ("docChunk", 0.045, 30.0),
        ("audioSecond", 0.0089, 600.0),
        ("videoSecond", 0.019, 600.0),
        ("codeStretch", 0.037, 100.0),
    ];
    let tallies = json.get("tallies").and_then(Value::as_object)?;
    let mut sum = 0.0f64;
    let mut weights = 0.0f64;
    for (name, base_cost, enough) in FIELDS {
        let Some(tally) = tallies.get(name).and_then(Value::as_object) else { continue };
        let Some(units) = tally.get("units").and_then(Value::as_f64) else { continue };
        let Some(seconds) = tally.get("seconds").and_then(Value::as_f64) else { continue };
        if !units.is_finite() || !seconds.is_finite() || units < enough || seconds <= 0.0 {
            continue;
        }
        let raw_factor = kinds.get(name).and_then(Value::as_f64).unwrap_or(1.0);
        let factor = if raw_factor.is_finite() && raw_factor > 0.0 {
            raw_factor.clamp(0.1, 500.0)
        } else {
            1.0
        };
        let expected_cost = base_cost * factor;
        if expected_cost <= 0.0 {
            continue;
        }
        let ratio = (seconds / units) / expected_cost;
        if !ratio.is_finite() || ratio <= 0.0 {
            continue;
        }
        sum += seconds * ratio.ln();
        weights += seconds;
    }
    if weights <= 0.0 {
        return None;
    }
    let val = (sum / weights).exp();
    val.is_finite().then_some(val)
}

fn costs_json_is_fresh(
    json: &Value,
    forced: Option<&str>,
    has_npu: bool,
    has_intel_gpu: bool,
    has_vulkan_gpu: bool,
    is_macos: bool,
) -> bool {
    let Some(speed) = json.get("speed").and_then(Value::as_object) else { return false };
    let Some(kinds) = speed.get("kinds").and_then(Value::as_object).filter(|k| !k.is_empty()) else {
        return false;
    };
    let Some(recorded_device) = speed.get("device").and_then(Value::as_str).filter(|s| !s.is_empty()) else {
        return false;
    };
    let checks = speed.get("checks").and_then(Value::as_u64).unwrap_or(1);
    let doubtful = speed.get("doubtful").and_then(Value::as_bool).unwrap_or(false);
    let pace_low = compute_costs_pace(json, kinds)
        .or_else(|| json.get("pace").and_then(Value::as_f64))
        .is_some_and(|p| p < 0.25);
    if checks < 3 && (doubtful || pace_low) {
        return false;
    }
    let npu_runtime_ok = speed.get("npuRuntime").and_then(Value::as_str) == Some(EXPECTED_OPENVINO_RUNTIME);
    let igpu_runtime_ok = speed.get("intelGpuRuntime").and_then(Value::as_str) == Some(EXPECTED_OPENVINO_RUNTIME);
    let recorded_forced = speed.get("forced").and_then(Value::as_bool).unwrap_or(false);
    match forced {
        Some(dev) => {
            if recorded_device != dev {
                return false;
            }
            if dev == "npu" && !npu_runtime_ok {
                return false;
            }
            if dev == "intel-gpu" && !igpu_runtime_ok {
                return false;
            }
        }
        None => {
            if recorded_forced {
                return false;
            }
            if has_npu
                && (speed.get("npuChecked").and_then(Value::as_bool) != Some(true) || !npu_runtime_ok)
            {
                return false;
            }
            if has_intel_gpu
                && (speed.get("intelGpuChecked").and_then(Value::as_bool) != Some(true) || !igpu_runtime_ok)
            {
                return false;
            }
            // Re-benchmark if a recorded accelerator disappeared (removed, disabled, or inaccessible) or a machine
            // upgraded from legacy Vulkan-on-Intel-iGPU.
            if (recorded_device == "npu" && !has_npu)
                || (recorded_device == "intel-gpu" && !has_intel_gpu)
                || (!is_macos && recorded_device == "gpu" && !has_vulkan_gpu)
            {
                return false;
            }
        }
    }
    true
}

/// Returns true when `costs.json` already contains a fresh, steady device benchmark matching the current
/// `effective_device()`, so startup can skip spawning a no-op `digup speed --model --if-needed`.
fn costs_fresh_for_active_device(shell: &Shell) -> bool {
    let forced = shell.settings.lock().unwrap().effective_device().map(String::from);
    let Some(index) = shell.options.index_folder() else { return false };
    let Ok(data) = std::fs::read(index.join("costs.json")) else { return false };
    let Ok(json) = serde_json::from_slice::<Value>(&data) else { return false };
    costs_json_is_fresh(
        &json,
        forced.as_deref(),
        has_intel_npu(),
        has_intel_gpu(),
        has_vulkan_gpu(),
        cfg!(target_os = "macos"),
    )
}

fn parse_hw_env_override(var: &str) -> Option<bool> {
    let value = std::env::var(var).ok()?;
    let trimmed = value.trim().to_ascii_lowercase();
    if trimmed.is_empty() {
        return None;
    }
    Some(!matches!(trimmed.as_str(), "0" | "false" | "off" | "no"))
}

/// Whether this computer has an Intel NPU (Intel AI Boost) on Linux or Windows (cached for process lifetime).
fn has_intel_npu() -> bool {
    static DETECTED: OnceLock<bool> = OnceLock::new();
    *DETECTED.get_or_init(detect_intel_npu)
}

/// Whether this computer has an Intel GPU (iGPU/Arc) routed to OpenVINO on Linux or Windows (cached for process lifetime).
fn has_intel_gpu() -> bool {
    static DETECTED: OnceLock<bool> = OnceLock::new();
    *DETECTED.get_or_init(detect_intel_gpu)
}

/// Whether this computer has a non-Intel discrete/integrated Vulkan GPU (NVIDIA or AMD) on Linux or Windows.
fn has_vulkan_gpu() -> bool {
    static DETECTED: OnceLock<bool> = OnceLock::new();
    *DETECTED.get_or_init(detect_vulkan_gpu)
}

#[cfg(any(target_os = "linux", test))]
fn detect_pci_display_linux(
    pci_root: &Path,
    dri_root: &Path,
    vendors: &[&str],
    require_render_rw: bool,
    check_rw: impl Fn(&Path) -> bool,
) -> bool {
    let Ok(entries) = std::fs::read_dir(pci_root) else { return false };
    let mut dirs: Vec<PathBuf> = entries.flatten().map(|e| e.path()).collect();
    dirs.sort();
    for dev_dir in dirs {
        let vendor = std::fs::read_to_string(dev_dir.join("vendor")).unwrap_or_default();
        let vendor = vendor.trim();
        if !vendors.iter().any(|v| vendor.eq_ignore_ascii_case(v)) {
            continue;
        }
        let class = std::fs::read_to_string(dev_dir.join("class")).unwrap_or_default();
        if !class.trim().to_ascii_lowercase().starts_with("0x03") {
            continue;
        }
        if !require_render_rw {
            return true;
        }
        let Ok(drm_entries) = std::fs::read_dir(dev_dir.join("drm")) else { continue };
        for drm in drm_entries.flatten() {
            let name = drm.file_name();
            if name.to_string_lossy().starts_with("renderD") {
                if check_rw(&dri_root.join(name)) {
                    return true;
                }
            }
        }
    }
    false
}

#[cfg(target_os = "linux")]
fn linux_path_rw(path: &Path) -> bool {
    use std::ffi::CString;
    let Ok(cpath) = CString::new(path.to_string_lossy().as_bytes()) else { return false };
    // SAFETY: `cpath` is a valid NUL-terminated path string.
    unsafe { libc::access(cpath.as_ptr(), libc::R_OK | libc::W_OK) == 0 }
}

#[cfg(windows)]
unsafe fn read_reg_sz(hkey: windows_sys::Win32::System::Registry::HKEY, name_utf16: &[u16]) -> Option<String> {
    use windows_sys::Win32::Foundation::ERROR_SUCCESS;
    use windows_sys::Win32::System::Registry::{RegQueryValueExW, REG_SZ};
    let mut val_type: u32 = 0;
    let mut bytes: u32 = 0;
    let st = RegQueryValueExW(
        hkey,
        name_utf16.as_ptr(),
        std::ptr::null(),
        &mut val_type,
        std::ptr::null_mut(),
        &mut bytes,
    );
    if st != ERROR_SUCCESS || val_type != REG_SZ || bytes < 2 || bytes > 4096 {
        return None;
    }
    let mut buf = vec![0u16; (bytes as usize + 1) / 2];
    let mut len = (buf.len() * 2) as u32;
    let st = RegQueryValueExW(
        hkey,
        name_utf16.as_ptr(),
        std::ptr::null(),
        &mut val_type,
        buf.as_mut_ptr().cast::<u8>(),
        &mut len,
    );
    if st != ERROR_SUCCESS || val_type != REG_SZ {
        return None;
    }
    let u16_len = ((len as usize) / 2).min(buf.len());
    let trimmed = &buf[..u16_len];
    let end = trimmed.iter().position(|&c| c == 0).unwrap_or(trimmed.len());
    Some(String::from_utf16_lossy(&trimmed[..end]))
}

#[cfg(windows)]
fn has_active_display_pci_vendor(vendor_prefixes: &[&str]) -> bool {
    use windows_sys::Win32::Foundation::{ERROR_MORE_DATA, ERROR_NO_MORE_ITEMS, ERROR_SUCCESS};
    use windows_sys::Win32::System::Registry::{
        RegCloseKey, RegEnumKeyExW, RegOpenKeyExW, HKEY, HKEY_LOCAL_MACHINE, KEY_READ,
    };

    const DISPLAY_CLASS_GUID: &str = "{4d36e968-e325-11ce-bfc1-08002be10318}";

    unsafe fn has_active_display_instance(dev_key: HKEY) -> bool {
        let control_name: Vec<u16> = "Control\0".encode_utf16().collect();
        let class_guid_name: Vec<u16> = "ClassGUID\0".encode_utf16().collect();
        let service_name: Vec<u16> = "Service\0".encode_utf16().collect();
        let mut inst_idx = 0u32;
        let mut inst_buf = [0u16; 256];
        loop {
            let mut len = inst_buf.len() as u32;
            let st = RegEnumKeyExW(
                dev_key,
                inst_idx,
                inst_buf.as_mut_ptr(),
                &mut len,
                std::ptr::null(),
                std::ptr::null_mut(),
                std::ptr::null_mut(),
                std::ptr::null_mut(),
            );
            if st == ERROR_NO_MORE_ITEMS {
                return false;
            }
            inst_idx += 1;
            if st == ERROR_MORE_DATA {
                continue;
            }
            if st != ERROR_SUCCESS {
                return false;
            }
            let mut inst_w: Vec<u16> = inst_buf[..len as usize].to_vec();
            inst_w.push(0);
            let mut inst_key: HKEY = std::ptr::null_mut();
            if RegOpenKeyExW(dev_key, inst_w.as_ptr(), 0, KEY_READ, &mut inst_key) == ERROR_SUCCESS
                && !inst_key.is_null()
            {
                let mut ctrl_key: HKEY = std::ptr::null_mut();
                let active = RegOpenKeyExW(inst_key, control_name.as_ptr(), 0, KEY_READ, &mut ctrl_key)
                    == ERROR_SUCCESS
                    && !ctrl_key.is_null();
                if !ctrl_key.is_null() {
                    RegCloseKey(ctrl_key);
                }
                let matched = if active {
                    let is_display = read_reg_sz(inst_key, &class_guid_name)
                        .is_some_and(|guid| guid.trim().eq_ignore_ascii_case(DISPLAY_CLASS_GUID));
                    let is_basic_display = read_reg_sz(inst_key, &service_name)
                        .is_some_and(|svc| svc.trim().eq_ignore_ascii_case("BasicDisplay"));
                    is_display && !is_basic_display
                } else {
                    false
                };
                RegCloseKey(inst_key);
                if matched {
                    return true;
                }
            }
        }
    }

    let subkey: Vec<u16> = "SYSTEM\\CurrentControlSet\\Enum\\PCI\0".encode_utf16().collect();
    let mut hkey: HKEY = std::ptr::null_mut();
    let opened = unsafe { RegOpenKeyExW(HKEY_LOCAL_MACHINE, subkey.as_ptr(), 0, KEY_READ, &mut hkey) };
    if opened != ERROR_SUCCESS || hkey.is_null() {
        return false;
    }
    let mut found = false;
    let mut index = 0u32;
    let mut buf = [0u16; 256];
    loop {
        let mut len = buf.len() as u32;
        let status = unsafe {
            RegEnumKeyExW(
                hkey,
                index,
                buf.as_mut_ptr(),
                &mut len,
                std::ptr::null(),
                std::ptr::null_mut(),
                std::ptr::null_mut(),
                std::ptr::null_mut(),
            )
        };
        if status == ERROR_NO_MORE_ITEMS {
            break;
        }
        index += 1;
        if status == ERROR_MORE_DATA {
            continue;
        }
        if status != ERROR_SUCCESS {
            break;
        }
        let name = String::from_utf16_lossy(&buf[..len as usize]).to_ascii_uppercase();
        if vendor_prefixes.iter().any(|prefix| name.starts_with(prefix)) {
            let mut dev_w: Vec<u16> = buf[..len as usize].to_vec();
            dev_w.push(0);
            let mut dev_key: HKEY = std::ptr::null_mut();
            unsafe {
                if RegOpenKeyExW(hkey, dev_w.as_ptr(), 0, KEY_READ, &mut dev_key) == ERROR_SUCCESS
                    && !dev_key.is_null()
                {
                    found = has_active_display_instance(dev_key);
                    RegCloseKey(dev_key);
                }
            }
            if found {
                break;
            }
        }
    }
    unsafe { RegCloseKey(hkey) };
    found
}

fn detect_intel_gpu() -> bool {
    if let Some(override_val) = parse_hw_env_override("DIGUP_INTEL_GPU") {
        return override_val;
    }
    #[cfg(target_os = "linux")]
    {
        detect_pci_display_linux(
            Path::new("/sys/bus/pci/devices"),
            Path::new("/dev/dri"),
            &["0x8086"],
            true,
            linux_path_rw,
        )
    }
    #[cfg(windows)]
    {
        has_active_display_pci_vendor(&["VEN_8086&DEV_"])
    }
    #[cfg(not(any(target_os = "linux", windows)))]
    {
        false
    }
}

fn detect_vulkan_gpu() -> bool {
    #[cfg(target_os = "linux")]
    {
        detect_pci_display_linux(
            Path::new("/sys/bus/pci/devices"),
            Path::new("/dev/dri"),
            &["0x10de", "0x1002"],
            false,
            linux_path_rw,
        )
    }
    #[cfg(windows)]
    {
        has_active_display_pci_vendor(&["VEN_10DE&DEV_", "VEN_1002&DEV_"])
    }
    #[cfg(not(any(target_os = "linux", windows)))]
    {
        false
    }
}

fn detect_intel_npu() -> bool {
    if let Some(override_val) = parse_hw_env_override("DIGUP_INTEL_NPU") {
        return override_val;
    }
    #[cfg(target_os = "linux")]
    {
        if let Ok(entries) = std::fs::read_dir("/sys/class/accel") {
            for entry in entries.flatten() {
                let vendor = std::fs::read_to_string(entry.path().join("device/vendor")).unwrap_or_default();
                if !vendor.trim().eq_ignore_ascii_case("0x8086") {
                    continue;
                }
                let uevent = std::fs::read_to_string(entry.path().join("device/uevent")).unwrap_or_default();
                if !uevent.lines().any(|line| line.trim() == "DRIVER=intel_vpu") {
                    continue;
                }
                // Match IntelNPU.swift: require `/dev/accel/<entry>` to exist AND be readable+writable by this user.
                let dev_node = Path::new("/dev/accel").join(entry.file_name());
                if linux_path_rw(&dev_node) {
                    return true;
                }
            }
        }
        false
    }
    #[cfg(windows)]
    {
        use windows_sys::Win32::Foundation::{ERROR_MORE_DATA, ERROR_NO_MORE_ITEMS, ERROR_SUCCESS};
        use windows_sys::Win32::System::Registry::{
            RegCloseKey, RegEnumKeyExW, RegOpenKeyExW, HKEY, HKEY_LOCAL_MACHINE, KEY_READ,
        };

        /// Checks that at least one PnP instance under `dev_key` has a volatile `Control` subkey (present & started,
        /// avoiding false positives on BIOS-disabled or historical PCI registry remnants).
        unsafe fn has_active_pnp_instance(dev_key: HKEY) -> bool {
            let control_name: Vec<u16> = "Control\0".encode_utf16().collect();
            let mut inst_idx = 0u32;
            let mut inst_buf = [0u16; 256];
            loop {
                let mut len = inst_buf.len() as u32;
                let st = RegEnumKeyExW(
                    dev_key,
                    inst_idx,
                    inst_buf.as_mut_ptr(),
                    &mut len,
                    std::ptr::null(),
                    std::ptr::null_mut(),
                    std::ptr::null_mut(),
                    std::ptr::null_mut(),
                );
                if st == ERROR_NO_MORE_ITEMS {
                    return false;
                }
                inst_idx += 1;
                if st == ERROR_MORE_DATA {
                    continue;
                }
                if st != ERROR_SUCCESS {
                    return false;
                }
                let mut inst_w: Vec<u16> = inst_buf[..len as usize].to_vec();
                inst_w.push(0);
                let mut inst_key: HKEY = std::ptr::null_mut();
                if RegOpenKeyExW(dev_key, inst_w.as_ptr(), 0, KEY_READ, &mut inst_key) == ERROR_SUCCESS
                    && !inst_key.is_null()
                {
                    let mut ctrl_key: HKEY = std::ptr::null_mut();
                    let active = RegOpenKeyExW(inst_key, control_name.as_ptr(), 0, KEY_READ, &mut ctrl_key)
                        == ERROR_SUCCESS
                        && !ctrl_key.is_null();
                    if !ctrl_key.is_null() {
                        RegCloseKey(ctrl_key);
                    }
                    RegCloseKey(inst_key);
                    if active {
                        return true;
                    }
                }
            }
        }

        let subkey: Vec<u16> = "SYSTEM\\CurrentControlSet\\Enum\\PCI\0".encode_utf16().collect();
        let mut hkey: HKEY = std::ptr::null_mut();
        let opened = unsafe { RegOpenKeyExW(HKEY_LOCAL_MACHINE, subkey.as_ptr(), 0, KEY_READ, &mut hkey) };
        if opened != ERROR_SUCCESS || hkey.is_null() {
            return false;
        }
        let mut found = false;
        let mut index = 0u32;
        let mut buf = [0u16; 256];
        loop {
            let mut len = buf.len() as u32;
            let status = unsafe {
                RegEnumKeyExW(
                    hkey,
                    index,
                    buf.as_mut_ptr(),
                    &mut len,
                    std::ptr::null(),
                    std::ptr::null_mut(),
                    std::ptr::null_mut(),
                    std::ptr::null_mut(),
                )
            };
            if status == ERROR_NO_MORE_ITEMS {
                break;
            }
            index += 1;
            if status == ERROR_MORE_DATA {
                continue;
            }
            if status != ERROR_SUCCESS {
                break;
            }
            let name = String::from_utf16_lossy(&buf[..len as usize]).to_ascii_uppercase();
            if let Some(rest) = name.strip_prefix("VEN_8086&DEV_") {
                if matches!(rest.get(..4), Some("7D1D" | "AD1D" | "643E" | "B03E" | "B03F" | "FD3E" | "D71D")) {
                    let mut dev_w: Vec<u16> = buf[..len as usize].to_vec();
                    dev_w.push(0);
                    let mut dev_key: HKEY = std::ptr::null_mut();
                    unsafe {
                        if RegOpenKeyExW(hkey, dev_w.as_ptr(), 0, KEY_READ, &mut dev_key) == ERROR_SUCCESS
                            && !dev_key.is_null()
                        {
                            found = has_active_pnp_instance(dev_key);
                            RegCloseKey(dev_key);
                        }
                    }
                    if found {
                        break;
                    }
                }
            }
        }
        unsafe { RegCloseKey(hkey) };
        found
    }
    #[cfg(not(any(target_os = "linux", windows)))]
    {
        false
    }
}

#[tauri::command]
async fn set_center_panel(app: AppHandle, shell: State<'_, Arc<Shell>>, on: bool) -> Result<(), String> {
    update_settings(shell.inner(), move |settings| {
        settings.center_panel = on;
    })
    .await?;
    later(&app, remake_panel);
    Ok(())
}

/// "CommandOrControl+Shift+Space" as people read it here: "Ctrl+Shift+Space", or "⇧⌘Space" on a Mac.
fn shortcut_text(accelerator: &str) -> String {
    let parts: Vec<&str> = accelerator.split('+').collect();
    if cfg!(target_os = "macos") {
        let mut text = String::new();
        for (name, sign) in [("Ctrl", "⌃"), ("Control", "⌃"), ("Alt", "⌥"), ("Option", "⌥"), ("Shift", "⇧"),
                             ("CommandOrControl", "⌘"), ("CmdOrCtrl", "⌘"), ("Cmd", "⌘"), ("Command", "⌘"),
                             ("Super", "⌘")] {
            if parts.iter().any(|part| part.eq_ignore_ascii_case(name)) && !text.contains(sign) {
                text.push_str(sign);
            }
        }
        return text + parts.last().copied().unwrap_or_default();
    }
    parts
        .iter()
        .map(|part| match *part {
            "CommandOrControl" | "CmdOrCtrl" | "Control" => "Ctrl",
            "Super" if cfg!(windows) => "Win",
            other => other,
        })
        .collect::<Vec<_>>()
        .join("+")
}

// MARK: The tray

fn make_tray(app: &AppHandle, shell: &Arc<Shell>) -> tauri::Result<()> {
    let status = MenuItem::with_id(app, "status", "Starting…", false, None::<&str>)?;
    // The shortcut beside Search… only where DigUp grabs it: elsewhere the desktop has it, maybe changed there.
    let accelerator = (shell.shortcut == Method::Grab).then(|| shell.hotkey());
    let search = MenuItem::with_id(app, "search", "Search…", true, accelerator.as_deref())?;
    let open = MenuItem::with_id(app, "open", "Open DigUp", true, None::<&str>)?;
    let folders = MenuItem::with_id(app, "folders", "Choose Folders…", true, None::<&str>)?;
    let index = MenuItem::with_id(app, "index", "Index Now", true, None::<&str>)?;
    let pause = MenuItem::with_id(app, "pause", "Pause Indexing", true, None::<&str>)?;
    let pause_30 = MenuItem::with_id(app, "pause_30", "Pause for 30 minutes", true, None::<&str>)?;
    let pause_120 = MenuItem::with_id(app, "pause_120", "Pause for 2 hours", true, None::<&str>)?;
    let settings = MenuItem::with_id(app, "settings", "Settings…", true, None::<&str>)?;
    let check = MenuItem::with_id(app, "check", "Check for Updates…", true, None::<&str>)?;
    let quit_item = MenuItem::with_id(app, "quit", "Quit DigUp", true, None::<&str>)?;
    let separator = PredefinedMenuItem::separator(app)?;
    let menu = Menu::with_items(
        app,
        &[
            &status,
            &separator,
            &search,
            &open,
            &folders,
            &index,
            &pause,
            &pause_30,
            &pause_120,
            &settings,
            &check,
            &PredefinedMenuItem::separator(app)?,
            &quit_item,
        ],
    )?;
    // DigUp's logo, in its colors (tray_icon.rs).
    let initial = TrayVisual { paused: false, held: false, error: false, step: None, update: false };
    *shell.tray_visual.lock().unwrap() = Some(initial);
    TrayIconBuilder::with_id("digup")
        .icon(tray_icon::for_status(false, false, false, None, false))
        .tooltip("DigUp")
        .menu(&menu)
        .show_menu_on_left_click(cfg!(target_os = "macos"))
        .on_menu_event(|app, event| match event.id().as_ref() {
            // Defer panel show until the native tray menu finishes dismissing so focus doesn't immediately blur-hide it.
            "search" => later(app, show_panel),
            "open" => show_window_or_setup(app),
            "folders" => later(app, |app| {
                let _ = show_setup(app);
            }),
            "index" => run_index(app),
            "pause" => {
                let paused = app.state::<Arc<Shell>>().status.lock().unwrap().paused;
                set_paused(app, !paused, None);
            }
            "pause_30" => {
                let until = hours::now_epoch_secs().saturating_add(30 * 60);
                set_paused(app, true, Some(until));
            }
            "pause_120" => {
                let until = hours::now_epoch_secs().saturating_add(120 * 60);
                set_paused(app, true, Some(until));
            }
            "settings" => later(app, |app| {
                let _ = show_settings(app, None);
            }),
            "update" => updates::offer(app),
            "check" => {
                let app = app.clone();
                tauri::async_runtime::spawn(async move { updates::check(&app, true).await });
            }
            "quit" => quit(app),
            _ => {}
        })
        .on_tray_icon_event(|tray, event| {
            // Windows (and trays on Linux that report clicks): a click opens DigUp's window, as a click on an app's
            // tray icon does there, or shows the search panel if the person chose that (Settings → General); the menu
            // is on the other button.
            if let TrayIconEvent::Click { button: MouseButton::Left, button_state: MouseButtonState::Up, .. } = event {
                if !cfg!(target_os = "macos") {
                    let app = tray.app_handle();
                    let shell = app.state::<Arc<Shell>>();
                    if shell.settings.lock().unwrap().tray_click == "panel" {
                        // Debounce 200 ms after blur-hide so clicking the tray icon while the panel is open closes it
                        // instead of blur-hiding on mouse-down and reopening on mouse-up.
                        let recently_hidden = shell
                            .last_hidden
                            .lock()
                            .unwrap()
                            .is_some_and(|at| at.elapsed() < Duration::from_millis(200));
                        if !recently_hidden {
                            later(app, toggle_panel);
                        }
                    } else {
                        show_window_or_setup(app);
                    }
                }
            }
        })
        .build(app)?;
    *shell.status_item.lock().unwrap() = Some(status);
    *shell.search_item.lock().unwrap() = Some(search);
    *shell.index_item.lock().unwrap() = Some(index);
    *shell.pause_item.lock().unwrap() = Some(pause);
    *shell.pause_30_item.lock().unwrap() = Some(pause_30);
    *shell.pause_120_item.lock().unwrap() = Some(pause_120);
    *shell.tray_menu.lock().unwrap() = Some(menu);
    Ok(())
}

/// "Index only at set hours" & timed pause countdown/auto-resume: every half minute on the async runtime (no idle OS
/// thread), woken immediately on shutdown. (`setup()` runs the first check synchronously.)
fn watch_hours(app: &AppHandle) {
    let shell = app.state::<Arc<Shell>>().inner().clone();
    let app = app.clone();
    let timer_gen = shell.timers_gen.load(Ordering::SeqCst);
    tauri::async_runtime::spawn(async move {
        loop {
            if tokio::time::timeout(Duration::from_secs(30), shell.shutdown_notify.notified())
                .await
                .is_ok()
            {
                return;
            }
            if shell.quitting.load(Ordering::SeqCst) || shell.timers_gen.load(Ordering::SeqCst) != timer_gen {
                return;
            }
            held_now(&app);
        }
    });
}

/// Brings quiet-hours hold and timed pause expiration/countdown up to date with the clock and settings.
fn held_now(app: &AppHandle) {
    let shell = app.state::<Arc<Shell>>().inner().clone();
    // F7: Auto-resume when a timed pause expires, or refresh the countdown text while active.
    let (expired_pause, ticking_pause) = {
        let status = shell.status.lock().unwrap();
        match (status.paused, status.paused_until) {
            (true, Some(until)) if hours::now_epoch_secs() >= until => (true, false),
            (true, Some(_)) => (false, true),
            _ => (false, false),
        }
    };
    // Update `held_until` BEFORE clearing an expired timed pause so `set_paused(false)` never triggers `run_index()`
    // on the same tick that quiet hours begin.
    let held = {
        let settings = shell.settings.lock().unwrap();
        (settings.index_hours_on && !settings.index_hours.contains(hours::now()))
            .then(|| hours::clock(settings.index_hours.start))
    };
    let before = std::mem::replace(&mut shell.status.lock().unwrap().held_until, held.clone());
    if expired_pause {
        set_paused(app, false, None);
    }
    if before == held {
        if ticking_pause {
            changed(app);
        }
        return;
    }
    if held.is_some() {
        clear_index_active(&shell);
        let stopping = shell.clone();
        let done_app = app.clone();
        tauri::async_runtime::spawn_blocking(move || {
            if stopping.index.stop_if(|| stopping.status.lock().unwrap().held_until.is_some()) {
                clear_index_active(&stopping);
                changed(&done_app);
            }
        });
    }
    changed(app);
    if held.is_none() {
        run_index(app);
    }
}

/// Pause Indexing stops the index helper (what it was reading is read again later) and starts none until Resume or
/// until `paused_until` (F7 timed pause); search goes on. As on the Mac, a new launch isn't paused.
fn set_paused(app: &AppHandle, paused: bool, paused_until: Option<u64>) {
    let shell = app.state::<Arc<Shell>>().inner().clone();
    let gen = shell.pause_gen.fetch_add(1, Ordering::SeqCst) + 1;
    {
        let mut status = shell.status.lock().unwrap();
        status.paused = paused;
        status.paused_until = if paused { paused_until } else { None };
    }
    if paused {
        clear_index_active(&shell);
        // Stop `index-service` off the main thread only if this pause is still current (a fast Resume bumps `pause_gen`).
        let stopping = shell.clone();
        let done_app = app.clone();
        tauri::async_runtime::spawn_blocking(move || {
            let stopped = stopping.index.stop_if(|| {
                stopping.pause_gen.load(Ordering::SeqCst) == gen && stopping.status.lock().unwrap().paused
            });
            if stopped {
                clear_index_active(&stopping);
                changed(&done_app);
            }
        });
    }
    changed(app);
    if !paused {
        run_index(app);
    }
}

/// Spawns a single dedicated worker thread serializing all tray menu diffs, Linux D-Bus `tray_host_present` checks,
/// tray icon redraws, and `"state"` event emits so concurrent callers never interleave or block Tokio/UI threads.
pub(crate) fn start_ui_worker(app: &AppHandle, shell: &Arc<Shell>) {
    let mut slot = shell.ui_tx.lock().unwrap();
    if slot.is_some() {
        return;
    }
    let (tx, rx) = std::sync::mpsc::channel::<UiUpdate>();
    *slot = Some(tx);
    drop(slot);
    let worker_app = app.clone();
    let worker_shell = shell.clone();
    let _ = std::thread::Builder::new().name("digup-ui-sync".into()).spawn(move || {
        while let Ok(first) = rx.recv() {
            let mut latest = first;
            let mut shutdown = matches!(latest, UiUpdate::Shutdown);
            while !shutdown {
                match rx.try_recv() {
                    Ok(UiUpdate::Shutdown) => {
                        shutdown = true;
                        break;
                    }
                    Ok(UiUpdate::Changed) if matches!(latest, UiUpdate::Changed) => continue,
                    Ok(other) => {
                        apply_ui_update(&worker_app, &worker_shell, latest);
                        latest = other;
                    }
                    Err(_) => break,
                }
            }
            if shutdown {
                return;
            }
            apply_ui_update(&worker_app, &worker_shell, latest);
        }
    });
}

fn dispatch_ui_update(app: &AppHandle, update: UiUpdate) {
    let shell = app.state::<Arc<Shell>>().inner().clone();
    let fallback = {
        let mut slot = shell.ui_tx.lock().unwrap();
        match slot.as_ref() {
            Some(tx) => match tx.send(update) {
                Ok(()) => None,
                Err(std::sync::mpsc::SendError(unsent)) => {
                    *slot = None;
                    Some(unsent)
                }
            },
            None => Some(update),
        }
    };
    if let Some(unsent) = fallback {
        apply_ui_update(app, &shell, unsent);
    }
}

fn apply_ui_update(app: &AppHandle, shell: &Arc<Shell>, update: UiUpdate) {
    match update {
        UiUpdate::Shutdown => {}
        UiUpdate::StatusOverride(text) => {
            if let Some(status) = shell.status_item.lock().unwrap().as_ref() {
                let _ = status.set_text(&text);
            }
            shell.tray_menu_state.lock().unwrap().status_text = text;
        }
        UiUpdate::Changed => apply_changed(app, shell),
    }
}

/// A problem to see in the tray's first line (the shortcut is taken…), until indexing next has news.
fn set_status(app: &AppHandle, text: &str) {
    dispatch_ui_update(app, UiUpdate::StatusOverride(text.to_string()));
}

/// Coalesced version of `changed()` for high-frequency indexing/download progress bursts (~120 ms throttle with a
/// trailing flush so final progress is never lost).
fn changed_coalesced(app: &AppHandle) {
    let shell = app.state::<Arc<Shell>>().inner().clone();
    let (emit_now, schedule_delay) = {
        let mut state = shell.changed_coalesce.lock().unwrap();
        match state.last_sent {
            Some(last) if last.elapsed() < CHANGED_COALESCE_INTERVAL => {
                if state.scheduled {
                    (false, None)
                } else {
                    state.scheduled = true;
                    let remaining = CHANGED_COALESCE_INTERVAL.saturating_sub(last.elapsed());
                    (false, Some(remaining))
                }
            }
            _ => {
                state.last_sent = Some(Instant::now());
                state.scheduled = false;
                (true, None)
            }
        }
    };
    if emit_now {
        dispatch_ui_update(app, UiUpdate::Changed);
    } else if let Some(delay) = schedule_delay {
        let delayed_app = app.clone();
        let delayed_shell = shell;
        tauri::async_runtime::spawn(async move {
            tokio::time::sleep(delay).await;
            {
                let mut state = delayed_shell.changed_coalesce.lock().unwrap();
                state.scheduled = false;
                state.last_sent = Some(Instant::now());
            }
            if !delayed_shell.quitting.load(Ordering::SeqCst) {
                dispatch_ui_update(&delayed_app, UiUpdate::Changed);
            }
        });
    }
}

/// Indexing or the model moved on: the tray's first line, tooltip, items, icon, and every page follow immediately.
fn changed(app: &AppHandle) {
    let shell = app.state::<Arc<Shell>>();
    {
        let mut state = shell.changed_coalesce.lock().unwrap();
        state.last_sent = Some(Instant::now());
        state.scheduled = false;
    }
    dispatch_ui_update(app, UiUpdate::Changed);
}

fn apply_changed(app: &AppHandle, shell: &Arc<Shell>) {
    if shell.quitting.load(Ordering::SeqCst) {
        return;
    }
    let snapshot = shell.snapshot();
    let folders = {
        let settings = shell.settings.lock().unwrap();
        !shell.folders_from(&settings).is_empty() || !shell.code_folders_from(&settings).is_empty()
    };

    let base_line = snapshot["line"].as_str().unwrap_or_default();
    let is_paused = snapshot["paused"] == true;
    let is_busy = snapshot["busy"] == true;
    let is_failed = snapshot["activity"] == "failed";
    let status_text = match snapshot["hotkeyError"].as_str() {
        Some(err) if !err.is_empty() && !is_busy && !is_failed => format!("{base_line} · {err}"),
        _ => base_line.to_string(),
    };
    let tooltip = if base_line.is_empty() {
        "DigUp".to_string()
    } else {
        format!("DigUp — {base_line}")
    };
    let index_enabled = folders && !is_busy;
    let pause_text = if is_paused { "Resume Indexing" } else { "Pause Indexing" }.to_string();
    let timed_pause_enabled = folders && !is_paused;

    // Diff against last pushed tray values so unchanged fields avoid redundant native menu / DBusMenu updates.
    let (
        update_status,
        update_tooltip,
        update_index,
        update_pause_text,
        update_pause_enabled,
        update_timed_pause,
    ) = {
        let mut prev = shell.tray_menu_state.lock().unwrap();
        let u_status = prev.status_text != status_text;
        let u_tooltip = prev.tooltip != tooltip;
        let u_index = prev.index_enabled != Some(index_enabled);
        let u_pause_text = prev.pause_text != pause_text;
        let u_pause_enabled = prev.pause_enabled != Some(folders);
        let u_timed = prev.timed_pause_enabled != Some(timed_pause_enabled);
        if u_status {
            prev.status_text = status_text.clone();
        }
        if u_tooltip {
            prev.tooltip = tooltip.clone();
        }
        if u_index {
            prev.index_enabled = Some(index_enabled);
        }
        if u_pause_text {
            prev.pause_text = pause_text.clone();
        }
        if u_pause_enabled {
            prev.pause_enabled = Some(folders);
        }
        if u_timed {
            prev.timed_pause_enabled = Some(timed_pause_enabled);
        }
        (u_status, u_tooltip, u_index, u_pause_text, u_pause_enabled, u_timed)
    };

    if update_status {
        if let Some(status) = shell.status_item.lock().unwrap().as_ref() {
            let _ = status.set_text(&status_text);
        }
    }
    if update_tooltip {
        if let Some(tray) = app.tray_by_id("digup") {
            let _ = tray.set_tooltip(Some(tooltip.as_str()));
        }
    }
    if update_index {
        if let Some(index) = shell.index_item.lock().unwrap().as_ref() {
            let _ = index.set_enabled(index_enabled);
        }
    }
    if update_pause_text || update_pause_enabled {
        if let Some(pause) = shell.pause_item.lock().unwrap().as_ref() {
            if update_pause_text {
                let _ = pause.set_text(&pause_text);
            }
            if update_pause_enabled {
                let _ = pause.set_enabled(folders);
            }
        }
    }
    if update_timed_pause {
        if let Some(item) = shell.pause_30_item.lock().unwrap().as_ref() {
            let _ = item.set_enabled(timed_pause_enabled);
        }
        if let Some(item) = shell.pause_120_item.lock().unwrap().as_ref() {
            let _ = item.set_enabled(timed_pause_enabled);
        }
    }
    update_line(app, shell);

    // Compute tray icon diff, DROP `tray_visual` lock BEFORE D-Bus / `set_icon`, and redraw via `tray_icon::for_status`.
    let (visual, progress) = TrayVisual::from_snapshot(&snapshot);
    let needs_redraw = {
        let shown = shell.tray_visual.lock().unwrap();
        shown.is_some() && *shown != Some(visual)
    };
    if needs_redraw && tray_host_present(shell) {
        if let Some(tray) = app.tray_by_id("digup") {
            let img = tray_icon::for_status(visual.paused, visual.held, visual.error, progress, visual.update);
            if tray.set_icon(Some(img)).is_ok() {
                *shell.tray_visual.lock().unwrap() = Some(visual);
            }
        }
    }
    let _ = app.emit("state", snapshot);
}

/// Whether something will draw the tray icon. On Linux libappindicator needs a StatusNotifier host (a bar with a
/// tray); without one (Hyprland without a bar's tray, a bare session) every redraw logs a Gtk-CRITICAL, so the icon is
/// left as it is until a host shows up (re-checked every 30 s when absent, 60 s when present, with a 1 s D-Bus timeout).
fn tray_host_present(shell: &Shell) -> bool {
    #[cfg(target_os = "linux")]
    {
        let cached = *shell.tray_host.lock().unwrap();
        if let Some((present, asked)) = cached {
            let ttl = if present { Duration::from_secs(60) } else { Duration::from_secs(30) };
            if asked.elapsed() < ttl {
                return present;
            }
        }
        let present = (|| -> zbus::Result<bool> {
            let connection = zbus::blocking::connection::Builder::session()?
                .method_timeout(Duration::from_secs(1))
                .build()?;
            let bus = zbus::blocking::fdo::DBusProxy::new(&connection)?;
            Ok(bus.name_has_owner("org.kde.StatusNotifierWatcher".try_into()?)?)
        })()
        .unwrap_or(true);   // can't tell: draw as before
        let mut known = shell.tray_host.lock().unwrap();
        if known.map_or(true, |(was, _)| was != present) {
            eprintln!("digup-shell: tray host {}", if present { "found" } else { "not found: the icon isn't redrawn" });
        }
        *known = Some((present, std::time::Instant::now()));
        present
    }
    #[cfg(not(target_os = "linux"))]
    {
        let _ = shell;
        true
    }
}

/// The waiting update's line in the tray menu, under the status line: added when one is found, its words following the
/// download, gone when there's none.
fn update_line(app: &AppHandle, shell: &Shell) {
    let menu = shell.tray_menu.lock().unwrap();
    let Some(menu) = menu.as_ref() else { return };
    let mut shown = shell.update_item.lock().unwrap();
    match (shell.updates.menu_text(), shown.as_ref()) {
        (Some((text, enabled)), Some((item, _))) => {
            let _ = item.set_text(text);
            let _ = item.set_enabled(enabled);
        }
        (Some((text, enabled)), None) => {
            let made = MenuItem::with_id(app, "update", text, enabled, None::<&str>)
                .and_then(|item| Ok((item, PredefinedMenuItem::separator(app)?)));
            if let Ok((item, line)) = made {
                if menu.insert(&item, 2).is_ok() {
                    if menu.insert(&line, 3).is_ok() {
                        *shown = Some((item, line));
                    } else {
                        let _ = menu.remove(&item);
                    }
                }
            }
        }
        (None, Some((item, line))) => {
            let _ = menu.remove(item);
            let _ = menu.remove(line);
            *shown = None;
        }
        (None, None) => {}
    }
}

// MARK: The helpers' events

fn search_event(app: &AppHandle, event: Value) {
    if cfg!(debug_assertions) {
        println!("search: {event}");
    }
    app.state::<Arc<Shell>>().metrics.lock().unwrap().record_search_event(&event);
    if event["event"] == "ready" {
        if let Some(index) = event["index"].as_str() {
            let _ = app.asset_protocol_scope().allow_directory(Path::new(index).join("previews"), false);
        }
    }
    let _ = app.emit("helper", json!({"from": "search", "event": event}));
}

fn index_event(app: &AppHandle, event: Value) {
    if cfg!(debug_assertions) {
        println!("index: {event}");
    }
    let prune_cleared = {
        let shell = app.state::<Arc<Shell>>();
        let cleared = event
            .get("prune_gen")
            .and_then(Value::as_u64)
            .is_some_and(|generation| shell.complete_prune(generation));
        shell.status.lock().unwrap().apply(&event);
        shell.metrics.lock().unwrap().record_index_event(&event);
        cleared
    };
    if prune_cleared {
        let bg_shell = app.state::<Arc<Shell>>().inner().clone();
        tauri::async_runtime::spawn_blocking(move || {
            if !bg_shell.needs_prune() && bg_shell.settings.lock().unwrap().needs_prune {
                let _ = bg_shell.update_settings_sync(|settings| {
                    if !bg_shell.needs_prune() {
                        settings.needs_prune = false;
                    }
                });
            }
        });
    }
    let kind = event["event"].as_str().unwrap_or_default();
    match kind {
        "file" | "rest" => reload(app, false),
        "idle" => {
            reload(app, true);
            // A debug run through setup searches once the first index is in.
            let shell = app.state::<Arc<Shell>>();
            if let Some(query) = &shell.options.debug_query {
                if shell.options.debug_setup && !shell.debug_query_sent.swap(true, Ordering::SeqCst) {
                    let label = *shell.panel_label.lock().unwrap();
                    let _ = app.emit_to(label, "debug-query", query.clone());
                }
            }
        }
        // Do NOT call `reload` on "exit": "idle" already reloaded when work settled, and "exit" fires after linger
        // or during shutdown/benchmark/device switch where respawning `search-service` breaks updates & benchmarks.
        "ended" => index_ended(app, &event),
        _ => {}
    }
    if matches!(kind, "scanning" | "reading" | "file") {
        changed_coalesced(app);
    } else {
        changed(app);
    }
    let _ = app.emit("helper", json!({"from": "index", "event": event}));
}

/// The index helper ended by itself (helper.rs's "ended"). A sync asked of it as it was leaving (it exits a minute after
/// it's done) still has to happen; its watchdog's exit (75: a file whose reading ran away, which the next helper skips)
/// starts another, though not over and over if something else is wrong (as the Mac app's `Engine.helperExited`).
/// Unexpected non-zero crashes are surfaced in status/metrics and given a bounded self-healing retry.
fn index_ended(app: &AppHandle, event: &Value) {
    const STOPPED_ON_FILE: i64 = 75;
    let shell = app.state::<Arc<Shell>>().inner().clone();
    if shell.quitting.load(Ordering::SeqCst) {
        return;
    }
    match event["status"].as_i64() {
        Some(STOPPED_ON_FILE) => {
            let count = {
                let mut stops = shell.watchdog_stops.lock().unwrap();
                stops.retain(|stop| stop.elapsed() < Duration::from_secs(600));
                stops.push(Instant::now());
                stops.len()
            };
            if count > 3 {
                let msg = "Indexing stopped on files 4 times in 10 minutes".to_string();
                eprintln!("digup-shell: {msg}");
                {
                    let mut status = shell.status.lock().unwrap();
                    status.last_error = Some(msg.clone());
                    status.activity = status::Activity::Failed("Indexing stopped".into());
                }
                shell.metrics.lock().unwrap().record_error("watchdog", &msg);
            } else {
                run_index(app);
            }
        }
        Some(0) => {
            if event["owed"] == true || event["owed_code"] == true {
                run_index(app);
            }
        }
        other => {
            let msg = match other {
                Some(code) => format!("Index helper exited unexpectedly (code {code})"),
                None => "Index helper terminated unexpectedly".into(),
            };
            eprintln!("digup-shell: {msg}");
            {
                let mut status = shell.status.lock().unwrap();
                if !matches!(status.activity, status::Activity::Failed(_)) {
                    status.activity = status::Activity::Failed("Indexing stopped".into());
                }
                if status.last_error.is_none() {
                    status.last_error = Some(msg.clone());
                }
            }
            shell.metrics.lock().unwrap().record_error("index", &msg);
            // Bounded self-healing retry (up to 2 retries within 10 min) for transient NPU/GPU worker crashes.
            let attempts = {
                let mut crashes = shell.crash_stops.lock().unwrap();
                crashes.retain(|at| at.elapsed() < Duration::from_secs(600));
                crashes.push(Instant::now());
                crashes.len()
            };
            if attempts <= 2 && may_index(&shell) {
                let retry_app = app.clone();
                let retry_shell = shell.clone();
                tauri::async_runtime::spawn(async move {
                    tokio::time::sleep(Duration::from_secs(5)).await;
                    if !retry_shell.quitting.load(Ordering::SeqCst) {
                        run_index(&retry_app);
                    }
                });
            }
        }
    }
}

fn default_openvino_hardware_label(has_npu: bool, has_intel_gpu: bool) -> &'static str {
    match (has_npu, has_intel_gpu) {
        (true, true) => "Intel NPU & GPU",
        (true, false) => "Intel NPU",
        (false, true) => "Intel GPU",
        (false, false) => "OpenVINO",
    }
}

fn model_event(app: &AppHandle, event: Value) {
    let kind = event["event"].as_str().unwrap_or_default();
    if cfg!(debug_assertions) && kind != "progress" {
        println!("model: {event}");
    }
    let shell = app.state::<Arc<Shell>>().inner().clone();
    shell.metrics.lock().unwrap().record_model_event(&event);
    let before = shell.model_state.lock().unwrap().clone();
    let state = match kind {
        "progress" => {
            shell.models_changed.store(true, Ordering::SeqCst);
            let (bytes, total) = (event["all_bytes"].as_f64().unwrap_or(0.0), event["all_total"].as_f64().unwrap_or(1.0));
            json!({"state": "downloading", "bytes": bytes, "total": total})
        }
        "file" => {
            shell.models_changed.store(true, Ordering::SeqCst);
            *shell.models_size_cache.lock().unwrap() = None;
            json!({"state": "downloading", "from": event["from"], "bytes": before["bytes"], "total": before["total"]})
        }
        "npu_setup" | "openvino_setup" => {
            shell.models_changed.store(true, Ordering::SeqCst);
            let hardware = event["hardware"]
                .as_str()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| default_openvino_hardware_label(has_intel_npu(), has_intel_gpu()));
            let mut obj = json!({
                "state": kind,
                "stage": event["stage"],
                "hardware": hardware,
            });
            if let Some(msg) = event["message"].as_str().filter(|s| !s.is_empty()) {
                obj["message"] = json!(msg);
            }
            obj
        }
        "verifying" => json!({"state": "checking", "bytes": before["bytes"], "total": before["total"]}),
        "waiting" => json!({"state": "waiting"}),
        // Where it got to stays shown while it waits to try again.
        "retry" => {
            shell.models_changed.store(true, Ordering::SeqCst);
            json!({"state": "downloading", "bytes": before["bytes"], "total": before["total"], "problem": event["message"]})
        }
        "done" => {
            shell.model_rerun.store(false, Ordering::SeqCst);
            *shell.models_size_cache.lock().unwrap() = None;
            json!({"state": "ready"})
        }
        "error" => {
            shell.models_changed.store(true, Ordering::SeqCst);
            json!({"state": "failed", "message": event["message"]})
        }
        // The helper ended without saying done or why. The files may all be there (it died after the last one on
        // some Linux systems before 0.7.0-beta.2): run it once more, which verifies them and says done, or goes on.
        "stopped" => {
            if shell.quitting.load(Ordering::SeqCst) {
                return;
            }
            shell.models_changed.store(true, Ordering::SeqCst);
            if !shell.model_rerun.swap(true, Ordering::SeqCst) {
                let retry_shell = shell.clone();
                let retry_app = app.clone();
                tauri::async_runtime::spawn_blocking(move || {
                    if !retry_shell.quitting.load(Ordering::SeqCst) {
                        if let Err(error) = retry_shell.model.run(&retry_shell.download_launch()) {
                            model_event(&retry_app, json!({"event": "error", "message": error}));
                        }
                    }
                });
                json!({"state": "checking"})
            } else {
                json!({"state": "failed", "message": "the download stopped"})
            }
        }
        _ => return,
    };
    let ready = state["state"] == "ready";
    *shell.model_state.lock().unwrap() = state.clone();
    let _ = app.emit("model", state);
    if kind == "progress" {
        changed_coalesced(app);
    } else {
        changed(app);
    }
    if ready && !shell.quitting.load(Ordering::SeqCst) {
        let switched = shell.device_switch.swap(false, Ordering::SeqCst);
        let did_change = shell.models_changed.swap(false, Ordering::SeqCst);
        let encoder_unavailable = shell.metrics.lock().unwrap().encoder_unavailable();
        let ready_app = app.clone();
        let ready_shell = shell.clone();
        tauri::async_runtime::spawn_blocking(move || {
            // Only stop `search-service` if models/OpenVINO actually downloaded/changed or the encoder latched
            // unavailable; on a warm normal startup where models were already verified intact, keep `search-service` warm!
            if (did_change || encoder_unavailable) && !ready_shell.quitting.load(Ordering::SeqCst) {
                ready_shell.search.stop();
            }
            if !ready_shell.quitting.load(Ordering::SeqCst) {
                trigger_speed_check(&ready_app, !switched, switched);
            }
        });
    }
}

/// Claims `SpeedState::measuring` atomically and spawns the speed check (`digup speed --model`); skips the check
/// cleanly on startup when `costs.json` already has a fresh benchmark matching the active device.
fn trigger_speed_check(app: &AppHandle, wait_quiet: bool, force: bool) {
    let shell = app.state::<Arc<Shell>>().inner().clone();
    if shell.quitting.load(Ordering::SeqCst) {
        return;
    }
    // A Mac times itself without the model (Metal, and Vision for the OCR that indexing runs there).
    if cfg!(target_os = "macos") && !force {
        return run_index(app);
    }
    // Fast-path normal startups when `costs.json` already holds a fresh measurement for the active device.
    if !force && costs_fresh_for_active_device(&shell) {
        return run_index(app);
    }
    let Some(my_gen) = shell.speed.lock().unwrap().try_claim(force) else {
        return;
    };
    shell.status.lock().unwrap().measuring = true;
    changed(app);
    spawn_speed_check(app, wait_quiet, force, my_gen);
}

/// RAII guard guaranteeing `SpeedState::measuring` is always cleared even on early return or panic.
struct MeasuringGuard {
    shell: Arc<Shell>,
    app: AppHandle,
    disarmed: bool,
}

impl MeasuringGuard {
    fn disarm(&mut self) {
        self.disarmed = true;
    }
}

impl Drop for MeasuringGuard {
    fn drop(&mut self) {
        if !self.disarmed {
            self.shell.speed.lock().unwrap().abort();
            self.shell.status.lock().unwrap().measuring = false;
            if !self.shell.quitting.load(Ordering::SeqCst) {
                changed(&self.app);
            }
        }
    }
}

/// Runs `digup speed --model` on a worker thread with a 480 s timeout (allowing first-time OpenVINO NPU + Intel GPU
/// kernel compilation plus optional Vulkan/CPU benchmarking) and generation-based cancellation on quit/device-switch.
/// Callers must already hold `shell.speed.measuring == true`.
fn spawn_speed_check(app: &AppHandle, wait_quiet: bool, force: bool, my_gen: u64) {
    let shell = app.state::<Arc<Shell>>().inner().clone();
    let app = app.clone();
    std::thread::spawn(move || {
        let mut guard = MeasuringGuard { shell: shell.clone(), app: app.clone(), disarmed: false };
        let mut superseded = false;
        // Setup's folder estimates (walking folders, reading PDFs and media) would slow the check, and DigUp would then
        // take this computer for slower than it is: they go first (two minutes at most).
        let waiting = Instant::now();
        while shell.estimating.load(Ordering::SeqCst) > 0 && waiting.elapsed() < Duration::from_secs(120) {
            if shell.quitting.load(Ordering::SeqCst) {
                return;
            }
            if shell.speed.lock().unwrap().gen != my_gen {
                superseded = true;
                break;
            }
            std::thread::sleep(Duration::from_millis(250));
        }
        if shell.quitting.load(Ordering::SeqCst) {
            return;
        }
        if shell.speed.lock().unwrap().gen != my_gen {
            superseded = true;
        }

        let mut completed_reply: Option<Value> = None;
        if !superseded {
            let device_before = active_device(&shell);
            // At startup / first download, wait (a minute at most) for virus scanners and login noise to settle.
            // When the user explicitly switches compute device or clicks Re-run Benchmark, measure immediately.
            let quiet_seconds = if wait_quiet { "60" } else { "0" };
            let mut command = helper::command(&shell.options.helper);
            let mut args = vec!["speed", "--model"];
            if !force {
                args.push("--if-needed");
            }
            args.extend(["--when-quiet", quiet_seconds, "--json"]);
            command.args(args).args(shell.index_arguments());
            command.envs(shell.helper_env());
            // Its reply goes to speed.log after what it said on the way (the model's own lines go to the index's worker.log).
            let log = helper::open_log(&shell.logs.join("speed.log")).ok();
            let stderr_log = log.as_ref().and_then(|file| file.try_clone().ok());
            let started = hours::clock(hours::now());
            let cancel_shell = shell.clone();
            let run_result = helper::run_cancellable_with_timeout(
                command,
                Duration::from_secs(480),
                move || {
                    cancel_shell.quitting.load(Ordering::SeqCst)
                        || cancel_shell.speed.lock().unwrap().gen != my_gen
                },
                stderr_log,
            );
            if shell.speed.lock().unwrap().gen != my_gen {
                superseded = true;
            }
            if !superseded {
                let reply = match run_result {
                    Ok((status, stdout)) => String::from_utf8_lossy(&stdout)
                        .lines()
                        .filter_map(|line| serde_json::from_str(line).ok())
                        .last()
                        .unwrap_or_else(|| json!({"event": "speed", "error": format!("exit {status}")})),
                    Err(error) => json!({"event": "speed", "error": error}),
                };
                if let Some(mut log) = log {
                    use std::io::Write;
                    let _ = writeln!(log, "speed check from {started}: {reply}");
                }
                if cfg!(debug_assertions) {
                    println!("speed: {reply}");
                }
                invalidate_doctor_cache(&shell);
                *shell.active_device_cache.lock().unwrap() = None;
                let device_after = active_device(&shell);
                // Restart `search-service` if `costs.json`'s chosen device changed or a fresh measurement updated it so
                // semantic search uses the same device/encoder source as `index-service` (e.g. Intel NPU / Intel GPU).
                if !shell.quitting.load(Ordering::SeqCst) && (device_after != device_before || reply["measured"] == true) {
                    shell.search.stop();
                }
                completed_reply = Some(reply);
            }
        }

        let quitting = shell.quitting.load(Ordering::SeqCst);
        let outcome = shell.speed.lock().unwrap().finish(my_gen, !quitting);
        let still_measuring = matches!(outcome, SpeedFinish::Rerun(_));
        shell.status.lock().unwrap().measuring = still_measuring;
        guard.disarm();
        if let Some(reply) = completed_reply {
            let _ = app.emit("speed", reply);
        }
        changed(&app);
        if quitting {
            return;
        }
        match outcome {
            SpeedFinish::Rerun(next_gen) => {
                spawn_speed_check(&app, false, true, next_gen);
            }
            SpeedFinish::Done { superseded: final_superseded } => {
                if !superseded && !final_superseded && !shell.reconfiguring.load(Ordering::SeqCst) {
                    run_index(&app);
                }
            }
        }
    });
}

/// Has the search service read the index again (only if it is already running — never spawns an idle helper):
/// at once when indexing settles, else at most every three seconds.
fn reload(app: &AppHandle, now: bool) {
    let shell = app.state::<Arc<Shell>>().inner().clone();
    if shell.quitting.load(Ordering::SeqCst) {
        return;
    }
    {
        let mut reloaded = shell.reloaded.lock().unwrap();
        if !now && reloaded.elapsed() < Duration::from_secs(3) {
            return;
        }
        *reloaded = Instant::now();
    }
    tauri::async_runtime::spawn(async move {
        let reply = shell.search.ask_if_running(json!({"op": "reload"})).await;
        if cfg!(debug_assertions) {
            println!("search: reload {reply:?}");
        }
    });
}

#[cfg(test)]
mod tests {
    use serde_json::json;
    use std::path::{Path, PathBuf};

    #[test]
    fn login_entry_exec_is_replaced_and_escaped() {
        let entry = "[Desktop Entry]\nType=Application\nExec=/home/me/.local/opt/digup/usr/bin/digup-shell --at-login\nName=DigUp\n";
        let fixed = super::with_exec(entry, "\"/home/me/.local/opt/digup/AppRun\" --at-login");
        assert_eq!(fixed, "[Desktop Entry]\nType=Application\nExec=\"/home/me/.local/opt/digup/AppRun\" --at-login\nName=DigUp\n");

        assert_eq!(
            super::escape_desktop_exec_arg("/opt/My Apps/DigUp$1/AppRun"),
            "\"/opt/My Apps/DigUp\\$1/AppRun\""
        );
    }

    #[test]
    fn should_skip_local_search_respects_filters_and_explicit_kinds() {
        assert!(super::should_skip_local_search(&json!({"op": "search"}), "   ", None));
        assert!(!super::should_skip_local_search(&json!({"op": "search", "sort": "relevance"}), "notes", None));
        assert!(super::should_skip_local_search(&json!({"op": "search", "ext": ["pdf"]}), "notes", None));
        assert!(super::should_skip_local_search(&json!({"op": "search", "folder": "/docs"}), "notes", None));
        assert!(super::should_skip_local_search(&json!({"op": "search", "modified_after": 1700000000}), "notes", None));
        assert!(super::should_skip_local_search(&json!({"op": "search", "sort": "newest"}), "notes", None));
        assert!(!super::should_skip_local_search(
            &json!({"op": "search", "sort": "newest"}),
            "display",
            Some(&["setting".to_string()])
        ));

        // Exclusion arrays and inline file-scoped operators skip Windows Apps/Settings hits.
        assert!(super::should_skip_local_search(&json!({"op": "search", "excluded_kinds": ["screenshot"]}), "notes", None));
        assert!(super::should_skip_local_search(&json!({"op": "search", "excluded_ext": ["pdf"]}), "notes", None));
        assert!(super::should_skip_local_search(&json!({"op": "search", "excluded_folders": ["/archive"]}), "notes", None));
        assert!(super::should_skip_local_search(&json!({"op": "search", "min_size": 1024}), "notes", None));
        assert!(super::should_skip_local_search(&json!({"op": "search", "max_size": 4096}), "notes", None));
        for inline in [
            "report ext:pdf",
            "report -ext:pdf",
            "report in:Downloads",
            "report -in:Archive",
            "report folder:Work",
            "report -folder:Temp",
            "report kind:doc",
            "report -kind:app",
            "report type:pdf",
            "report after:7d",
            "report before:2026-01-01",
            "report larger:10mb",
            "report smaller:1mb",
            "report size:>10mb",
            "code:ext:pdf report",
        ] {
            assert!(
                super::should_skip_local_search(&json!({"op": "search"}), inline, None),
                "expected inline operator to skip local search: {inline}"
            );
        }

        // Quoted phrases, URLs, Windows paths, and unknown colon tokens must NOT skip local search.
        for normal in [
            "\"ext:pdf\" notes",
            "-\"in:Downloads\" notes",
            "http://example.com",
            "C:\\Users\\me\\shot.png",
            "login:admin",
            "9:41",
            "budget -after:7d",
            "report ext:",
            "report in:\"\"",
            "report in:\"   \"",
        ] {
            assert!(
                !super::should_skip_local_search(&json!({"op": "search"}), normal, None),
                "did not expect local search to be skipped: {normal}"
            );
        }
        // Empty exclusion arrays do not skip local search.
        assert!(!super::should_skip_local_search(
            &json!({"op": "search", "excluded_ext": [], "excluded_kinds": [], "excluded_folders": []}),
            "calculator",
            None
        ));
    }

    #[test]
    fn attach_pinned_paths_respects_existing_and_empty_values() {
        let pinned = vec![
            super::history::PinnedFile { path: "/docs/a.pdf".into(), ..Default::default() },
            super::history::PinnedFile { path: String::new(), ..Default::default() },
            super::history::PinnedFile { path: "/docs/b.md".into(), ..Default::default() },
        ];

        let mut req = json!({"op": "search", "q": "budget"});
        super::attach_pinned_paths(&mut req, &pinned);
        assert_eq!(req["pinned_paths"], json!(["/docs/a.pdf", "/docs/b.md"]));

        // Null value is treated as unset and filled in.
        let mut req_null = json!({"op": "search", "q": "budget", "pinned_paths": null});
        super::attach_pinned_paths(&mut req_null, &pinned);
        assert_eq!(req_null["pinned_paths"], json!(["/docs/a.pdf", "/docs/b.md"]));

        // Empty pinned history leaves pinned_paths omitted.
        let mut req_empty = json!({"op": "search", "q": "budget"});
        super::attach_pinned_paths(&mut req_empty, &[]);
        assert!(req_empty.get("pinned_paths").is_none());

        // Caller-supplied pinned_paths (even empty array) is preserved untouched.
        let mut req_custom = json!({"op": "search", "q": "budget", "pinned_paths": []});
        super::attach_pinned_paths(&mut req_custom, &pinned);
        assert_eq!(req_custom["pinned_paths"], json!([]));
    }

    #[test]
    fn merge_local_hits_respects_score_tiers_and_facets() {
        let file_reply = Ok(json!({
            "hits": [
                {"name": "strong-file.pdf", "score": 0.85, "kind": "pdf"},
                {"name": "weak-file.txt", "score": 0.40, "kind": "doc"},
            ],
            "strong": 1,
            "total_matches": 1,
            "counts_by_kind": {"pdf": 1},
            "meaning": true
        }));
        let local_hits = vec![
            json!({"name": "Exact App", "score": 0.95, "kind": "app"}),
            json!({"name": "Mid App", "score": 0.80, "kind": "app"}),
            json!({"name": "Weak Setting", "score": 0.60, "kind": "setting"}),
        ];
        let merged = super::merge_local_hits(file_reply, local_hits);
        let names: Vec<&str> = merged["hits"]
            .as_array()
            .unwrap()
            .iter()
            .map(|h| h["name"].as_str().unwrap())
            .collect();
        assert_eq!(names, vec!["Exact App", "strong-file.pdf", "Mid App", "weak-file.txt", "Weak Setting"]);
        assert_eq!(merged["strong"], 3);
        assert_eq!(merged["total_matches"], 3);
        assert_eq!(merged["counts_by_kind"]["pdf"], 1);
        assert_eq!(merged["counts_by_kind"]["app"], 2);
    }

    #[test]
    fn tray_visual_quantizes_active_progress_and_prioritizes_states() {
        let (v, _) = super::TrayVisual::from_snapshot(&json!({
            "paused": false, "heldUntil": null, "activity": "indexing", "progress": 0.01, "update": null
        }));
        assert_eq!(v.step, Some(1));

        let (v_near, _) = super::TrayVisual::from_snapshot(&json!({
            "paused": false, "heldUntil": null, "activity": "indexing", "progress": 0.99, "update": null
        }));
        assert_eq!(v_near.step, Some(23));

        let (v_err, _) = super::TrayVisual::from_snapshot(&json!({
            "paused": false, "heldUntil": null, "activity": "failed", "progress": 0.5, "update": {"version": "1.0"}
        }));
        assert!(v_err.error);
        assert!(v_err.update);
        assert_eq!(v_err.step, None);
    }

    #[test]
    fn resolve_log_path_routes_worker_logs_to_index_dir_and_rejects_unknown() {
        let logs = Path::new("/var/log/digup");
        let index = Path::new("/home/me/.local/share/digup/index");
        assert_eq!(
            super::resolve_log_path_in(logs, Some(index), "worker.log"),
            Some(PathBuf::from("/home/me/.local/share/digup/index/worker.log"))
        );
        assert_eq!(
            super::resolve_log_path_in(logs, Some(index), "worker-query.log"),
            Some(PathBuf::from("/home/me/.local/share/digup/index/worker-query.log"))
        );
        assert_eq!(super::resolve_log_path_in(logs, None, "worker.log"), None);
        assert_eq!(super::resolve_log_path_in(logs, None, "worker-query.log"), None);
        assert_eq!(
            super::resolve_log_path_in(logs, Some(index), "index.log"),
            Some(PathBuf::from("/var/log/digup/index.log"))
        );
        assert_eq!(
            super::resolve_log_path_in(logs, Some(index), "search.log"),
            Some(PathBuf::from("/var/log/digup/search.log"))
        );
        assert_eq!(super::resolve_log_path_in(logs, Some(index), "../etc/passwd"), None);
        assert_eq!(super::resolve_log_path_in(logs, Some(index), "unknown.log"), None);
    }

    #[test]
    fn read_log_tail_handles_missing_and_existing_files() {
        let dir = std::env::temp_dir().join(format!("digup-tail-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();

        let missing = super::read_log_tail_file(&dir.join("absent.log"), 10, false);
        assert_eq!(missing["exists"], false);
        assert_eq!(missing["tail"].as_array().unwrap().len(), 0);

        let log = dir.join("sample.log");
        let lines: Vec<String> = (1..=20).map(|i| format!("line {i}")).collect();
        std::fs::write(&log, lines.join("\n")).unwrap();
        let tail = super::read_log_tail_file(&log, 5, false);
        assert_eq!(tail["exists"], true);
        let got: Vec<&str> = tail["tail"].as_array().unwrap().iter().map(|v| v.as_str().unwrap()).collect();
        assert_eq!(got, vec!["line 16", "line 17", "line 18", "line 19", "line 20"]);

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn speed_state_atomically_handles_claim_rerun_and_supersede() {
        let mut s = super::SpeedState::default();
        let g1 = s.try_claim(false).expect("first claim succeeds");
        assert!(s.measuring);
        // Second forced claim while measuring schedules rerun and bumps gen without losing wakeup.
        assert_eq!(s.try_claim(true), None);
        assert!(s.rerun);
        assert_ne!(s.gen, g1);

        // Finishing g1 transitions directly into rerun generation while keeping `measuring == true`.
        let out = s.finish(g1, true);
        let g2 = match out {
            super::SpeedFinish::Rerun(next) => next,
            other => panic!("expected Rerun, got {other:?}"),
        };
        assert!(s.measuring);
        assert!(!s.rerun);

        // Supersede without rerun (device switch) cancels g2 without requesting a rerun.
        s.supersede_without_rerun();
        assert_eq!(s.finish(g2, true), super::SpeedFinish::Done { superseded: true });
        assert!(!s.measuring);
    }

    #[test]
    fn costs_json_freshness_validates_pace_openvino_runtimes_and_stale_vulkan() {
        let fresh_openvino = json!({
            "speed": {
                "device": "intel-gpu",
                "kinds": {"image": 2.0},
                "checks": 1,
                "doubtful": false,
                "forced": false,
                "npuChecked": true,
                "npuRuntime": super::EXPECTED_OPENVINO_RUNTIME,
                "intelGpuChecked": true,
                "intelGpuRuntime": super::EXPECTED_OPENVINO_RUNTIME
            }
        });
        assert!(super::costs_json_is_fresh(&fresh_openvino, None, true, true, false, false));

        // Stale OpenVINO runtime forces re-check.
        let stale_runtime = json!({
            "speed": {
                "device": "intel-gpu",
                "kinds": {"image": 2.0},
                "checks": 1,
                "intelGpuChecked": true,
                "intelGpuRuntime": "openvino-intel-npu-v1"
            }
        });
        assert!(!super::costs_json_is_fresh(&stale_runtime, None, false, true, false, false));
        assert!(!super::costs_json_is_fresh(&stale_runtime, Some("intel-gpu"), false, true, false, false));

        // Computed pace < 0.25 with checks < 3 triggers re-check even though `pace` isn't serialized in JSON.
        // Expected image cost = 0.12 * 10.0 = 1.2s; measured = 3.0s / 30 units = 0.1s -> ratio = 0.083 (< 0.25).
        let fast_real_indexing = json!({
            "tallies": {"image": {"units": 30.0, "seconds": 3.0}},
            "speed": {
                "device": "cpu",
                "kinds": {"image": 10.0},
                "checks": 1,
                "doubtful": false
            }
        });
        assert!(!super::costs_json_is_fresh(&fast_real_indexing, None, false, false, false, false));

        // Legacy Vulkan `gpu` on an Intel-iGPU-only PC (no NVIDIA/AMD Vulkan GPU) triggers re-benchmark.
        let legacy_intel_vk = json!({
            "speed": {
                "device": "gpu",
                "kinds": {"image": 1.0},
                "checks": 3,
                "intelGpuChecked": true,
                "intelGpuRuntime": super::EXPECTED_OPENVINO_RUNTIME
            }
        });
        assert!(!super::costs_json_is_fresh(&legacy_intel_vk, None, false, true, false, false));
        // On a machine WITH an NVIDIA/AMD Vulkan GPU, `device: "gpu"` stays fresh.
        assert!(super::costs_json_is_fresh(&legacy_intel_vk, None, false, true, true, false));

        // Disappeared NPU or Intel GPU in auto mode forces re-benchmark.
        let recorded_npu = json!({
            "speed": {
                "device": "npu",
                "kinds": {"image": 1.5},
                "checks": 2,
                "forced": false,
                "npuChecked": true,
                "npuRuntime": super::EXPECTED_OPENVINO_RUNTIME
            }
        });
        assert!(super::costs_json_is_fresh(&recorded_npu, None, true, false, false, false));
        assert!(!super::costs_json_is_fresh(&recorded_npu, None, false, false, false, false));

        let recorded_igpu = json!({
            "speed": {
                "device": "intel-gpu",
                "kinds": {"image": 1.5},
                "checks": 2,
                "forced": false,
                "intelGpuChecked": true,
                "intelGpuRuntime": super::EXPECTED_OPENVINO_RUNTIME
            }
        });
        assert!(super::costs_json_is_fresh(&recorded_igpu, None, false, true, false, false));
        assert!(!super::costs_json_is_fresh(&recorded_igpu, None, false, false, false, false));
    }

    #[test]
    fn device_backend_available_devices_and_preference_normalization() {
        assert_eq!(super::normalize_device_preference("intel-gpu").unwrap(), "intel-gpu");
        assert_eq!(super::normalize_device_preference("igpu").unwrap(), "intel-gpu");
        assert_eq!(super::normalize_device_preference("auto").unwrap(), "");
        assert_eq!(super::normalize_device_preference("NPU").unwrap(), "npu");
        assert_eq!(super::normalize_device_preference("Auto").unwrap(), "");
        assert_eq!(super::normalize_device_preference("  CPU  ").unwrap(), "cpu");
        assert_eq!(super::normalize_device_preference("Intel-GPU").unwrap(), "intel-gpu");
        assert!(super::normalize_device_preference("tpu").is_err());

        assert_eq!(super::active_backend_for(Some("intel-gpu"), "auto", false, true, false, false), "openvino");
        assert_eq!(super::active_backend_for(Some("npu"), "auto", true, false, false, false), "openvino");
        assert_eq!(super::active_backend_for(Some("gpu"), "auto", false, false, true, false), "vulkan");
        assert_eq!(super::active_backend_for(Some("gpu"), "auto", false, false, false, true), "metal");
        assert_eq!(super::active_backend_for(Some("cpu"), "cpu", false, true, false, false), "cpu");

        assert!(super::setup_uses_openvino(None, false, true));
        assert!(!super::setup_uses_openvino(Some("cpu"), false, true));
        assert!(super::setup_uses_openvino(Some("intel-gpu"), false, false));

        let devs = super::build_available_devices(true, true, true, false, "auto");
        let ids: Vec<&str> = devs.iter().map(|d| d["id"].as_str().unwrap()).collect();
        assert_eq!(ids, vec!["auto", "npu", "intel-gpu", "gpu", "cpu"]);

        let igpu_only = super::build_available_devices(false, true, false, false, "auto");
        let ids2: Vec<&str> = igpu_only.iter().map(|d| d["id"].as_str().unwrap()).collect();
        assert_eq!(ids2, vec!["auto", "intel-gpu", "cpu"]);
    }

    #[test]
    fn detect_pci_display_linux_distinguishes_intel_gpu_and_vulkan_gpus() {
        let base = std::env::temp_dir().join(format!("digup-pci-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        let pci = base.join("pci");
        let dri = base.join("dri");
        let intel = pci.join("0000_00_02.0");
        let intel_drm = intel.join("drm");
        std::fs::create_dir_all(&intel_drm).unwrap();
        std::fs::write(intel.join("vendor"), "0x8086\n").unwrap();
        std::fs::write(intel.join("class"), "0x030000\n").unwrap();
        std::fs::write(intel_drm.join("renderD128"), "").unwrap();

        assert!(super::detect_pci_display_linux(&pci, &dri, &["0x8086"], true, |p| p.ends_with("renderD128")));
        // Denied renderD128 permission -> false for Intel GPU.
        assert!(!super::detect_pci_display_linux(&pci, &dri, &["0x8086"], true, |_| false));
        // Intel GPU must not match NVIDIA/AMD Vulkan check.
        assert!(!super::detect_pci_display_linux(&pci, &dri, &["0x10de", "0x1002"], false, |_| true));

        let nv = pci.join("0000_01_00.0");
        std::fs::create_dir_all(&nv).unwrap();
        std::fs::write(nv.join("vendor"), "0x10de\n").unwrap();
        std::fs::write(nv.join("class"), "0x030200\n").unwrap();
        assert!(super::detect_pci_display_linux(&pci, &dri, &["0x10de", "0x1002"], false, |_| false));

        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn shortcuts_equal_compares_parsed_shortcuts_semantically() {
        #[cfg(not(target_os = "macos"))]
        assert!(super::shortcuts_equal("CommandOrControl+Shift+Space", "Ctrl+Shift+Space"));
        assert!(!super::shortcuts_equal("Ctrl+Shift+Space", "Ctrl+Alt+Space"));
    }

    #[test]
    fn asset_roots_to_allow_deduplicates_and_permits_readded_folders() {
        let already = vec!["/home/me/Docs".into()];
        let cur = vec!["/home/me/Docs".into(), "/home/me/Photos".into(), "".into(), "/home/me/Photos/".into()];
        let added = super::asset_roots_to_allow(&already, &cur);
        assert_eq!(added, vec!["/home/me/Photos"]);
    }

    #[test]
    fn retry_failed_chunks_and_root_args_stay_bounded() {
        let paths: Vec<String> = (0..130).map(|i| format!("/docs/file-{i}.pdf")).collect();
        let chunks = super::chunk_retry_paths(&paths, super::RETRY_PATH_CHUNK_ITEMS, super::RETRY_PATH_CHUNK_CHARS);
        assert_eq!(chunks.len(), 3);
        assert_eq!(chunks[0].len(), 64);
        assert_eq!(chunks[1].len(), 64);
        assert_eq!(chunks[2].len(), 2);

        let long_paths: Vec<String> = (0..4).map(|i| format!("/docs/{i}/{}", "a".repeat(200))).collect();
        let char_chunks = super::chunk_retry_paths(&long_paths, 64, 450);
        assert_eq!(char_chunks.len(), 2);

        let args = super::build_retry_failed_args(
            true,
            Some("/docs/root"),
            &["/docs/root/a.rs".into()],
            &["--index".into(), "/idx".into()],
        );
        assert_eq!(
            args,
            vec!["retry-failed", "--json", "--code", "--root", "/docs/root", "--path", "/docs/root/a.rs", "--index", "/idx"]
        );

        assert_eq!(super::normalize_retry_root(None), Ok(None));
        assert_eq!(super::normalize_retry_root(Some("  /docs/root  ".into())), Ok(Some("/docs/root".into())));
        assert_eq!(super::normalize_retry_root(Some("".into())), Err("Root path cannot be empty.".into()));
        assert_eq!(super::normalize_retry_root(Some("   \t ".into())), Err("Root path cannot be empty.".into()));
    }

    #[test]
    fn panel_area_validation_rejects_saturating_floats() {
        assert_eq!(super::wayland::valid_area_f64(10.2, 20.8, 300.1, 400.9), Some((10, 20, 301, 401)));
        assert_eq!(super::wayland::valid_area_f64(0.0, 0.0, 1e20, 100.0), None);
        assert_eq!(super::wayland::valid_area_f64(f64::NAN, 0.0, 100.0, 100.0), None);
        assert_eq!(super::wayland::valid_area_f64(-1.0, 0.0, 100.0, 100.0), None);
    }

    #[cfg(unix)]
    #[test]
    fn dir_size_skips_symlink_cycles() {
        let dir = std::env::temp_dir().join(format!("digup-dirsize-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("real.bin"), b"12345").unwrap();
        std::os::unix::fs::symlink(&dir, dir.join("loop")).unwrap();
        std::os::unix::fs::symlink(dir.join("real.bin"), dir.join("alias.bin")).unwrap();

        assert_eq!(super::dir_size(&dir), 5);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn valid_settings_tab_sanitizes_requested_tabs() {
        assert_eq!(super::valid_settings_tab(Some("diagnostics")), Some("diagnostics"));
        assert_eq!(super::valid_settings_tab(Some(" folders ")), Some("folders"));
        assert_eq!(super::valid_settings_tab(Some("evil&foo=1")), None);
        assert_eq!(super::valid_settings_tab(None), None);
    }
}
