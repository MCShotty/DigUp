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
    embed_ms: Option<u64>,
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
    count: u64,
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
        let embed_ms = reply.pointer("/ms/embed").and_then(Value::as_u64);
        let raw_search_ms = reply.pointer("/ms/search").and_then(Value::as_u64);
        let search_ms = raw_search_ms.unwrap_or(wall_ms);
        let total_ms = match (embed_ms, raw_search_ms) {
            (Some(embed), Some(search)) => embed.saturating_add(search),
            (Some(embed), None) => wall_ms.max(embed),
            (None, Some(search)) => search,
            (None, None) => wall_ms,
        };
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
        let clock = crate::hours::clock(crate::hours::now());
        if let Some(pos) = self
            .recent_errors
            .iter()
            .position(|entry| entry.source == source && entry.message == message)
        {
            if let Some(mut existing) = self.recent_errors.remove(pos) {
                existing.count = existing.count.saturating_add(1);
                existing.clock = clock;
                self.recent_errors.push_back(existing);
                return;
            }
        }
        if self.recent_errors.len() >= MAX_RECENT_ERRORS {
            self.recent_errors.pop_front();
        }
        self.recent_errors.push_back(ErrorEntry {
            source: source.to_string(),
            message: message.to_string(),
            clock,
            count: 1,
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
                "embedMs": s.embed_ms.unwrap_or(0),
                "searchMs": s.search_ms,
                "totalMs": s.total_ms,
                "wallMs": s.wall_ms,
                "meaning": s.meaning,
                "hits": s.hits,
            })
        });
        let totals: Vec<u64> = self.searches.iter().map(|s| s.total_ms).collect();
        let walls: Vec<u64> = self.searches.iter().map(|s| s.wall_ms).collect();
        let embeds: Vec<u64> = self
            .searches
            .iter()
            .filter(|s| s.meaning)
            .filter_map(|s| s.embed_ms)
            .collect();
        let skip = self.searches.len().saturating_sub(MAX_LATENCY_HISTORY);
        let latency_history: Vec<Value> = self
            .searches
            .iter()
            .skip(skip)
            .map(|s| {
                json!({
                    "totalMs": s.total_ms,
                    "wallMs": s.wall_ms,
                    "embedMs": s.embed_ms.unwrap_or(0),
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
            .map(|e| json!({"source": e.source, "message": e.message, "clock": e.clock, "count": e.count}))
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
#[allow(clippy::too_many_arguments)]
pub fn build_health_checks(
    status: &Value,
    doctor: &Value,
    metrics: &Value,
    has_npu: bool,
    has_intel_gpu: bool,
    speed_checking: bool,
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
        "downloading" | "checking" | "npu_setup" | "openvino_setup" => json!({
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
    let main_failed = doctor.pointer("/index/failed").and_then(Value::as_u64).unwrap_or(0);
    let code_failed = doctor.pointer("/code_index/failed").and_then(Value::as_u64).unwrap_or(0);
    let failed_count = main_failed.saturating_add(code_failed);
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
        .is_some_and(|b| {
            b.contains_key("npu")
                || b.contains_key("intel_gpu")
                || b.contains_key("gpu")
                || b.contains_key("cpu")
        });
    let npu_probe_avail = doctor
        .pointer("/npu/probe/npu_available")
        .and_then(Value::as_bool)
        .or_else(|| doctor.pointer("/npu/probe/available").and_then(Value::as_bool));
    let npu_access_err = doctor
        .pointer("/npu/access_error")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty());
    let npu_probe_err = doctor
        .pointer("/npu/probe/error")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .or(npu_access_err);
    let igpu_probe_avail = doctor
        .pointer("/intel_gpu/probe/gpu_available")
        .and_then(Value::as_bool)
        .or_else(|| doctor.pointer("/intel_gpu/probe/available").and_then(Value::as_bool))
        .or_else(|| doctor.pointer("/npu/probe/gpu_available").and_then(Value::as_bool));
    let igpu_access_err = doctor
        .pointer("/intel_gpu/access_error")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty());
    let igpu_probe_err = doctor
        .pointer("/intel_gpu/probe/gpu_error")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .or_else(|| {
            doctor
                .pointer("/intel_gpu/probe/error")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
        })
        .or_else(|| {
            doctor
                .pointer("/npu/probe/gpu_error")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
        })
        .or(igpu_access_err);
    let hardware_check = if doctor_err.is_some() {
        json!({
            "id": "hardware",
            "label": "Compute Hardware",
            "status": "warn",
            "summary": "Hardware benchmark status unavailable while diagnostic probe failed",
        })
    } else if speed_checking {
        json!({
            "id": "hardware",
            "label": "Compute Hardware",
            "status": "warn",
            "summary": "Hardware benchmark is currently running…",
        })
    } else if device_pref == "npu" && (npu_probe_avail == Some(false) || (!has_npu && npu_probe_avail != Some(true))) {
        json!({
            "id": "hardware",
            "label": "Compute Hardware",
            "status": "err",
            "summary": npu_probe_err.map(redact_paths).unwrap_or_else(|| "Intel NPU runtime unavailable".into()),
            "action": "retry_model",
        })
    } else if device_pref == "intel-gpu" && (igpu_probe_avail == Some(false) || (!has_intel_gpu && igpu_probe_avail != Some(true))) {
        json!({
            "id": "hardware",
            "label": "Compute Hardware",
            "status": "err",
            "summary": igpu_probe_err.map(redact_paths).unwrap_or_else(|| "Intel GPU OpenVINO runtime unavailable".into()),
            "action": "retry_model",
        })
    } else if npu_access_err.is_some() || igpu_access_err.is_some() {
        let mut errs = Vec::new();
        if let Some(access_err) = npu_access_err {
            errs.push(redact_paths(access_err));
        }
        if let Some(access_err) = igpu_access_err {
            errs.push(redact_paths(access_err));
        }
        json!({
            "id": "hardware",
            "label": "Compute Hardware",
            "status": "warn",
            "summary": errs.join("; "),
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

fn current_home_dir() -> Option<String> {
    std::env::var("USERPROFILE")
        .ok()
        .filter(|v| !v.is_empty())
        .or_else(|| std::env::var("HOME").ok().filter(|v| !v.is_empty()))
}

/// Redacts the local user's home directory path (e.g. `C:\Users\alice`, `C:\\Users\\alice`, `\/home\/alice`, or
/// `/home/alice`) to `~` so diagnostic reports and copied logs are safe to paste into GitHub issues or chat.
pub fn redact_paths(text: &str) -> String {
    match current_home_dir() {
        Some(home) => redact_home(text, &home, cfg!(windows)),
        None => text.to_string(),
    }
}

/// Recursively redacts all string values AND object keys inside a JSON `Value` before serialization so double-escaped
/// JSON paths never leak PII when exporting `.json` diagnostics.
pub fn redact_value(value: &mut Value) {
    if let Some(home) = current_home_dir() {
        redact_value_with_home(value, &home, cfg!(windows));
    }
}

fn redact_value_with_home(value: &mut Value, home: &str, case_insensitive: bool) {
    match value {
        Value::String(s) => {
            *s = redact_home(s, home, case_insensitive);
        }
        Value::Array(items) => {
            for item in items {
                redact_value_with_home(item, home, case_insensitive);
            }
        }
        Value::Object(map) => {
            let entries = std::mem::take(map);
            for (k, mut v) in entries {
                let redacted_key = redact_home(&k, home, case_insensitive);
                redact_value_with_home(&mut v, home, case_insensitive);
                map.insert(redacted_key, v);
            }
        }
        _ => {}
    }
}

fn redact_home(text: &str, home: &str, case_insensitive: bool) -> String {
    let normalized = home.trim_end_matches(['/', '\\']);
    if normalized.len() <= 2 {
        return text.to_string();
    }
    let bwd = normalized.replace('/', "\\");
    let fwd = normalized.replace('\\', "/");

    // Try longest / most-escaped sequences first so `\\\\`, `\\`, and `\/` collapse cleanly to `~`.
    let mut out = text.to_string();
    if bwd.contains('\\') {
        let double_json = bwd.replace('\\', r"\\\\");
        out = replace_home_variant(&out, &double_json, case_insensitive);
        let json_bwd = bwd.replace('\\', r"\\");
        out = replace_home_variant(&out, &json_bwd, case_insensitive);
    }
    if fwd.contains('/') {
        let json_fwd = fwd.replace('/', r"\/");
        out = replace_home_variant(&out, &json_fwd, case_insensitive);
    }
    out = replace_home_variant(&out, normalized, case_insensitive);
    let alt = if normalized.contains('\\') { &fwd } else { &bwd };
    if alt != normalized {
        out = replace_home_variant(&out, alt, case_insensitive);
    }
    out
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
    let backend = snapshot["activeBackend"]
        .as_str()
        .or_else(|| snapshot["active_backend"].as_str());
    let pref = snapshot["devicePreference"]
        .as_str()
        .or_else(|| snapshot["device_preference"].as_str())
        .unwrap_or("auto");
    let line = snapshot.pointer("/status/line").and_then(Value::as_str).unwrap_or("");
    out.push_str(&format!("- **Version:** DigUp {version} ({platform})\n"));
    if let Some(backend) = backend {
        out.push_str(&format!("- **Device:** `{active}` (backend: `{backend}`, preference: `{pref}`)\n"));
    } else {
        out.push_str(&format!("- **Device:** `{active}` (preference: `{pref}`)\n"));
    }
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
            let avail = probe["npu_available"]
                .as_bool()
                .or_else(|| probe["available"].as_bool())
                .unwrap_or(false);
            let arch = probe["npu_arch"].as_str().filter(|s| !s.is_empty()).unwrap_or("?");
            let ov = probe["openvino_version"].as_str().filter(|s| !s.is_empty()).unwrap_or("?");
            let err = probe["error"].as_str().filter(|s| !s.is_empty()).unwrap_or("");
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

    if let Some(igpu) = snapshot.pointer("/doctor/intel_gpu").filter(|v| v.is_object()) {
        out.push_str("\n### Intel GPU (OpenVINO)\n");
        let detected = igpu["detected"].as_bool().unwrap_or(false);
        let name = igpu["name"].as_str().unwrap_or("not detected");
        out.push_str(&format!("- **Detected:** {detected} ({name})\n"));
        if let Some(pci) = igpu["pci_id"].as_str().filter(|s| !s.is_empty()) {
            out.push_str(&format!("- **PCI ID:** `{pci}`\n"));
        }
        if let Some(err) = igpu["access_error"].as_str().filter(|s| !s.is_empty()) {
            out.push_str(&format!("- **Access Error:** `{}`\n", redact_paths(err)));
        }
        if let Some(probe) = igpu.get("probe").filter(|v| v.is_object()) {
            let avail = probe["gpu_available"]
                .as_bool()
                .or_else(|| probe["available"].as_bool())
                .unwrap_or(false);
            let dev = probe["gpu_device"]
                .as_str()
                .filter(|s| !s.is_empty())
                .or_else(|| probe["device"].as_str().filter(|s| !s.is_empty()))
                .unwrap_or("?");
            let arch = probe["gpu_arch"].as_str().filter(|s| !s.is_empty()).unwrap_or("?");
            let ov = probe["openvino_version"].as_str().filter(|s| !s.is_empty()).unwrap_or("?");
            let err = probe["gpu_error"]
                .as_str()
                .filter(|s| !s.is_empty())
                .or_else(|| probe["error"].as_str().filter(|s| !s.is_empty()))
                .unwrap_or("");
            out.push_str(&format!(
                "- **OpenVINO GPU Probe:** available={avail}, device={dev}, arch={arch}, OpenVINO={ov}"
            ));
            if !err.is_empty() {
                out.push_str(&format!(", error=`{}`", redact_paths(err)));
            }
            out.push('\n');
        }
        if igpu.get("cached_stages").is_some() || igpu.get("cache_bytes").is_some() {
            let cached = igpu["cached_stages"].as_array().map_or(0, Vec::len);
            let expected = igpu["expected_stages_count"].as_u64().unwrap_or(8);
            let cache_mb = igpu["cache_bytes"].as_f64().unwrap_or(0.0) / 1_000_000.0;
            out.push_str(&format!("- **Intel GPU Cache:** {cached}/{expected} stages cached ({cache_mb:.1} MB)\n"));
        }
    }

    let vulkan_gpus = snapshot
        .pointer("/doctor/vulkan_gpus")
        .and_then(Value::as_array)
        .filter(|a| !a.is_empty());
    let skipped_intel_vk = snapshot
        .pointer("/doctor/skipped_intel_vulkan_gpus")
        .and_then(Value::as_array)
        .filter(|a| !a.is_empty());
    if vulkan_gpus.is_some() || skipped_intel_vk.is_some() {
        out.push_str("\n### Vulkan GPUs\n");
        if let Some(gpus) = vulkan_gpus {
            for gpu in gpus {
                let name = gpu["name"].as_str().unwrap_or("unknown");
                let vendor = gpu["vendor"].as_str().unwrap_or("?");
                let discrete = gpu["is_discrete"].as_bool().or_else(|| gpu["isDiscrete"].as_bool()).unwrap_or(false);
                let mem_mb = gpu["memory_bytes"]
                    .as_f64()
                    .or_else(|| gpu["memoryBytes"].as_f64())
                    .map(|b| format!(", {:.0} MB", b / 1_000_000.0))
                    .unwrap_or_default();
                let kind = if discrete { "discrete" } else { "integrated" };
                out.push_str(&format!("- `{name}` ({vendor}, {kind}{mem_mb})\n"));
            }
        }
        if let Some(skipped) = skipped_intel_vk {
            let names: Vec<&str> = skipped.iter().filter_map(Value::as_str).collect();
            if !names.is_empty() {
                out.push_str(&format!("- **Skipped Intel Vulkan GPUs (routed to OpenVINO):** {}\n", names.join(", ")));
            }
        }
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
        if let Some(code_idx) = snapshot.pointer("/doctor/code_index").filter(|v| v.is_object()) {
            let c_files = code_idx["files"].as_u64().unwrap_or(0);
            let c_failed = code_idx["failed"].as_u64().unwrap_or(0);
            if c_files > 0 || c_failed > 0 {
                let c_searchable = code_idx["searchable"].as_u64().unwrap_or(0);
                let c_pending = code_idx["pending"].as_u64().unwrap_or(0);
                out.push_str(&format!(
                    "- **Code Index:** {c_searchable}/{c_files} searchable · {c_pending} pending · {c_failed} failed\n"
                ));
            }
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
        for dev in ["npu", "intel_gpu", "gpu", "cpu"] {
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
        if let Some(cos) = bench["intel_gpu_agreement"].as_f64() {
            out.push_str(&format!("  - Intel GPU vs CPU cosine agreement: `{cos:.4}`\n"));
        }
        if let Some(cos) = bench["gpu_agreement"].as_f64() {
            out.push_str(&format!("  - GPU vs CPU cosine agreement: `{cos:.4}`\n"));
        }
    }

    if let Some(errors) = snapshot.pointer("/metrics/recentErrors").and_then(Value::as_array).filter(|a| !a.is_empty()) {
        out.push_str("\n### Recent Errors\n");
        for err in errors.iter().take(8) {
            let clock = err["clock"].as_str().unwrap_or("--:--");
            let src = err["source"].as_str().unwrap_or("app");
            let msg = redact_paths(err["message"].as_str().unwrap_or(""));
            let count = err["count"].as_u64().unwrap_or(1);
            if count > 1 {
                out.push_str(&format!("- `[{clock}] {src}`: {msg} (×{count})\n"));
            } else {
                out.push_str(&format!("- `[{clock}] {src}`: {msg}\n"));
            }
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
    fn local_only_hits_do_not_pollute_embed_latency_and_partial_ms_does_not_double_count() {
        let mut metrics = Metrics::default();
        // Local-only Windows app/settings reply sets `meaning: true` without `/ms`.
        metrics.record_search(&json!({"hits": [{}], "meaning": true}), 4);
        let snap1 = metrics.snapshot();
        assert!(snap1["search"]["avgEmbedMs"].is_null());
        assert!(snap1["search"]["p95EmbedMs"].is_null());

        // Real semantic reply contributes to embed averages.
        metrics.record_search(&json!({"ms": {"embed": 30, "search": 12}, "meaning": true, "hits": [{}]}), 45);
        // Reply with `/ms/embed` but no `/ms/search` does not double-count `embed + wall_ms`.
        metrics.record_search(&json!({"ms": {"embed": 10}, "meaning": true, "hits": []}), 15);
        let snap2 = metrics.snapshot();
        assert_eq!(snap2["search"]["avgEmbedMs"], 20);
        assert_eq!(snap2["search"]["last"]["totalMs"], 15);
    }

    #[test]
    fn recent_errors_deduplicate_identical_entries_without_evicting_distinct_ones() {
        let mut metrics = Metrics::default();
        metrics.record_error("index", "first distinct error");
        for _ in 0..30 {
            metrics.record_error("watchdog", "repeated loop error");
        }
        let snap = metrics.snapshot();
        let errs = snap["recentErrors"].as_array().unwrap();
        assert_eq!(errs.len(), 2);
        assert_eq!(errs[0]["message"], "repeated loop error");
        assert_eq!(errs[0]["count"], 30);
        assert_eq!(errs[1]["message"], "first distinct error");
        assert_eq!(errs[1]["count"], 1);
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
        // Swift JSONSerialization `\/`-escaped Unix paths.
        assert_eq!(
            redact_home(r#"{"path":"\/home\/alice\/Docs\/a.pdf"}"#, "/home/alice", false),
            r#"{"path":"~\/Docs\/a.pdf"}"#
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

        // Recursive Value redaction catches object keys and nested JSON log lines BEFORE pretty serialization.
        let mut doc = json!({
            "leftOut": { r"C:\Users\Alice\Docs": {"code": 2} },
            "logs": {
                "speed.log": {
                    "tail": [r#"speed check: {"path":"C:\\Users\\Alice\\Models\\m.onnx"}"#]
                }
            }
        });
        redact_value_with_home(&mut doc, r"C:\Users\Alice", true);
        let pretty = serde_json::to_string_pretty(&doc).unwrap();
        assert!(!pretty.to_ascii_lowercase().contains("alice"), "leaked username in JSON: {pretty}");
        assert!(doc["leftOut"].get(r"~\Docs").is_some());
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
        let checks = build_health_checks(&status, &doctor, &metrics, false, false, false, "auto", None);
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
        let crash_checks = build_health_checks(&ready_status, &doctor, &crash_metrics, false, false, false, "auto", None);
        let enc = crash_checks.iter().find(|c| c["id"] == "encoder").unwrap();
        assert_eq!(enc["status"], "err");
        assert_eq!(enc["action"], "restart_encoder");

        // When doctor fails, hardware check must NOT falsely emit `rerun_speed`.
        let err_doctor = json!({"error": "digup doctor timed out"});
        let err_checks = build_health_checks(&ready_status, &err_doctor, &crash_metrics, false, false, false, "auto", None);
        let hw_err = err_checks.iter().find(|c| c["id"] == "hardware").unwrap();
        assert_eq!(hw_err["status"], "warn");
        assert!(hw_err.get("action").is_none());

        // When code_index has failed files while main index has 0 failed, index check surfaces retry_failed.
        let code_fail_doc = json!({
            "index": {"files": 10, "searchable": 10, "failed": 0},
            "code_index": {"files": 5, "searchable": 4, "failed": 1},
            "performance": {"benchmark": {"intel_gpu": {"text_ms": 18}}}
        });
        let code_checks = build_health_checks(&ready_status, &code_fail_doc, &crash_metrics, false, true, false, "intel-gpu", Some("intel-gpu"));
        let idx_check = code_checks.iter().find(|c| c["id"] == "index").unwrap();
        assert_eq!(idx_check["status"], "warn");
        assert_eq!(idx_check["action"], "retry_failed");
        let hw_ok = code_checks.iter().find(|c| c["id"] == "hardware").unwrap();
        assert_eq!(hw_ok["status"], "ok");

        // When intel-gpu is forced and probe says unavailable, hardware check errors with retry_model.
        let igpu_fail_doc = json!({
            "index": {"files": 10, "searchable": 10, "failed": 0},
            "intel_gpu": {"detected": true, "probe": {"gpu_available": false, "gpu_error": "no Level Zero runtime"}},
            "performance": {}
        });
        let igpu_checks = build_health_checks(&ready_status, &igpu_fail_doc, &crash_metrics, false, true, false, "intel-gpu", Some("intel-gpu"));
        let hw_igpu = igpu_checks.iter().find(|c| c["id"] == "hardware").unwrap();
        assert_eq!(hw_igpu["status"], "err");
        assert_eq!(hw_igpu["action"], "retry_model");
    }

    #[test]
    fn markdown_report_includes_key_sections_and_respects_include_logs() {
        let snap = json!({
            "version": "0.8.0",
            "activeDevice": null,
            "activeBackend": "openvino",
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
                "intel_gpu": {
                    "detected": true,
                    "name": "Intel Arc Graphics",
                    "pci_id": "0x8086:0x7d55",
                    "probe": {"gpu_available": true, "gpu_device": "GPU.0", "gpu_arch": "Xe-LPG", "openvino_version": "2026.4.0"},
                    "cached_stages": ["text_q32"],
                    "expected_stages_count": 8,
                    "cache_bytes": 8000000
                },
                "vulkan_gpus": [
                    {"name": "NVIDIA RTX 4060", "vendor": "nvidia", "is_discrete": true, "memory_bytes": 8000000000u64}
                ],
                "skipped_intel_vulkan_gpus": ["Intel Arc Graphics"],
                "index": {"searchable": 100, "files": 100, "pending": 0, "failed": 0, "vectors": 500, "bytes": 5000000},
                "performance": {
                    "benchmark": {
                        "npu": {"text_ms": 31, "picture_ms": 732, "frame_ms": 399, "sound_ms": 267, "load_s": 2.1},
                        "intel_gpu": {"text_ms": 22, "picture_ms": 410, "frame_ms": 250, "sound_ms": 180, "load_s": 1.8},
                        "npu_agreement": 0.992,
                        "intel_gpu_agreement": 0.996
                    }
                }
            }
        });
        let with_logs = format_markdown_report(&snap);
        assert!(with_logs.contains("DigUp Diagnostics Report"));
        assert!(with_logs.contains("Device:** `npu` (backend: `openvino`, preference: `auto`)"));
        assert!(with_logs.contains("1/8 stages cached"));
        assert!(with_logs.contains("### Intel GPU (OpenVINO)"));
        assert!(with_logs.contains("Intel Arc Graphics"));
        assert!(with_logs.contains("### Vulkan GPUs"));
        assert!(with_logs.contains("NVIDIA RTX 4060"));
        assert!(with_logs.contains("`intel_gpu`: text 22 ms"));
        assert!(with_logs.contains("Intel GPU vs CPU cosine agreement: `0.9960`"));
        assert!(with_logs.contains("text 31 ms"));
        assert!(with_logs.contains("avg 32 ms"));
        assert!(with_logs.contains("sample log line"));

        let without_logs = format_markdown_report_with_options(&snap, false);
        assert!(without_logs.contains("DigUp Diagnostics Report"));
        assert!(!without_logs.contains("sample log line"));
    }

    #[test]
    fn doctor_swift_probe_schema_handles_device_key_and_empty_error_strings() {
        let ready_status = json!({"activity": "idle", "model": {"state": "ready"}});
        let idle_metrics = json!({"search": {"encoder": {"state": "stopped"}}, "recentErrors": []});

        // Doctor.swift emits `"device"` (not `"gpu_device"`) and `"error": ""` when unset.
        let doc_empty_err = json!({
            "index": {"files": 10, "searchable": 10, "failed": 0},
            "intel_gpu": {
                "detected": true,
                "name": "Intel Arc Graphics",
                "access_error": "/dev/dri/renderD128 permission denied",
                "probe": {
                    "available": false,
                    "device": "GPU.0",
                    "gpu_name": "Intel Arc Graphics",
                    "openvino_version": "2026.4.0",
                    "error": ""
                }
            },
            "performance": {}
        });
        let checks = build_health_checks(&ready_status, &doc_empty_err, &idle_metrics, false, true, false, "intel-gpu", Some("intel-gpu"));
        let hw = checks.iter().find(|c| c["id"] == "hardware").unwrap();
        assert_eq!(hw["status"], "err");
        assert_eq!(hw["summary"], "/dev/dri/renderD128 permission denied");

        // When both probe error and access_error are empty, fall back to a non-empty message.
        let doc_no_access = json!({
            "index": {"files": 10, "searchable": 10, "failed": 0},
            "intel_gpu": {
                "detected": true,
                "name": "Intel Arc Graphics",
                "probe": {"available": false, "device": "GPU.0", "openvino_version": "", "error": ""}
            },
            "npu": {
                "detected": true,
                "name": "Intel NPU",
                "probe": {"available": false, "openvino_version": "", "error": ""}
            },
            "performance": {}
        });
        let igpu_checks = build_health_checks(&ready_status, &doc_no_access, &idle_metrics, false, true, false, "intel-gpu", Some("intel-gpu"));
        assert_eq!(
            igpu_checks.iter().find(|c| c["id"] == "hardware").unwrap()["summary"],
            "Intel GPU OpenVINO runtime unavailable"
        );
        let npu_checks = build_health_checks(&ready_status, &doc_no_access, &idle_metrics, true, false, false, "npu", Some("npu"));
        assert_eq!(
            npu_checks.iter().find(|c| c["id"] == "hardware").unwrap()["summary"],
            "Intel NPU runtime unavailable"
        );

        let report = format_markdown_report(&json!({
            "version": "0.8.0",
            "activeDevice": "intel-gpu",
            "activeBackend": "openvino",
            "devicePreference": "auto",
            "status": {"line": "Ready"},
            "metrics": idle_metrics,
            "doctor": doc_empty_err,
        }));
        assert!(report.contains("device=GPU.0"), "expected device=GPU.0 in report:\n{report}");
        assert!(!report.contains("device=?"), "unexpected device=? in report:\n{report}");
    }

    #[test]
    fn health_checks_surface_missing_and_inaccessible_intel_npu() {
        let ready_status = json!({"activity": "idle", "model": {"state": "ready"}});
        let idle_metrics = json!({"search": {"encoder": {"state": "stopped"}}, "recentErrors": []});
        let doc_no_npu = json!({
            "index": {"files": 10, "searchable": 10, "failed": 0},
            "npu": {"detected": false},
            "performance": {"benchmark": {"cpu": {"text_ms": 50}}}
        });
        let checks = build_health_checks(&ready_status, &doc_no_npu, &idle_metrics, false, false, false, "npu", Some("npu"));
        let hw = checks.iter().find(|c| c["id"] == "hardware").unwrap();
        assert_eq!(hw["status"], "err");
        assert_eq!(hw["action"], "retry_model");
        assert_eq!(hw["summary"], "Intel NPU runtime unavailable");

        // When probe explicitly reports available=true, don't error even if has_npu is false.
        let doc_probe_ok = json!({
            "index": {"files": 10, "searchable": 10, "failed": 0},
            "npu": {"detected": true, "probe": {"available": true}},
            "performance": {"benchmark": {"npu": {"text_ms": 20}}}
        });
        let ok_checks = build_health_checks(&ready_status, &doc_probe_ok, &idle_metrics, false, false, false, "npu", Some("npu"));
        assert_eq!(ok_checks.iter().find(|c| c["id"] == "hardware").unwrap()["status"], "ok");

        // Non-empty npu.access_error surfaces as err when forced to npu and warn in auto mode.
        let doc_access_err = json!({
            "index": {"files": 10, "searchable": 10, "failed": 0},
            "npu": {
                "detected": true,
                "access_error": "/dev/accel/accel0 permission denied",
                "probe": {"available": false, "error": ""}
            },
            "performance": {"benchmark": {"cpu": {"text_ms": 50}}}
        });
        let npu_err_checks = build_health_checks(&ready_status, &doc_access_err, &idle_metrics, false, false, false, "npu", Some("npu"));
        let hw_err = npu_err_checks.iter().find(|c| c["id"] == "hardware").unwrap();
        assert_eq!(hw_err["status"], "err");
        assert_eq!(hw_err["summary"], "/dev/accel/accel0 permission denied");

        let auto_warn_checks = build_health_checks(&ready_status, &doc_access_err, &idle_metrics, true, false, false, "auto", Some("cpu"));
        let hw_warn = auto_warn_checks.iter().find(|c| c["id"] == "hardware").unwrap();
        assert_eq!(hw_warn["status"], "warn");
        assert_eq!(hw_warn["summary"], "/dev/accel/accel0 permission denied");
    }
}
