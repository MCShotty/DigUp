//! What DigUp is doing, in the words the tray, the window and the panel use: the index helper's events and the model's
//! download turned into one line, a progress and a caveat for results (the Mac app's AppModel and EngineStatus).

use serde_json::{json, Value};

#[derive(Clone, Debug, Default, PartialEq)]
pub enum Activity {
    /// The index helper hasn't reported yet.
    #[default]
    Starting,
    /// The helper is walking the chosen folders (the `scanning` events, every 250 ms); a sync ends it.
    Scanning,
    Idle,
    /// A pass over new or changed files: `done` of `total`.
    Indexing { done: u64, total: u64 },
    /// The rest of long PDFs and documents: `done` of the `total` pages and chunks this pass reads, `files` unfinished.
    Finishing { done: u64, total: u64, files: u64 },
    Failed(String),
}

#[derive(Clone, Debug, Default)]
pub struct Status {
    pub activity: Activity,
    /// Files in the index, in any state.
    pub files: u64,
    /// Done or partly read: what search finds by what's in it.
    pub searchable: u64,
    /// Waiting to be read.
    pub pending: u64,
    /// Long files with pages or chunks still to read.
    pub unfinished: u64,
    /// Chosen folders that aren't there now (an unplugged drive), and ones DigUp can't read: skipped, files kept.
    pub missing: Vec<String>,
    /// What the last sync left out under each chosen folder, by reason (the helper's `left_out`), for Settings.
    pub left_out: Value,
    pub unreadable: Vec<String>,
    /// The speed check before the first index is running.
    pub measuring: bool,
    /// Indexing is paused (Pause Indexing): nothing is read until it's resumed; search goes on.
    pub paused: bool,
    /// When a timed pause automatically ends (Unix epoch seconds), if set.
    pub paused_until: Option<u64>,
    /// Outside the set hours (Settings → Folders): when they begin ("01:00").
    pub held_until: Option<String>,
    /// Startup or registration error for the global shortcut (cleared when a shortcut registers cleanly).
    pub hotkey_error: Option<String>,
    /// Most recent fatal or sync error message reported by `index-service`.
    pub last_error: Option<String>,
    /// Basename of the file currently being read (e.g. a slow video or large PDF).
    pub current_file: Option<String>,
    /// Kind of the file currently being read ("video", "pdf", ...).
    pub current_kind: Option<String>,
    /// Code-index counts (used when only code folders are configured, without clobbering active main indexing).
    pub code_files: u64,
    pub code_searchable: u64,
    pub code_pending: u64,
    code_only_indexing: bool,
}

impl Status {
    /// An index-service event (`Sources/digup/IndexService.swift`). Code-index events update code counts, fatal
    /// errors, and active state when no main folders are indexing, without clobbering an active main-index pass.
    pub fn apply(&mut self, event: &Value) {
        let kind = event["event"].as_str().unwrap_or_default();
        let count = |key: &str| event[key].as_u64().unwrap_or(0);
        if event["code"] == true {
            if matches!(kind, "sync" | "idle" | "waiting" | "counts") && event["files"].is_u64() {
                self.code_files = count("files");
                self.code_searchable = count("searchable");
                self.code_pending = count("pending");
            }
            let main_idle_empty = self.files == 0
                && (self.code_only_indexing
                    || matches!(self.activity, Activity::Starting | Activity::Scanning | Activity::Idle | Activity::Failed(_)));
            match kind {
                "scanning" if main_idle_empty => {
                    self.code_only_indexing = true;
                    self.activity = Activity::Scanning;
                }
                "reading" => {
                    if self.current_file.is_none() || main_idle_empty {
                        if let Some(path) = event["path"].as_str() {
                            let name = path.rsplit(['/', '\\']).find(|part| !part.is_empty()).unwrap_or(path);
                            self.current_file = Some(name.to_string());
                            self.current_kind = event["kind"].as_str().map(String::from);
                        }
                    }
                }
                "sync" => {
                    let new = count("new");
                    if main_idle_empty {
                        self.last_error = None;
                        if new > 0 || self.code_pending > 0 {
                            let total = if new > 0 { new } else { self.code_pending };
                            self.code_only_indexing = true;
                            self.activity = Activity::Indexing { done: 0, total };
                        } else if matches!(self.activity, Activity::Starting | Activity::Scanning | Activity::Failed(_)) {
                            self.code_only_indexing = false;
                            self.activity = Activity::Idle;
                        }
                    }
                }
                "file" => {
                    advance_file_counts(
                        self.code_files,
                        &mut self.code_searchable,
                        &mut self.code_pending,
                        event["state"].as_str(),
                    );
                    if self.code_only_indexing && self.files == 0 {
                        self.current_file = None;
                        self.current_kind = None;
                        self.last_error = None;
                        self.activity = Activity::Indexing { done: count("done"), total: count("total") };
                    } else if !matches!(self.activity, Activity::Indexing { .. } | Activity::Finishing { .. }) {
                        self.current_file = None;
                        self.current_kind = None;
                    }
                }
                "idle" | "waiting" => {
                    if self.code_only_indexing || main_idle_empty {
                        self.current_file = None;
                        self.current_kind = None;
                        if kind == "idle" {
                            self.last_error = None;
                        }
                        self.code_only_indexing = false;
                        self.activity = Activity::Idle;
                    }
                }
                "error" => {
                    self.current_file = None;
                    self.current_kind = None;
                    if let Some(msg) = event["message"].as_str() {
                        self.last_error = Some(msg.to_string());
                    }
                    if event["fatal"] == true {
                        self.code_only_indexing = false;
                        self.activity = Activity::Failed("Indexing stopped".into());
                    }
                }
                "exit" | "ended" => {
                    if self.code_only_indexing || self.files == 0 {
                        self.code_only_indexing = false;
                        self.clear_active();
                    }
                }
                _ => {}
            }
            return;
        }
        // Only count-bearing events carry the full index totals; "rest", "pruned", and "rescan" use "files" for
        // step/pruned/rescanned counts and omit "searchable", "pending", and "unfinished".
        if matches!(kind, "sync" | "idle" | "waiting" | "counts") && event["files"].is_u64() {
            self.files = count("files");
            self.searchable = count("searchable");
            self.pending = count("pending");
            self.unfinished = count("unfinished");
        }
        match kind {
            "scanning" => {
                self.code_only_indexing = false;
                self.activity = Activity::Scanning;
            }
            "reading" => {
                if let Some(path) = event["path"].as_str() {
                    let name = path.rsplit(['/', '\\']).find(|part| !part.is_empty()).unwrap_or(path);
                    self.current_file = Some(name.to_string());
                    self.current_kind = event["kind"].as_str().map(String::from);
                }
            }
            "sync" => {
                self.code_only_indexing = false;
                if event["left_out"].is_object() {
                    self.left_out = event["left_out"].clone();
                }
                self.last_error = None;
                let new = count("new");
                if new > 0 || self.pending > 0 {
                    let total = if new > 0 { new } else { self.pending };
                    self.activity = Activity::Indexing { done: 0, total };
                } else if matches!(self.activity, Activity::Starting | Activity::Scanning | Activity::Failed(_)) {
                    self.activity = Activity::Idle;
                }
            }
            "file" => {
                self.code_only_indexing = false;
                self.current_file = None;
                self.current_kind = None;
                self.last_error = None;
                self.activity = Activity::Indexing { done: count("done"), total: count("total") };
                // The counts come with a sync; each file read since leaves "waiting".
                advance_file_counts(
                    self.files,
                    &mut self.searchable,
                    &mut self.pending,
                    event["state"].as_str(),
                );
            }
            "rest" => {
                self.code_only_indexing = false;
                self.current_file = None;
                self.current_kind = None;
                self.activity = Activity::Finishing { done: count("done"), total: count("total"), files: count("files") };
            }
            "idle" => {
                self.code_only_indexing = false;
                self.current_file = None;
                self.current_kind = None;
                self.last_error = None;
                self.activity = Activity::Idle;
            }
            "waiting" => {
                self.code_only_indexing = false;
                self.current_file = None;
                self.current_kind = None;
                self.activity = Activity::Idle;
            }
            "missing" => {
                let paths = |key: &str| -> Vec<String> {
                    event[key].as_array().into_iter().flatten().filter_map(Value::as_str).map(String::from).collect()
                };
                self.missing = paths("folders");
                self.unreadable = paths("unreadable");
            }
            "error" => {
                self.current_file = None;
                self.current_kind = None;
                if let Some(msg) = event["message"].as_str() {
                    self.last_error = Some(msg.to_string());
                }
                if event["fatal"] == true {
                    self.code_only_indexing = false;
                    self.activity = Activity::Failed("Indexing stopped".into());
                }
            }
            // The helper is gone: whatever it was doing is over.
            "exit" | "ended" => {
                self.code_only_indexing = false;
                self.clear_active();
            }
            _ => {}
        }
    }

    /// Clears in-flight file and active pass state when `index-service` is stopped intentionally (Pause, quiet hours,
    /// benchmark, device switch, turning off code search) and may be terminated mid-file without emitting "exit".
    pub fn clear_active(&mut self) {
        self.current_file = None;
        self.current_kind = None;
        self.code_only_indexing = false;
        if matches!(
            self.activity,
            Activity::Starting | Activity::Scanning | Activity::Indexing { .. } | Activity::Finishing { .. }
        ) {
            self.activity = Activity::Idle;
        }
    }

    /// Clears a previous `Failed` state when starting a fresh retry pass.
    pub fn clear_failed(&mut self) {
        if matches!(self.activity, Activity::Failed(_)) {
            self.activity = Activity::Scanning;
            self.last_error = None;
        }
    }

    fn effective_counts(&self) -> (u64, u64, u64) {
        if self.files > 0 || self.code_files == 0 {
            (self.files, self.searchable, self.pending)
        } else {
            (self.code_files, self.code_searchable, self.code_pending)
        }
    }

    /// One line for the tray and the window: "Indexing 42% · 120 of 306", "306 files indexed".
    pub fn line(&self, has_folders: bool, model: &Value) -> String {
        self.line_at(has_folders, model, crate::hours::now_epoch_secs())
    }

    fn line_at(&self, has_folders: bool, model: &Value, now_epoch: u64) -> String {
        if !has_folders {
            return "No folders chosen yet".into();
        }
        if let Activity::Failed(problem) = &self.activity {
            return format!("⚠︎ {problem}");
        }
        // Nothing is read before the model is in (file names are searchable once indexing starts).
        if let Some(line) = download_line(model) {
            return line;
        }
        if self.measuring {
            return "Checking this computer's speed…".into();
        }
        let (_, searchable, pending) = self.effective_counts();
        // Paused or outside set hours takes precedence over any in-flight indexing activity while the helper winds down.
        if self.paused {
            if let Some(until) = self.paused_until {
                let remaining_secs = until.saturating_sub(now_epoch);
                if remaining_secs == 0 {
                    return "Paused · resuming…".into();
                }
                let mins = (remaining_secs + 59) / 60;
                if mins < 60 {
                    return format!("Paused · resumes in {mins}m");
                }
                return format!("Paused · resumes at {}", crate::hours::local_clock_for_epoch(until));
            }
            if pending > 0 {
                let waiting = format!("{} {} waiting", number(pending), plural(pending, "file", "files"));
                return format!("Paused · {waiting}");
            }
            let indexed = format!("{} {} indexed", number(searchable), plural(searchable, "file", "files"));
            return format!("{indexed} · paused");
        }
        if let Some(start) = &self.held_until {
            if pending > 0 {
                let waiting = format!("{} {} waiting", number(pending), plural(pending, "file", "files"));
                return format!("{waiting} · indexing from {start}");
            }
            let indexed = format!("{} {} indexed", number(searchable), plural(searchable, "file", "files"));
            return format!("{indexed} · indexing from {start}");
        }
        match self.activity {
            Activity::Starting => "Starting…".into(),
            Activity::Scanning => "Checking folders…".into(),
            Activity::Indexing { done, total } => format!("Indexing {}% · {} of {}", percent(done, total), number(done), number(total)),
            Activity::Finishing { done, total, files } => {
                let which = if files > 0 { format!("{} long {}", number(files), plural(files, "file", "files")) } else { "long files".into() };
                format!("Reading the rest of {which} · {}%", percent(done, total))
            }
            _ if pending > 0 => {
                let waiting = format!("{} {} waiting", number(pending), plural(pending, "file", "files"));
                format!("{waiting} to be indexed")
            }
            _ => {
                format!("{} {} indexed", number(searchable), plural(searchable, "file", "files"))
            }
        }
    }

    /// A few words beside the panel's field while results may be incomplete: "Indexing 42%", "Downloading model · 42%".
    pub fn badge(&self, model: &Value) -> Option<String> {
        if model["state"] == "downloading" {
            return Some(format!("Downloading model · {}%", (fraction(model) * 100.0) as u64));
        }
        if matches!(model["state"].as_str(), Some("npu_setup" | "openvino_setup")) {
            return Some(format!("Setting up {}…", openvino_setup_label(model)));
        }
        let (_, _, pending) = self.effective_counts();
        if self.paused && pending > 0 {
            return Some("Indexing paused".into());
        }
        if self.paused || self.held_until.is_some() {
            return None;
        }
        match self.activity {
            Activity::Indexing { done, total } if total > 0 => Some(format!("Indexing {}%", percent(done, total))),
            _ => None,
        }
    }

    /// Something is under way or can't start: Index Now has nothing to add.
    pub fn busy(&self, model: &Value) -> bool {
        model["state"] != "ready"
            || self.measuring
            || self.paused
            || self.held_until.is_some()
            || matches!(self.activity, Activity::Scanning | Activity::Indexing { .. } | Activity::Finishing { .. })
    }

    /// 0…1 while something is under way (the download, then an indexing pass or the rest of long files).
    pub fn progress(&self, model: &Value) -> Option<f64> {
        if model["state"] == "downloading" {
            return Some(fraction(model));
        }
        if self.paused || self.held_until.is_some() {
            return None;
        }
        match self.activity {
            Activity::Indexing { done, total } | Activity::Finishing { done, total, .. } if total > 0 => {
                Some((done as f64 / total as f64).clamp(0.0, 1.0))
            }
            _ => None,
        }
    }

    /// Why results may be incomplete right now: the model isn't in yet, or files aren't read yet.
    pub fn caveat(&self, model: &Value) -> Option<String> {
        match model["state"].as_str() {
            Some("downloading") => {
                return Some(format!("Matching words only until the model has downloaded ({}%)", (fraction(model) * 100.0) as u64))
            }
            Some("npu_setup" | "openvino_setup") => {
                return Some(format!("Matching words only while {} is being set up", openvino_setup_label(model)))
            }
            Some("waiting" | "failed") => return Some("Matching words only: the model isn't downloaded".into()),
            _ => {}
        }
        if !self.paused && self.held_until.is_none() {
            if let Activity::Indexing { done, total } = self.activity {
                if total > 0 {
                    return Some(format!("Still indexing ({}%): some files aren't in yet", percent(done, total)));
                }
            }
        }
        let (_, _, pending) = self.effective_counts();
        (pending > 0).then(|| {
            format!("{} {} indexed yet", number(pending), plural(pending, "file isn't", "files aren't"))
        })
    }

    /// What the pages show: the line, the progress, the caveat, and the counts.
    pub fn snapshot(&self, has_folders: bool, model: &Value) -> Value {
        let (files, searchable, pending) = self.effective_counts();
        let indexing = match self.activity {
            Activity::Indexing { done, total } => json!({"done": done, "total": total}),
            _ => Value::Null,
        };
        let rest = match self.activity {
            Activity::Finishing { done, total, files } => json!({"done": done, "total": total, "files": files}),
            _ => Value::Null,
        };
        json!({
            "line": self.line(has_folders, model),
            "progress": self.progress(model),
            "caveat": self.caveat(model),
            "indexing": indexing,
            "rest": rest,
            "files": files,
            "searchable": searchable,
            "pending": pending,
            "unfinished": self.unfinished,
            "missing": self.missing,
            "unreadable": self.unreadable,
            "measuring": self.measuring,
            "paused": self.paused,
            "pausedUntil": self.paused_until,
            "heldUntil": self.held_until,
            "hotkeyError": self.hotkey_error,
            "lastError": self.last_error,
            "currentFile": self.current_file,
            "currentKind": self.current_kind,
            "leftOut": self.left_out,
            "badge": self.badge(model),
            "busy": self.busy(model),
            "activity": match self.activity {
                Activity::Starting => "starting",
                Activity::Scanning => "syncing",
                Activity::Idle => "idle",
                Activity::Indexing { .. } => "indexing",
                Activity::Finishing { .. } => "finishing",
                Activity::Failed(_) => "failed",
            },
            "model": model,
        })
    }
}

/// Updates `(searchable, pending)` on a `"file"` event without double-counting already-searchable modified files
/// when `files` is known from a prior count-bearing event.
fn advance_file_counts(files: u64, searchable: &mut u64, pending: &mut u64, state: Option<&str>) {
    *pending = pending.saturating_sub(1);
    if matches!(state, Some("done" | "partial")) {
        if files > 0 {
            let cap = files.saturating_sub(*pending);
            if *searchable < cap {
                *searchable = searchable.saturating_add(1).min(cap);
            }
        } else {
            *searchable = searchable.saturating_add(1);
        }
    }
}

fn openvino_setup_label(model: &Value) -> &str {
    if let Some(hw) = model["hardware"].as_str().map(str::trim).filter(|s| !s.is_empty()) {
        return hw;
    }
    if model["state"].as_str() == Some("openvino_setup") {
        return "OpenVINO";
    }
    if model["message"].as_str().is_some_and(|m| m.contains("Intel NPU")) {
        return "Intel NPU";
    }
    "OpenVINO"
}

/// While the model isn't there, how its download goes.
fn download_line(model: &Value) -> Option<String> {
    match model["state"].as_str()? {
        "downloading" => Some(format!("Downloading the model · {}%", (fraction(model) * 100.0) as u64)),
        "npu_setup" | "openvino_setup" => Some(format!("Setting up {}…", openvino_setup_label(model))),
        "checking" => Some("Checking the model download…".into()),
        "waiting" => Some("Model download: waiting for the network".into()),
        "failed" => Some("⚠︎ The model download stopped".into()),
        _ => None,
    }
}

fn fraction(model: &Value) -> f64 {
    let (bytes, total) = (model["bytes"].as_f64().unwrap_or(0.0), model["total"].as_f64().unwrap_or(0.0));
    if total > 0.0 { (bytes / total).clamp(0.0, 1.0) } else { 0.0 }
}

/// Rounded down, so 100% means done.
fn percent(done: u64, total: u64) -> u64 {
    if total == 0 {
        0
    } else {
        (u128::from(done.min(total)) * 100 / u128::from(total)) as u64
    }
}

fn plural(count: u64, one: &'static str, many: &'static str) -> &'static str {
    if count == 1 { one } else { many }
}

/// "1,204"
pub fn number(value: u64) -> String {
    let digits = value.to_string();
    let mut out = String::new();
    for (index, digit) in digits.chars().enumerate() {
        if index > 0 && (digits.len() - index) % 3 == 0 {
            out.push(',');
        }
        out.push(digit);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lines() {
        let ready = json!({"state": "ready"});
        let mut status = Status::default();
        assert_eq!(status.line(false, &ready), "No folders chosen yet");
        assert_eq!(status.line(true, &ready), "Starting…");
        assert_eq!(status.line(true, &json!({"state": "downloading", "bytes": 432.0, "total": 865.0})),
                   "Downloading the model · 49%");
        let npu_setup = json!({"state": "npu_setup", "message": "Installing Intel NPU runtime…"});
        assert_eq!(status.line(true, &npu_setup), "Setting up Intel NPU…");
        assert_eq!(status.badge(&npu_setup).as_deref(), Some("Setting up Intel NPU…"));
        assert!(status.busy(&npu_setup));
        assert!(status.caveat(&npu_setup).is_some());
        status.apply(&json!({"event": "sync", "new": 306, "files": 306, "searchable": 0, "pending": 306}));
        assert_eq!(status.line(true, &ready), "Indexing 0% · 0 of 306");
        status.apply(&json!({"event": "file", "done": 129, "total": 306}));
        assert_eq!(status.line(true, &ready), "Indexing 42% · 129 of 306");
        assert_eq!(status.progress(&ready), Some(129.0 / 306.0));
        assert_eq!(status.caveat(&ready).as_deref(), Some("Still indexing (42%): some files aren't in yet"));
        status.apply(&json!({"event": "file", "done": 1, "total": 1, "code": true}));
        assert_eq!(status.line(true, &ready), "Indexing 42% · 129 of 306");
        status.apply(&json!({"event": "rest", "done": 40, "total": 100, "files": 3}));
        assert_eq!(status.line(true, &ready), "Reading the rest of 3 long files · 40%");
        status.apply(&json!({"event": "idle", "files": 1306, "searchable": 1306, "pending": 0, "unfinished": 0}));
        assert_eq!(status.line(true, &ready), "1,306 files indexed");
        assert_eq!(status.progress(&ready), None);
        assert_eq!(status.caveat(&ready), None);
        status.apply(&json!({"event": "reading", "path": "C:\\Users\\demo\\Videos\\clip.mp4", "kind": "video"}));
        assert_eq!(status.current_file.as_deref(), Some("clip.mp4"));
        assert_eq!(status.current_kind.as_deref(), Some("video"));
        status.apply(&json!({"event": "error", "message": "worker died", "fatal": true}));
        assert_eq!(status.line(true, &ready), "⚠︎ Indexing stopped");
        assert_eq!(status.last_error.as_deref(), Some("worker died"));
        assert_eq!(status.current_file, None);

        let mut held = Status { held_until: Some("01:00".into()), ..Status::default() };
        held.apply(&json!({"event": "counts", "files": 70, "searchable": 66, "pending": 4, "unfinished": 0}));
        assert_eq!(held.line(true, &ready), "4 files waiting · indexing from 01:00");
        assert!(held.busy(&ready));
        held.held_until = None;
        held.paused = true;
        assert_eq!(held.line(true, &ready), "Paused · 4 files waiting");
    }

    #[test]
    fn bulk_sync_with_zero_new_and_positive_pending_enters_indexing() {
        let ready = json!({"state": "ready"});
        let mut status = Status::default();
        status.apply(&json!({
            "event": "sync", "new": 0, "files": 250, "searchable": 100, "pending": 150, "unfinished": 0
        }));
        assert_eq!(status.activity, Activity::Indexing { done: 0, total: 150 });
        assert!(status.busy(&ready));
        assert_eq!(status.progress(&ready), Some(0.0));
        assert_eq!(status.line(true, &ready), "Indexing 0% · 0 of 150");
    }

    #[test]
    fn scanning_is_busy_and_clears_failed_on_retry() {
        let ready = json!({"state": "ready"});
        let mut status = Status::default();
        status.apply(&json!({"event": "error", "message": "boom", "fatal": true}));
        assert!(matches!(status.activity, Activity::Failed(_)));

        status.apply(&json!({"event": "scanning"}));
        assert_eq!(status.activity, Activity::Scanning);
        assert!(status.busy(&ready));
        assert_eq!(status.line(true, &ready), "Checking folders…");
    }

    #[test]
    fn code_only_events_update_counts_and_fatal_errors() {
        let ready = json!({"state": "ready"});
        let mut status = Status::default();
        status.apply(&json!({"event": "scanning", "code": true}));
        assert_eq!(status.activity, Activity::Scanning);
        status.apply(&json!({"event": "sync", "code": true, "new": 4, "files": 4, "searchable": 0, "pending": 4}));
        assert_eq!(status.activity, Activity::Indexing { done: 0, total: 4 });
        status.apply(&json!({"event": "reading", "code": true, "path": "/repo/src/lib.rs", "kind": "code"}));
        assert_eq!(status.current_file.as_deref(), Some("lib.rs"));
        status.apply(&json!({"event": "idle", "code": true, "files": 4, "searchable": 4, "pending": 0}));
        assert_eq!(status.activity, Activity::Idle);
        assert_eq!(status.line(true, &ready), "4 files indexed");
        assert_eq!(status.snapshot(true, &ready)["searchable"], 4);

        // Fatal error in code index is never silently dropped.
        status.apply(&json!({"event": "error", "code": true, "message": "code db locked", "fatal": true}));
        assert_eq!(status.activity, Activity::Failed("Indexing stopped".into()));
        assert_eq!(status.last_error.as_deref(), Some("code db locked"));
    }

    #[test]
    fn snapshot_includes_missing_unreadable_hotkey_error_and_timed_pause() {
        let ready = json!({"state": "ready"});
        let mut status = Status::default();
        status.apply(&json!({"event": "missing", "folders": ["/mnt/usb"], "unreadable": ["/root/secret"]}));
        status.hotkey_error = Some("The shortcut Ctrl+Shift+Space is taken".into());
        status.paused = true;
        status.paused_until = Some(1_700_001_440);

        let snap = status.snapshot(true, &ready);
        assert_eq!(snap["missing"], json!(["/mnt/usb"]));
        assert_eq!(snap["unreadable"], json!(["/root/secret"]));
        assert_eq!(snap["hotkeyError"], json!("The shortcut Ctrl+Shift+Space is taken"));
        assert_eq!(snap["pausedUntil"], json!(1_700_001_440u64));

        assert_eq!(status.line_at(true, &ready, 1_700_000_000), "Paused · resumes in 24m");
        assert_eq!(status.line_at(true, &ready, 1_700_001_440), "Paused · resuming…");

        status.paused_until = Some(1_700_007_200);
        let long_line = status.line_at(true, &ready, 1_700_000_000);
        assert!(long_line.starts_with("Paused · resumes at "), "{long_line}");
        assert_eq!(long_line.len(), "Paused · resumes at HH:MM".len());
    }

    #[test]
    fn rest_pruned_and_rescan_do_not_wipe_global_counts() {
        let ready = json!({"state": "ready"});
        let mut status = Status::default();
        status.apply(&json!({
            "event": "sync", "new": 0, "files": 500, "searchable": 490, "pending": 5, "unfinished": 3, "left_out": {}
        }));
        assert_eq!((status.files, status.searchable, status.pending, status.unfinished), (500, 490, 5, 3));

        status.apply(&json!({"event": "rest", "done": 20, "total": 80, "files": 3}));
        assert_eq!((status.files, status.searchable, status.pending, status.unfinished), (500, 490, 5, 3));
        let snap = status.snapshot(true, &ready);
        assert_eq!(snap["rest"], json!({"done": 20, "total": 80, "files": 3}));

        status.apply(&json!({"event": "pruned", "files": 12}));
        assert_eq!((status.files, status.searchable, status.pending, status.unfinished), (500, 490, 5, 3));

        status.apply(&json!({"event": "rescan", "files": 7}));
        assert_eq!((status.files, status.searchable, status.pending, status.unfinished), (500, 490, 5, 3));
    }

    #[test]
    fn sync_preserves_left_out_and_clears_failed_and_last_error() {
        let mut status = Status::default();
        status.apply(&json!({"event": "error", "message": "worker crashed", "fatal": true}));
        assert_eq!(status.activity, Activity::Failed("Indexing stopped".into()));
        assert_eq!(status.last_error.as_deref(), Some("worker crashed"));

        // Zero-new sync with left_out clears Failed and last_error while saving left_out.
        let left_out = json!({"/docs": {"code": 4}});
        status.apply(&json!({
            "event": "sync", "new": 0, "files": 10, "searchable": 10, "pending": 0, "unfinished": 0, "left_out": left_out
        }));
        assert_eq!(status.activity, Activity::Idle);
        assert_eq!(status.last_error, None);
        assert_eq!(status.left_out, left_out);

        // Positive-new sync also preserves left_out and clears last_error.
        status.apply(&json!({"event": "error", "message": "transient error"}));
        let updated_left_out = json!({"/docs": {"code": 9}});
        status.apply(&json!({
            "event": "sync", "new": 5, "files": 15, "searchable": 10, "pending": 5, "unfinished": 0, "left_out": updated_left_out
        }));
        assert_eq!(status.activity, Activity::Indexing { done: 0, total: 5 });
        assert_eq!(status.last_error, None);
        assert_eq!(status.left_out, updated_left_out);
    }

    #[test]
    fn clear_active_and_paused_precedence() {
        let ready = json!({"state": "ready"});
        let mut status = Status::default();
        status.apply(&json!({"event": "sync", "new": 10, "files": 100, "searchable": 90, "pending": 10}));
        status.apply(&json!({"event": "reading", "path": "/a/big.mp4", "kind": "video"}));
        assert_eq!(status.current_file.as_deref(), Some("big.mp4"));

        // Pausing mid-file immediately reflects paused in line/progress even before clear_active runs.
        status.paused = true;
        assert_eq!(status.line(true, &ready), "Paused · 10 files waiting");
        assert_eq!(status.progress(&ready), None);

        status.clear_active();
        assert_eq!(status.current_file, None);
        assert_eq!(status.current_kind, None);
        assert_eq!(status.activity, Activity::Idle);

        // clear_active preserves Failed state.
        status.paused = false;
        status.apply(&json!({"event": "error", "message": "fatal", "fatal": true}));
        status.clear_active();
        assert_eq!(status.activity, Activity::Failed("Indexing stopped".into()));
    }

    #[test]
    fn numbers() {
        assert_eq!(number(0), "0");
        assert_eq!(number(999), "999");
        assert_eq!(number(1000), "1,000");
        assert_eq!(number(1234567), "1,234,567");
    }

    #[test]
    fn openvino_setup_labels_adapt_to_hardware() {
        let status = Status::default();
        let igpu = json!({"state": "npu_setup", "hardware": "Intel GPU"});
        assert_eq!(status.line(true, &igpu), "Setting up Intel GPU…");
        assert_eq!(status.badge(&igpu).as_deref(), Some("Setting up Intel GPU…"));
        assert_eq!(status.caveat(&igpu).as_deref(), Some("Matching words only while Intel GPU is being set up"));
        assert!(status.busy(&igpu));

        let both = json!({"state": "npu_setup", "hardware": "Intel NPU & GPU"});
        assert_eq!(status.line(true, &both), "Setting up Intel NPU & GPU…");

        let generic = json!({"state": "openvino_setup"});
        assert_eq!(status.line(true, &generic), "Setting up OpenVINO…");
        assert_eq!(status.badge(&generic).as_deref(), Some("Setting up OpenVINO…"));
        assert_eq!(status.caveat(&generic).as_deref(), Some("Matching words only while OpenVINO is being set up"));

        let unlabeled = json!({"state": "npu_setup"});
        assert_eq!(status.line(true, &unlabeled), "Setting up OpenVINO…");
    }

    #[test]
    fn reindexed_modified_files_do_not_double_count_searchable() {
        let mut status = Status::default();
        // 10 files already searchable, 2 modified files pending.
        status.apply(&json!({"event": "sync", "new": 2, "files": 10, "searchable": 10, "pending": 2}));
        status.apply(&json!({"event": "file", "state": "done", "done": 1, "total": 2}));
        status.apply(&json!({"event": "file", "state": "done", "done": 2, "total": 2}));
        assert_eq!(status.pending, 0);
        assert_eq!(status.searchable, 10);

        // Mixed: 5 new + 5 already searchable (files=20, searchable=15, pending=10).
        status.apply(&json!({"event": "sync", "new": 10, "files": 20, "searchable": 15, "pending": 10}));
        for i in 1..=10 {
            status.apply(&json!({"event": "file", "state": "done", "done": i, "total": 10}));
        }
        assert_eq!(status.pending, 0);
        assert_eq!(status.searchable, 20);

        // Same clamping applies to code-index counts.
        status.apply(&json!({"event": "sync", "code": true, "new": 2, "files": 5, "searchable": 5, "pending": 2}));
        status.apply(&json!({"event": "file", "code": true, "state": "partial", "done": 1, "total": 2}));
        status.apply(&json!({"event": "file", "code": true, "state": "done", "done": 2, "total": 2}));
        assert_eq!(status.code_pending, 0);
        assert_eq!(status.code_searchable, 5);
    }
}
