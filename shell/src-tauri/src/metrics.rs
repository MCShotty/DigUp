//! Live performance telemetry and diagnostic report formatting for DigUp's Tauri shell.
//!
//! Tracks rolling search latencies (embed + search ms, avg, p95), live indexing throughput (`files/min`),
//! per-kind session durations, the currently active file being read, encoder state, and recent errors.

use serde_json::{json, Value};
use std::collections::{HashMap, VecDeque};
use std::time::{Duration, Instant};

const MAX_SEARCH_SAMPLES: usize = 50;
const MAX_LATENCY_HISTORY: usize = 30;
const MAX_KIND_SAMPLES: usize = 50;
const MAX_RECENT_ERRORS: usize = 15;
const MAX_RECENT_FAILED: usize = 10;
const THROUGHPUT_BUCKETS: usize = 20;
const THROUGHPUT_BUCKET_SECS: u64 = 15;
const ACTIVE_RATE_IDLE_TIMEOUT: Duration = Duration::from_secs(60);

#[derive(Clone, Debug)]
struct SearchSample {
    embed_ms: u64,
    search_ms: u64,
    total_ms: u64,
    wall_ms: u64,
    meaning: bool,
    hits: usize,
}

#[derive(Clone, Debug)]
struct CurrentFile {
    name: String,
    kind: String,
    started_at: Instant,
}

#[derive(Clone, Debug)]
struct ErrorEntry {
    source: String,
    message: String,
    clock: String,
}

#[derive(Clone, Debug)]
struct FailedFileEntry {
    name: String,
    kind: String,
    note: String,
    clock: String,
}

#[derive(Debug)]
pub struct Metrics {
    started_at: Instant,
    searches: VecDeque<SearchSample>,
    total_searches: u64,
    encoder_state: String,
    encoder_load_seconds: Option<f64>,
    encoder_source: Option<String>,
    encoder_error: Option<String>,
    current_file: Option<CurrentFile>,
    throughput_buckets: [u32; THROUGHPUT_BUCKETS],
    throughput_head_tick: u64,
    last_completed_at: Option<Instant>,
    session_indexed: u64,
    session_failed: u64,
    recent_failed: VecDeque<FailedFileEntry>,
    kind_ms: HashMap<String, VecDeque<u64>>,
    recent_errors: VecDeque<ErrorEntry>,
}

impl Default for Metrics {
    fn default() -> Self {
        Self {
            started_at: Instant::now(),
            searches: VecDeque::with_capacity(MAX_SEARCH_SAMPLES),
            total_searches: 0,
            encoder_state: "stopped".to_string(),
            encoder_load_seconds: None,
            encoder_source: None,
            encoder_error: None,
            current_file: None,
            throughput_buckets: [0; THROUGHPUT_BUCKETS],
            throughput_head_tick: 0,
            last_completed_at: None,
            session_indexed: 0,
            session_failed: 0,
            recent_failed: VecDeque::with_capacity(MAX_RECENT_FAILED),
            kind_ms: HashMap::new(),
            recent_errors: VecDeque::with_capacity(MAX_RECENT_ERRORS),
        }
    }
}

impl Metrics {
    pub fn encoder_unavailable(&self) -> bool {
        self.encoder_state == "unavailable"
    }

    pub fn record_search(&mut self, reply: &Value, wall_ms: u64) {
        let embed_ms = reply.pointer("/ms/embed").and_then(Value::as_u64).unwrap_or(0);
        let search_ms = reply.pointer("/ms/search").and_then(Value::as_u64).unwrap_or(wall_ms);
        let total_ms = if reply.get("ms").is_some() { embed_ms + search_ms } else { wall_ms };
        let meaning = reply.get("meaning").and_then(Value::as_bool).unwrap_or(false);
        let hits = reply.get("hits").and_then(Value::as_array).map_or(0, Vec::len);
        self.total_searches += 1;
        if self.searches.len() >= MAX_SEARCH_SAMPLES {
            self.searches.pop_front();
        }
        self.searches.push_back(SearchSample { embed_ms, search_ms, total_ms, wall_ms, meaning, hits });
    }

    pub fn record_search_event(&mut self, event: &Value) {
        match event["event"].as_str().unwrap_or_default() {
            "encoder" => {
                if let Some(state) = event["state"].as_str() {
                    self.encoder_state = state.to_string();
                }
                if let Some(seconds) = event["seconds"].as_f64() {
                    self.encoder_load_seconds = Some(seconds);
                }
                if let Some(source) = event["source"].as_str() {
                    self.encoder_source = Some(source.to_string());
                }
                if let Some(err) = event["error"].as_str() {
                    self.encoder_error = Some(err.to_string());
                    self.push_error("search-encoder", err);
                } else if matches!(self.encoder_state.as_str(), "ready" | "starting") {
                    self.encoder_error = None;
                }
            }
            "exit" => {
                self.encoder_state = "stopped".to_string();
                self.encoder_load_seconds = None;
                self.encoder_source = None;
                self.encoder_error = None;
            }
            _ => {}
        }
    }

    pub fn record_index_event(&mut self, event: &Value) {
        match event["event"].as_str().unwrap_or_default() {
            "reading" => {
                if let Some(path) = event["path"].as_str() {
                    let kind = event["kind"].as_str().unwrap_or("file").to_string();
                    self.current_file = Some(CurrentFile {
                        name: basename(path),
                        kind,
                        started_at: Instant::now(),
                    });
                }
            }
            "file" => {
                let prev_name = self.current_file.as_ref().map(|f| f.name.clone());
                self.current_file = None;
                let state = event["state"].as_str();
                if matches!(state, Some("failed" | "error")) {
                    self.session_failed += 1;
                    let name = event["path"]
                        .as_str()
                        .map(basename)
                        .or_else(|| event["name"].as_str().map(String::from))
                        .or(prev_name)
                        .unwrap_or_else(|| "file".to_string());
                    let kind = event["kind"].as_str().unwrap_or("file").to_string();
                    let note = event["detail"]
                        .as_str()
                        .or_else(|| event["error"].as_str())
                        .or_else(|| event["note"].as_str())
                        .unwrap_or("failed")
                        .to_string();
                    self.push_failed(name, kind, note);
                }
                let counted = !matches!(state, Some("skipped" | "failed" | "stopped" | "error"));
                if counted {
                    let now = Instant::now();
                    self.session_indexed += 1;
                    self.record_throughput_at(now);
                    if let (Some(kind), Some(seconds)) = (event["kind"].as_str(), event["seconds"].as_f64()) {
                        if seconds.is_finite() && seconds > 0.0 {
                            let ms = (seconds * 1000.0).round() as u64;
                            let queue = self.kind_ms.entry(kind.to_string()).or_default();
                            if queue.len() >= MAX_KIND_SAMPLES {
                                queue.pop_front();
                            }
                            queue.push_back(ms);
                        }
                    }
                }
            }
            // "rest" reports partial page/chunk steps of a long file; don't inflate session file counts or files/min.
            "rest" | "idle" | "exit" | "ended" => {
                self.current_file = None;
            }
            "error" => {
                self.current_file = None;
                if let Some(msg) = event["message"].as_str() {
                    self.push_error("index", msg);
                }
            }
            "stopped" => {
                self.current_file = None;
                let path = event["path"].as_str().map(basename).unwrap_or_default();
                let why = event["why"].as_str().unwrap_or("stopped");
                self.push_error("watchdog", &format!("{path}: {why}"));
            }
            _ => {}
        }
    }

    /// Clears the active reading indicator when `index-service` is stopped intentionally mid-file.
    pub fn clear_current_file(&mut self) {
        self.current_file = None;
    }

    /// Records a shell-detected error (e.g. non-zero helper crash or watchdog stop limit) in `recentErrors`.
    pub fn record_error(&mut self, source: &str, message: &str) {
        self.push_error(source, message);
    }

    pub fn record_model_event(&mut self, event: &Value) {
        match event["event"].as_str().unwrap_or_default() {
            "error" => {
                if let Some(msg) = event["message"].as_str() {
                    self.push_error("download", msg);
                }
            }
            "npu_unavailable" => {
                if let Some(reason) = event["reason"].as_str() {
                    self.push_error("npu", reason);
                }
            }
            _ => {}
        }
    }

    fn push_error(&mut self, source: &str, message: &str) {
        if self.recent_errors.len() >= MAX_RECENT_ERRORS {
            self.recent_errors.pop_front();
        }
        let clock = crate::hours::clock(crate::hours::now());
        self.recent_errors.push_back(ErrorEntry {
            source: source.to_string(),
            message: message.to_string(),
            clock,
        });
    }

    fn push_failed(&mut self, name: String, kind: String, note: String) {
        if self.recent_failed.len() >= MAX_RECENT_FAILED {
            self.recent_failed.pop_front();
        }
        let clock = crate::hours::clock(crate::hours::now());
        self.recent_failed.push_back(FailedFileEntry { name, kind, note, clock });
    }

    fn advance_throughput(&mut self, now: Instant) {
        let tick = now.saturating_duration_since(self.started_at).as_secs() / THROUGHPUT_BUCKET_SECS;
        if tick > self.throughput_head_tick {
            let delta = tick - self.throughput_head_tick;
            if delta >= THROUGHPUT_BUCKETS as u64 {
                self.throughput_buckets.fill(0);
            } else {
                for t in (self.throughput_head_tick + 1)..=tick {
                    self.throughput_buckets[(t as usize) % THROUGHPUT_BUCKETS] = 0;
                }
            }
            self.throughput_head_tick = tick;
        }
    }

    fn record_throughput_at(&mut self, now: Instant) {
        self.advance_throughput(now);
        let idx = (self.throughput_head_tick as usize) % THROUGHPUT_BUCKETS;
        self.throughput_buckets[idx] = self.throughput_buckets[idx].saturating_add(1);
        self.last_completed_at = Some(now);
    }

    fn throughput_series_at(&mut self, now: Instant) -> (f64, Vec<f64>) {
        self.advance_throughput(now);
        let mut history = Vec::with_capacity(THROUGHPUT_BUCKETS);
        let mut recent_counts = [0u32; 4];
        for offset in (0..THROUGHPUT_BUCKETS).rev() {
            let count = if self.throughput_head_tick < offset as u64 {
                0
            } else {
                let tick = self.throughput_head_tick - offset as u64;
                self.throughput_buckets[(tick as usize) % THROUGHPUT_BUCKETS]
            };
            if offset < 4 {
                recent_counts[offset] = count;
            }
            // Each bucket spans 15 s -> multiply by 4.0 to convert to files/min.
            history.push((f64::from(count) * 4.0 * 10.0).round() / 10.0);
        }

        // Report 0.0 once idle for > 60 s so stale rates don't linger for 5 minutes after indexing stops.
        let files_per_min = match self.last_completed_at {
            Some(last) if now.saturating_duration_since(last) <= ACTIVE_RATE_IDLE_TIMEOUT => {
                // Sum over the active tail within the last 60 s (1..=4 buckets, minimum 15 s span).
                let mut active_buckets = 0usize;
                let mut total = 0u32;
                for (age_idx, &c) in recent_counts.iter().enumerate() {
                    total = total.saturating_add(c);
                    if c > 0 {
                        active_buckets = age_idx + 1;
                    }
                }
                if total == 0 || active_buckets == 0 {
                    0.0
                } else {
                    let span_secs = (active_buckets as f64) * (THROUGHPUT_BUCKET_SECS as f64);
                    ((f64::from(total) * 60.0 / span_secs) * 10.0).round() / 10.0
                }
            }
            _ => 0.0,
        };
        (files_per_min, history)
    }

    pub fn snapshot(&mut self) -> Value {
        self.snapshot_at(Instant::now())
    }

    fn snapshot_at(&mut self, now: Instant) -> Value {
        let (files_per_min, throughput_history) = self.throughput_series_at(now);

        let last_search = self.searches.back().map(|s| {
            json!({
                "embedMs": s.embed_ms,
                "searchMs": s.search_ms,
                "totalMs": s.total_ms,
                "wallMs": s.wall_ms,
                "meaning": s.meaning,
                "hits": s.hits,
            })
        });
        let totals: Vec<u64> = self.searches.iter().map(|s| s.total_ms).collect();
        let walls: Vec<u64> = self.searches.iter().map(|s| s.wall_ms).collect();
        let embeds: Vec<u64> = self.searches.iter().filter(|s| s.meaning).map(|s| s.embed_ms).collect();
        let skip = self.searches.len().saturating_sub(MAX_LATENCY_HISTORY);
        let latency_history: Vec<Value> = self
            .searches
            .iter()
            .skip(skip)
            .map(|s| {
                json!({
                    "totalMs": s.total_ms,
                    "wallMs": s.wall_ms,
                    "embedMs": s.embed_ms,
                    "meaning": s.meaning,
                })
            })
            .collect();

        let mut kind_averages = serde_json::Map::new();
        for (kind, samples) in &self.kind_ms {
            if !samples.is_empty() {
                let sum: u64 = samples.iter().sum();
                kind_averages.insert(
                    kind.clone(),
                    json!({
                        "avgMs": sum / (samples.len() as u64),
                        "samples": samples.len(),
                    }),
                );
            }
        }

        let current = self.current_file.as_ref().map(|file| {
            json!({
                "name": file.name,
                "kind": file.kind,
                "elapsedSeconds": file.started_at.elapsed().as_secs(),
            })
        });

        let recent_failed: Vec<Value> = self
            .recent_failed
            .iter()
            .rev()
            .map(|f| json!({"name": f.name, "kind": f.kind, "note": f.note, "clock": f.clock}))
            .collect();

        let errors: Vec<Value> = self
            .recent_errors
            .iter()
            .rev()
            .map(|e| json!({"source": e.source, "message": e.message, "clock": e.clock}))
            .collect();

        json!({
            "uptimeSeconds": now.saturating_duration_since(self.started_at).as_secs(),
            "search": {
                "total": self.total_searches,
                "sampleCount": self.searches.len(),
                "last": last_search,
                "avgTotalMs": average(&totals),
                "p95TotalMs": percentile(&totals, 95),
                "avgWallMs": average(&walls),
                "avgEmbedMs": average(&embeds),
                "p95EmbedMs": percentile(&embeds, 95),
                "latencyHistory": latency_history,
                "encoder": {
                    "state": self.encoder_state,
                    "loadSeconds": self.encoder_load_seconds,
                    "source": self.encoder_source,
                    "error": self.encoder_error,
                },
            },
            "indexing": {
                "sessionFiles": self.session_indexed,
                "sessionFailed": self.session_failed,
                "recentFailed": recent_failed,
                "filesPerMinute": files_per_min,
                "throughputHistory": throughput_history,
                "current": current,
                "kindAverages": kind_averages,
            },
            "recentErrors": errors,
        })
    }
}

/// Synthesizes structured health check cards (`checks`) for `diagnostics_info` with actionable remediation IDs.
pub fn build_health_checks(
    status: &Value,
    doctor: &Value,
    metrics: &Value,
    has_npu: bool,
    device_pref: &str,
    active_device: Option<&str>,
) -> Vec<Value> {
    let mut checks = Vec::new();

    // 1. Model download / runtime
    let model_state = status.pointer("/model/state").and_then(Value::as_str).unwrap_or("unknown");
    let model_check = match model_state {
        "ready" => json!({
            "id": "model",
            "label": "Embedding Model",
            "status": "ok",
            "summary": "Models downloaded and verified",
        }),
        "downloading" | "checking" | "npu_setup" => json!({
            "id": "model",
            "label": "Embedding Model",
            "status": "warn",
            "summary": status["line"].as_str().unwrap_or("Model setup in progress"),
        }),
        "waiting" => json!({
            "id": "model",
            "label": "Embedding Model",
            "status": "warn",
            "summary": "Waiting for network to download model",
            "action": "retry_model",
        }),
        "failed" => json!({
            "id": "model",
            "label": "Embedding Model",
            "status": "err",
            "summary": status
                .pointer("/model/message")
                .and_then(Value::as_str)
                .map(redact_paths)
                .unwrap_or_else(|| "Model download failed".into()),
            "action": "retry_model",
        }),
        _ => json!({
            "id": "model",
            "label": "Embedding Model",
            "status": "warn",
            "summary": "Checking model status…",
        }),
    };
    checks.push(model_check);

    // 2. Search encoder
    let enc_state = metrics
        .pointer("/search/encoder/state")
        .and_then(Value::as_str)
        .unwrap_or("stopped");
    let enc_source = metrics.pointer("/search/encoder/source").and_then(Value::as_str);
    let enc_err = metrics.pointer("/search/encoder/error").and_then(Value::as_str);
    let encoder_needs_model = model_state != "ready"
        || enc_err.is_some_and(|e| {
            let lower = e.to_ascii_lowercase();
            lower.contains("not downloaded")
                || lower.contains("aren't downloaded")
                || lower.contains("missing model")
                || lower.contains("missing required")
                || lower.contains("no model")
        });
    let encoder_check = match enc_state {
        "ready" => json!({
            "id": "encoder",
            "label": "Search Encoder",
            "status": "ok",
            "summary": match enc_source {
                Some(src) => format!("Ready ({src})"),
                None => "Semantic search encoder ready".into(),
            },
        }),
        "starting" => json!({
            "id": "encoder",
            "label": "Search Encoder",
            "status": "warn",
            "summary": "Loading query encoder…",
        }),
        "unavailable" => json!({
            "id": "encoder",
            "label": "Search Encoder",
            "status": "err",
            "summary": enc_err.map(redact_paths).unwrap_or_else(|| "Semantic search encoder unavailable".into()),
            "action": if encoder_needs_model { "retry_model" } else { "restart_encoder" },
        }),
        _ => json!({
            "id": "encoder",
            "label": "Search Encoder",
            "status": "ok",
            "summary": "Idle (starts automatically on search)",
        }),
    };
    checks.push(encoder_check);

    // 3. Index health
    let doctor_err = doctor.get("error").and_then(Value::as_str);
    let failed_count = doctor.pointer("/index/failed").and_then(Value::as_u64).unwrap_or(0);
    let missing_count = status.get("missing").and_then(Value::as_array).map_or(0, Vec::len);
    let unreadable_count = status.get("unreadable").and_then(Value::as_array).map_or(0, Vec::len);
    let index_check = if let Some(err) = doctor_err {
        json!({
            "id": "index",
            "label": "Search Index",
            "status": "warn",
            "summary": format!("Diagnostic probe failed: {}", redact_paths(err)),
            "action": "open_logs",
        })
    } else if status["activity"] == "failed" {
        json!({
            "id": "index",
            "label": "Search Index",
            "status": "err",
            "summary": status["lastError"].as_str().map(redact_paths).unwrap_or_else(|| "Indexing stopped".into()),
            "action": "open_logs",
        })
    } else if failed_count > 0 {
        json!({
            "id": "index",
            "label": "Search Index",
            "status": "warn",
            "summary": format!("{failed_count} {} couldn't be read", if failed_count == 1 { "file" } else { "files" }),
            "action": "retry_failed",
        })
    } else if missing_count > 0 || unreadable_count > 0 {
        let total_bad = missing_count + unreadable_count;
        json!({
            "id": "index",
            "label": "Search Index",
            "status": "warn",
            "summary": format!("{total_bad} watched {} unavailable or unreadable", if total_bad == 1 { "folder is" } else { "folders are" }),
        })
    } else {
        let searchable = doctor
            .pointer("/index/searchable")
            .and_then(Value::as_u64)
            .or_else(|| status["searchable"].as_u64())
            .unwrap_or(0);
        let files = doctor
            .pointer("/index/files")
            .and_then(Value::as_u64)
            .or_else(|| status["files"].as_u64())
            .unwrap_or(0);
        json!({
            "id": "index",
            "label": "Search Index",
            "status": "ok",
            "summary": format!("{searchable} of {files} files searchable"),
        })
    };
    checks.push(index_check);

    // 4. Hardware & benchmark
    let has_bench = doctor
        .pointer("/performance/benchmark")
        .and_then(Value::as_object)
        .is_some_and(|b| b.contains_key("npu") || b.contains_key("gpu") || b.contains_key("cpu"));
    let npu_probe_avail = doctor.pointer("/npu/probe/available").and_then(Value::as_bool);
    let npu_probe_err = doctor.pointer("/npu/probe/error").and_then(Value::as_str);
    let hardware_check = if has_npu && device_pref == "npu" && npu_probe_avail == Some(false) {
        json!({
            "id": "hardware",
            "label": "Compute Hardware",
            "status": "err",
            "summary": npu_probe_err.map(redact_paths).unwrap_or_else(|| "Intel NPU runtime unavailable".into()),
            "action": "retry_model",
        })
    } else if !has_bench {
        json!({
            "id": "hardware",
            "label": "Compute Hardware",
            "status": "warn",
            "summary": "Hardware benchmark hasn't completed yet",
            "action": "rerun_speed",
        })
    } else {
        let dev = active_device
            .or_else(|| doctor.get("active_device").and_then(Value::as_str))
            .unwrap_or("auto");
        json!({
            "id": "hardware",
            "label": "Compute Hardware",
            "status": "ok",
            "summary": format!("Active device: {dev} (preference: {device_pref})"),
        })
    };
    checks.push(hardware_check);

    // 5. Global shortcut conflict (only when present)
    if let Some(hotkey_err) = status.get("hotkeyError").and_then(Value::as_str).filter(|s| !s.is_empty()) {
        checks.push(json!({
            "id": "shortcut",
            "label": "Keyboard Shortcut",
            "status": "warn",
            "summary": hotkey_err,
        }));
    }

    // 6. Recent session errors
    let recent_err_count = metrics
        .get("recentErrors")
        .and_then(Value::as_array)
        .map_or(0, Vec::len);
    if recent_err_count > 0 {
        checks.push(json!({
            "id": "errors",
            "label": "Session Logs",
            "status": "warn",
            "summary": format!("{recent_err_count} recent {} recorded this session", if recent_err_count == 1 { "error" } else { "errors" }),
            "action": "open_logs",
        }));
    } else {
        checks.push(json!({
            "id": "errors",
            "label": "Session Logs",
            "status": "ok",
            "summary": "No errors recorded this session",
        }));
    }

    checks
}

pub fn average(values: &[u64]) -> Option<u64> {
    if values.is_empty() {
        return None;
    }
    let sum: u128 = values.iter().map(|&v| u128::from(v)).sum();
    Some((sum / (values.len() as u128)) as u64)
}

pub fn percentile(values: &[u64], pct: usize) -> Option<u64> {
    if values.is_empty() {
        return None;
    }
    let mut sorted = values.to_vec();
    sorted.sort_unstable();
    let idx = ((sorted.len() * pct).saturating_add(99) / 100).saturating_sub(1).min(sorted.len() - 1);
    Some(sorted[idx])
}

pub fn basename(path: &str) -> String {
    path.rsplit(['/', '\\']).find(|part| !part.is_empty()).unwrap_or(path).to_string()
}

/// Redacts the local user's home directory path (e.g. `C:\Users\alice`, `C:\\Users\\alice`, or `/home/alice`) to `~`
/// so diagnostic reports and copied logs are safe to paste into GitHub issues or chat.
pub fn redact_paths(text: &str) -> String {
    let home = std::env::var("USERPROFILE")
        .ok()
        .filter(|v| !v.is_empty())
        .or_else(|| std::env::var("HOME").ok().filter(|v| !v.is_empty()));
    match home {
        Some(home) => redact_home(text, &home, cfg!(windows)),
        None => text.to_string(),
    }
}

fn redact_home(text: &str, home: &str, case_insensitive: bool) -> String {
    let normalized = home.trim_end_matches(['/', '\\']);
    if normalized.len() <= 2 {
        return text.to_string();
    }
    // Redact JSON-escaped backslash paths (e.g. `C:\\Users\\Alice`) BEFORE single-backslash paths so the entire
    // escaped sequence collapses cleanly to `~`.
    let mut out = if normalized.contains('\\') {
        let json_escaped = normalized.replace('\\', r"\\");
        replace_home_variant(text, &json_escaped, case_insensitive)
    } else {
        text.to_string()
    };
    out = replace_home_variant(&out, normalized, case_insensitive);
    let alt = if normalized.contains('\\') {
        normalized.replace('\\', "/")
    } else {
        normalized.replace('/', "\\")
    };
    if !normalized.contains('\\') && alt.contains('\\') {
        let json_alt = alt.replace('\\', r"\\");
        out = replace_home_variant(&out, &json_alt, case_insensitive);
    }
    replace_home_variant(&out, &alt, case_insensitive)
}

fn replace_home_variant(text: &str, needle: &str, case_insensitive: bool) -> String {
    if needle.is_empty() || needle.len() > text.len() {
        return text.to_string();
    }
    let mut out = String::with_capacity(text.len());
    let mut i = 0;
    let len = text.len();
    let nlen = needle.len();
    while i < len {
        if i + nlen <= len && text.is_char_boundary(i) && text.is_char_boundary(i + nlen) {
            let slice = &text[i..i + nlen];
            let matched = if case_insensitive {
                slice.eq_ignore_ascii_case(needle)
            } else {
                slice == needle
            };
            if matched {
                let after = text[i + nlen..].chars().next();
                let boundary_ok = after.map_or(true, |c| !c.is_alphanumeric() && c != '_' && c != '-');
                if boundary_ok {
                    out.push('~');
                    i += nlen;
                    continue;
                }
            }
        }
        let ch = text[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

/// Formats a complete, paste-ready Markdown diagnostics & performance report from `diagnostics_info`.
#[cfg_attr(not(test), allow(dead_code))]
pub fn format_markdown_report(snapshot: &Value) -> String {
    format_markdown_report_with_options(snapshot, true)
}

/// Formats a Markdown diagnostics report, optionally omitting log file tails.
pub fn format_markdown_report_with_options(snapshot: &Value, include_logs: bool) -> String {
    let mut out = String::from("## DigUp Diagnostics Report\n\n");
    let version = snapshot["version"].as_str().unwrap_or("unknown");
    let platform = snapshot.pointer("/doctor/platform").and_then(Value::as_str).unwrap_or("unknown");
    let active = snapshot["activeDevice"]
        .as_str()
        .or_else(|| snapshot.pointer("/doctor/active_device").and_then(Value::as_str))
        .unwrap_or("auto");
    let pref = snapshot["devicePreference"]
        .as_str()
        .or_else(|| snapshot["device_preference"].as_str())
        .unwrap_or("auto");
    let line = snapshot.pointer("/status/line").and_then(Value::as_str).unwrap_or("");
    out.push_str(&format!("- **Version:** DigUp {version} ({platform})\n"));
    out.push_str(&format!("- **Device:** `{active}` (preference: `{pref}`)\n"));
    out.push_str(&format!("- **Status:** {line}\n"));
    if let Some(err) = snapshot.pointer("/doctor/error").and_then(Value::as_str) {
        out.push_str(&format!("- **Doctor Error:** `{}`\n", redact_paths(err)));
    }
    if let Some(err) = snapshot.pointer("/status/lastError").and_then(Value::as_str) {
        out.push_str(&format!("- **Last Error:** `{}`\n", redact_paths(err)));
    }
    if let Some(cur) = snapshot.pointer("/metrics/indexing/current").filter(|v| v.is_object()) {
        let name = cur["name"].as_str().unwrap_or("?");
        let kind = cur["kind"].as_str().unwrap_or("file");
        let secs = cur["elapsedSeconds"].as_u64().unwrap_or(0);
        out.push_str(&format!("- **Currently Reading:** `{name}` ({kind}, {secs} s)\n"));
    }

    if let Some(npu) = snapshot.pointer("/doctor/npu").filter(|v| v.is_object()) {
        out.push_str("\n### Intel NPU & Runtime\n");
        let detected = npu["detected"].as_bool().unwrap_or(false);
        let name = npu["name"].as_str().unwrap_or("not detected");
        out.push_str(&format!("- **Detected:** {detected} ({name})\n"));
        if let Some(probe) = npu.get("probe").filter(|v| v.is_object()) {
            let avail = probe["available"].as_bool().unwrap_or(false);
            let arch = probe["npu_arch"].as_str().unwrap_or("?");
            let ov = probe["openvino_version"].as_str().unwrap_or("?");
            let err = probe["error"].as_str().unwrap_or("");
            out.push_str(&format!("- **OpenVINO Probe:** available={avail}, arch={arch}, OpenVINO={ov}"));
            if !err.is_empty() {
                out.push_str(&format!(", error=`{}`", redact_paths(err)));
            }
            out.push('\n');
        }
        let cached = npu["cached_stages"].as_array().map_or(0, Vec::len);
        let expected = npu["expected_stages_count"].as_u64().unwrap_or(8);
        let cache_mb = npu["cache_bytes"].as_f64().unwrap_or(0.0) / 1_000_000.0;
        out.push_str(&format!("- **NPU Blob Cache:** {cached}/{expected} stages cached ({cache_mb:.1} MB)\n"));
    }

    if let Some(idx) = snapshot.pointer("/doctor/index").filter(|v| v.is_object()) {
        out.push_str("\n### Index\n");
        let searchable = idx["searchable"].as_u64().unwrap_or(0);
        let files = idx["files"].as_u64().unwrap_or(0);
        let pending = idx["pending"].as_u64().unwrap_or(0);
        let failed = idx["failed"].as_u64().unwrap_or(0);
        let vectors = idx["vectors"].as_u64().unwrap_or(0);
        let db_mb = idx["bytes"].as_f64().unwrap_or(0.0) / 1_000_000.0;
        out.push_str(&format!(
            "- **Files:** {searchable}/{files} searchable · {pending} pending · {failed} failed · {vectors} vectors ({db_mb:.1} MB)\n"
        ));
        if let Some(src) = idx["vector_source"].as_str().filter(|s| !s.is_empty()) {
            out.push_str(&format!("- **Vector Source:** `{src}`\n"));
        }
        if let Some(failed_files) = idx["failed_files"].as_array().filter(|a| !a.is_empty()) {
            out.push_str("- **Failed Files:**\n");
            for item in failed_files.iter().take(5) {
                let name = item["name"].as_str().unwrap_or("?");
                let kind = item["kind"].as_str().unwrap_or("?");
                let detail = redact_paths(item["detail"].as_str().unwrap_or(""));
                out.push_str(&format!("  - `[{kind}] {name}`: {detail}\n"));
            }
        }
    }

    out.push_str("\n### Performance Metrics\n");
    if let Some(s) = snapshot.pointer("/metrics/search") {
        let total = s["total"].as_u64().unwrap_or(0);
        let enc = s.pointer("/encoder/state").and_then(Value::as_str).unwrap_or("stopped");
        let avg = s["avgTotalMs"].as_u64().map(|v| format!("{v} ms")).unwrap_or_else(|| "—".into());
        let p95 = s["p95TotalMs"].as_u64().map(|v| format!("{v} ms")).unwrap_or_else(|| "—".into());
        out.push_str(&format!("- **Search:** {total} queries · avg {avg} · p95 {p95} · encoder `{enc}`\n"));
    }
    if let Some(i) = snapshot.pointer("/metrics/indexing") {
        let fpm = i["filesPerMinute"].as_f64().unwrap_or(0.0);
        let session = i["sessionFiles"].as_u64().unwrap_or(0);
        out.push_str(&format!("- **Indexing:** {session} files this session · {fpm:.1} files/min\n"));
    }
    if let Some(bench) = snapshot.pointer("/doctor/performance/benchmark").filter(|v| v.is_object()) {
        out.push_str("- **Hardware Benchmark:**\n");
        for dev in ["npu", "gpu", "cpu"] {
            if let Some(d) = bench.get(dev).filter(|v| v.is_object()) {
                out.push_str(&format!(
                    "  - `{dev}`: text {} ms · pic {} ms · frame {} ms · audio {} ms · load {} s\n",
                    d["text_ms"].as_u64().unwrap_or(0),
                    d["picture_ms"].as_u64().unwrap_or(0),
                    d["frame_ms"].as_u64().unwrap_or(0),
                    d["sound_ms"].as_u64().unwrap_or(0),
                    d["load_s"].as_f64().unwrap_or(0.0),
                ));
            }
        }
        if let Some(cos) = bench["npu_agreement"].as_f64() {
            out.push_str(&format!("  - NPU vs CPU cosine agreement: `{cos:.4}`\n"));
        }
    }

    if let Some(errors) = snapshot.pointer("/metrics/recentErrors").and_then(Value::as_array).filter(|a| !a.is_empty()) {
        out.push_str("\n### Recent Errors\n");
        for err in errors.iter().take(8) {
            let clock = err["clock"].as_str().unwrap_or("--:--");
            let src = err["source"].as_str().unwrap_or("app");
            let msg = redact_paths(err["message"].as_str().unwrap_or(""));
            out.push_str(&format!("- `[{clock}] {src}`: {msg}\n"));
        }
    }

    if include_logs {
        let logs = snapshot
            .pointer("/doctor/logs")
            .and_then(Value::as_object)
            .or_else(|| snapshot.pointer("/logs").and_then(Value::as_object));
        if let Some(logs) = logs {
            for name in ["worker.log", "worker-query.log", "index.log", "search.log", "speed.log", "model.log"] {
                if let Some(tail) = logs.get(name).and_then(|l| l.get("tail")).and_then(Value::as_array) {
                    if !tail.is_empty() {
                        out.push_str(&format!("\n### {name} (last {} lines)\n```text\n", tail.len().min(12)));
                        for line in tail.iter().rev().take(12).collect::<Vec<_>>().into_iter().rev() {
                            if let Some(s) = line.as_str() {
                                out.push_str(&redact_paths(s));
                                out.push('\n');
                            }
                        }
                        out.push_str("```\n");
                    }
                }
            }
        }
    }

    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn search_percentiles_averages_wall_ms_and_latency_history() {
        let mut metrics = Metrics::default();
        for i in 1..=35u64 {
            metrics.record_search(
                &json!({"ms": {"embed": i, "search": i * 2}, "meaning": i % 2 == 0, "hits": [{}]}),
                i * 3 + 5,
            );
        }
        let snap = metrics.snapshot();
        assert_eq!(snap["search"]["total"], 35);
        assert_eq!(snap["search"]["sampleCount"], 35);
        assert!(snap["search"]["avgWallMs"].as_u64().unwrap() > snap["search"]["avgTotalMs"].as_u64().unwrap());
        let hist = snap["search"]["latencyHistory"].as_array().unwrap();
        assert_eq!(hist.len(), MAX_LATENCY_HISTORY);
        assert_eq!(hist.first().unwrap()["totalMs"], 18); // i=6 -> 6 + 12
        assert_eq!(hist.last().unwrap()["totalMs"], 105); // i=35 -> 35 + 70
        assert_eq!(hist.last().unwrap()["wallMs"], 110);
        assert_eq!(hist.last().unwrap()["embedMs"], 35);
        assert_eq!(hist.last().unwrap()["meaning"], false);
    }

    #[test]
    fn indexing_reading_failed_and_error_tracking() {
        let mut metrics = Metrics::default();
        metrics.record_index_event(&json!({"event": "reading", "path": "C:\\Users\\demo\\Videos\\clip.mp4", "kind": "video"}));
        let during = metrics.snapshot();
        assert_eq!(during["indexing"]["current"]["name"], "clip.mp4");
        assert_eq!(during["indexing"]["current"]["kind"], "video");

        metrics.record_index_event(&json!({"event": "file", "kind": "video", "seconds": 2.5}));
        let after = metrics.snapshot();
        assert!(after["indexing"]["current"].is_null());
        assert_eq!(after["indexing"]["sessionFiles"], 1);
        assert_eq!(after["indexing"]["kindAverages"]["video"]["avgMs"], 2500);
        assert_eq!(after["indexing"]["throughputHistory"].as_array().unwrap().len(), THROUGHPUT_BUCKETS);

        metrics.record_index_event(&json!({
            "event": "file", "state": "failed", "path": "/docs/corrupt.pdf", "kind": "pdf", "detail": "password protected"
        }));
        let failed_snap = metrics.snapshot();
        assert_eq!(failed_snap["indexing"]["sessionFailed"], 1);
        let recent_failed = failed_snap["indexing"]["recentFailed"].as_array().unwrap();
        assert_eq!(recent_failed.len(), 1);
        assert_eq!(recent_failed[0]["name"], "corrupt.pdf");
        assert_eq!(recent_failed[0]["note"], "password protected");

        metrics.record_index_event(&json!({"event": "error", "message": "worker died", "fatal": true}));
        let errs = metrics.snapshot()["recentErrors"].as_array().unwrap().clone();
        assert_eq!(errs.len(), 1);
        assert_eq!(errs[0]["message"], "worker died");
    }

    #[test]
    fn throughput_ring_buffer_buckets_and_decays_when_idle() {
        let mut metrics = Metrics::default();
        let t0 = metrics.started_at;
        metrics.record_throughput_at(t0 + Duration::from_secs(2));
        metrics.record_throughput_at(t0 + Duration::from_secs(3));
        metrics.record_throughput_at(t0 + Duration::from_secs(16));

        let snap1 = metrics.snapshot_at(t0 + Duration::from_secs(20));
        let hist = snap1["indexing"]["throughputHistory"].as_array().unwrap();
        assert_eq!(hist.len(), THROUGHPUT_BUCKETS);
        assert_eq!(hist[THROUGHPUT_BUCKETS - 2], 8.0); // 2 files in 15s = 8.0/min
        assert_eq!(hist[THROUGHPUT_BUCKETS - 1], 4.0); // 1 file in 15s = 4.0/min
        assert_eq!(snap1["indexing"]["filesPerMinute"], 6.0); // 3 files over 30s

        // After > 60 s idle, filesPerMinute decays to 0.0 instead of reporting stale rate for 5 minutes.
        let snap2 = metrics.snapshot_at(t0 + Duration::from_secs(90));
        assert_eq!(snap2["indexing"]["filesPerMinute"], 0.0);
    }

    #[test]
    fn rest_and_failed_files_do_not_inflate_session_indexed() {
        let mut metrics = Metrics::default();
        metrics.record_index_event(&json!({"event": "reading", "path": "/docs/big.pdf", "kind": "pdf"}));
        metrics.record_index_event(&json!({"event": "rest", "done": 20, "total": 100, "files": 1, "kind": "pdf", "seconds": 1.2}));
        let snap = metrics.snapshot();
        assert!(snap["indexing"]["current"].is_null());
        assert_eq!(snap["indexing"]["sessionFiles"], 0);
        assert_eq!(snap["indexing"]["filesPerMinute"], 0.0);

        metrics.record_index_event(&json!({"event": "file", "state": "failed", "kind": "pdf", "seconds": 0.5}));
        metrics.record_index_event(&json!({"event": "file", "state": "skipped", "kind": "pdf", "seconds": 0.1}));
        assert_eq!(metrics.snapshot()["indexing"]["sessionFiles"], 0);
        assert_eq!(metrics.snapshot()["indexing"]["sessionFailed"], 1);

        metrics.record_index_event(&json!({"event": "file", "state": "done", "kind": "pdf", "seconds": 0.8}));
        assert_eq!(metrics.snapshot()["indexing"]["sessionFiles"], 1);
    }

    #[test]
    fn search_exit_clears_stale_encoder_error_and_metadata() {
        let mut metrics = Metrics::default();
        metrics.record_search_event(&json!({
            "event": "encoder",
            "state": "unavailable",
            "seconds": 1.5,
            "source": "llama-cpu",
            "error": "missing model"
        }));
        assert!(metrics.encoder_unavailable());
        let before = metrics.snapshot();
        assert_eq!(before["search"]["encoder"]["error"], "missing model");
        assert_eq!(before["search"]["encoder"]["source"], "llama-cpu");

        metrics.record_search_event(&json!({"event": "exit"}));
        assert!(!metrics.encoder_unavailable());
        let after = metrics.snapshot();
        assert_eq!(after["search"]["encoder"]["state"], "stopped");
        assert!(after["search"]["encoder"]["error"].is_null());
        assert!(after["search"]["encoder"]["loadSeconds"].is_null());
        assert!(after["search"]["encoder"]["source"].is_null());
    }

    #[test]
    fn redact_home_handles_windows_unix_and_json_escaped_paths() {
        assert_eq!(
            redact_home(r"failed to open c:\users\Alice\Docs\a.pdf", r"C:\Users\Alice", true),
            r"failed to open ~\Docs\a.pdf"
        );
        assert_eq!(
            redact_home("path c:/users/alice/Docs/a.pdf", r"C:\Users\Alice\", true),
            "path ~/Docs/a.pdf"
        );
        // JSON-escaped Windows backslashes (`C:\\Users\\Alice\\Docs\\a.pdf`).
        assert_eq!(
            redact_home(r#"{"path":"C:\\Users\\Alice\\Docs\\a.pdf"}"#, r"C:\Users\Alice", true),
            r#"{"path":"~\\Docs\\a.pdf"}"#
        );
        // Does not partially redact a longer sibling username.
        assert_eq!(
            redact_home("/home/alice/Docs/a.pdf", "/home/al", false),
            "/home/alice/Docs/a.pdf"
        );
        // UTF-8 safe around multi-byte characters.
        assert_eq!(
            redact_home("café /home/alice/résumé.pdf", "/home/alice", false),
            "café ~/résumé.pdf"
        );
    }

    #[test]
    fn health_checks_surface_actionable_remediations() {
        let status = json!({
            "activity": "idle",
            "line": "100 files indexed",
            "files": 100,
            "searchable": 98,
            "missing": [],
            "unreadable": [],
            "hotkeyError": "The shortcut Ctrl+Shift+Space is taken",
            "model": {"state": "failed", "message": "network timeout"}
        });
        let doctor = json!({
            "index": {"files": 100, "searchable": 98, "failed": 2},
            "performance": {}
        });
        let metrics = json!({
            "search": {"encoder": {"state": "unavailable", "error": "missing model"}},
            "recentErrors": [{"source": "index", "message": "err", "clock": "12:00"}]
        });
        let checks = build_health_checks(&status, &doctor, &metrics, false, "auto", None);
        let find = |id: &str| checks.iter().find(|c| c["id"] == id).unwrap().clone();
        assert_eq!(find("model")["status"], "err");
        assert_eq!(find("model")["action"], "retry_model");
        assert_eq!(find("encoder")["status"], "err");
        assert_eq!(find("encoder")["action"], "retry_model");
        assert_eq!(find("index")["status"], "warn");
        assert_eq!(find("index")["action"], "retry_failed");
        assert_eq!(find("hardware")["status"], "warn");
        assert_eq!(find("hardware")["action"], "rerun_speed");
        assert_eq!(find("shortcut")["status"], "warn");
        assert_eq!(find("errors")["action"], "open_logs");

        // When models are ready and the encoder failed at runtime, suggest restarting the encoder (not re-downloading models).
        let ready_status = json!({
            "activity": "idle",
            "model": {"state": "ready"}
        });
        let crash_metrics = json!({
            "search": {"encoder": {"state": "unavailable", "error": "worker stopped: exited (status 1)"}},
            "recentErrors": []
        });
        let crash_checks = build_health_checks(&ready_status, &doctor, &crash_metrics, false, "auto", None);
        let enc = crash_checks.iter().find(|c| c["id"] == "encoder").unwrap();
        assert_eq!(enc["status"], "err");
        assert_eq!(enc["action"], "restart_encoder");
    }

    #[test]
    fn markdown_report_includes_key_sections_and_respects_include_logs() {
        let snap = json!({
            "version": "0.8.0",
            "activeDevice": null,
            "devicePreference": "auto",
            "status": {"line": "3,855 files indexed", "lastError": null},
            "metrics": {
                "search": {"total": 4, "avgTotalMs": 32, "p95TotalMs": 45, "encoder": {"state": "ready"}},
                "indexing": {"sessionFiles": 12, "filesPerMinute": 48.0, "current": null},
                "recentErrors": []
            },
            "logs": {
                "index.log": {"tail": ["sample log line"]}
            },
            "doctor": {
                "platform": "windows-x64",
                "active_device": "npu",
                "npu": {"detected": true, "name": "Intel NPU", "cached_stages": ["text_q32"], "expected_stages_count": 8, "cache_bytes": 12000000},
                "index": {"searchable": 100, "files": 100, "pending": 0, "failed": 0, "vectors": 500, "bytes": 5000000},
                "performance": {
                    "benchmark": {
                        "npu": {"text_ms": 31, "picture_ms": 732, "frame_ms": 399, "sound_ms": 267, "load_s": 2.1},
                        "npu_agreement": 0.992
                    }
                }
            }
        });
        let with_logs = format_markdown_report(&snap);
        assert!(with_logs.contains("DigUp Diagnostics Report"));
        assert!(with_logs.contains("Device:** `npu`"));
        assert!(with_logs.contains("1/8 stages cached"));
        assert!(with_logs.contains("text 31 ms"));
        assert!(with_logs.contains("avg 32 ms"));
        assert!(with_logs.contains("sample log line"));

        let without_logs = format_markdown_report_with_options(&snap, false);
        assert!(without_logs.contains("DigUp Diagnostics Report"));
        assert!(!without_logs.contains("sample log line"));
    }
}
