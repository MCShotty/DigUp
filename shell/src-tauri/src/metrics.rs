//! Live performance telemetry and diagnostic report formatting for DigUp's Tauri shell.
//!
//! Tracks rolling search latencies (embed + search ms, avg, p95), live indexing throughput (`files/min`),
//! per-kind session durations, the currently active file being read, encoder state, and recent errors.

use serde_json::{json, Value};
use std::collections::{HashMap, VecDeque};
use std::time::{Duration, Instant};

const MAX_SEARCH_SAMPLES: usize = 50;
const MAX_KIND_SAMPLES: usize = 50;
const MAX_RECENT_ERRORS: usize = 15;
const THROUGHPUT_WINDOW: Duration = Duration::from_secs(300);

#[derive(Clone, Debug)]
struct SearchSample {
    embed_ms: u64,
    search_ms: u64,
    total_ms: u64,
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
    completed_at: VecDeque<Instant>,
    session_indexed: u64,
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
            completed_at: VecDeque::new(),
            session_indexed: 0,
            kind_ms: HashMap::new(),
            recent_errors: VecDeque::with_capacity(MAX_RECENT_ERRORS),
        }
    }
}

impl Metrics {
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
        self.searches.push_back(SearchSample { embed_ms, search_ms, total_ms, meaning, hits });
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
                self.current_file = None;
                let counted = !matches!(event["state"].as_str(), Some("skipped" | "failed" | "stopped" | "error"));
                if counted {
                    let now = Instant::now();
                    self.session_indexed += 1;
                    self.completed_at.push_back(now);
                    self.prune_throughput(now);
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

    fn prune_throughput(&mut self, now: Instant) {
        while let Some(&front) = self.completed_at.front() {
            if now.duration_since(front) > THROUGHPUT_WINDOW {
                self.completed_at.pop_front();
            } else {
                break;
            }
        }
    }

    pub fn snapshot(&mut self) -> Value {
        let now = Instant::now();
        self.prune_throughput(now);

        let files_per_min = if let Some(&oldest) = self.completed_at.front() {
            let span_secs = now.duration_since(oldest).as_secs_f64().max(15.0);
            ((self.completed_at.len() as f64) * 60.0 / span_secs * 10.0).round() / 10.0
        } else {
            0.0
        };

        let last_search = self.searches.back().map(|s| {
            json!({
                "embedMs": s.embed_ms,
                "searchMs": s.search_ms,
                "totalMs": s.total_ms,
                "meaning": s.meaning,
                "hits": s.hits,
            })
        });
        let totals: Vec<u64> = self.searches.iter().map(|s| s.total_ms).collect();
        let embeds: Vec<u64> = self.searches.iter().filter(|s| s.meaning).map(|s| s.embed_ms).collect();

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

        let errors: Vec<Value> = self
            .recent_errors
            .iter()
            .rev()
            .map(|e| json!({"source": e.source, "message": e.message, "clock": e.clock}))
            .collect();

        json!({
            "uptimeSeconds": self.started_at.elapsed().as_secs(),
            "search": {
                "total": self.total_searches,
                "sampleCount": self.searches.len(),
                "last": last_search,
                "avgTotalMs": average(&totals),
                "p95TotalMs": percentile(&totals, 95),
                "avgEmbedMs": average(&embeds),
                "p95EmbedMs": percentile(&embeds, 95),
                "encoder": {
                    "state": self.encoder_state,
                    "loadSeconds": self.encoder_load_seconds,
                    "source": self.encoder_source,
                    "error": self.encoder_error,
                },
            },
            "indexing": {
                "sessionFiles": self.session_indexed,
                "filesPerMinute": files_per_min,
                "current": current,
                "kindAverages": kind_averages,
            },
            "recentErrors": errors,
        })
    }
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

/// Redacts the local user's home directory path (e.g. `C:\Users\alice` or `/home/alice`) to `~` so diagnostic
/// reports are safe to paste into GitHub issues or chat.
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
    let out = replace_home_variant(text, normalized, case_insensitive);
    let alt = if normalized.contains('\\') {
        normalized.replace('\\', "/")
    } else {
        normalized.replace('/', "\\")
    };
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
pub fn format_markdown_report(snapshot: &Value) -> String {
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

    let logs = snapshot
        .pointer("/doctor/logs")
        .and_then(Value::as_object)
        .or_else(|| snapshot.pointer("/logs").and_then(Value::as_object));
    if let Some(logs) = logs {
        for name in ["worker.log", "index.log", "search.log", "speed.log", "model.log"] {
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

    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn search_percentiles_and_averages() {
        let mut metrics = Metrics::default();
        for ms in [10u64, 20, 30, 40, 100] {
            metrics.record_search(&json!({"ms": {"embed": ms / 2, "search": ms / 2}, "meaning": true, "hits": [{}]}), ms);
        }
        let snap = metrics.snapshot();
        assert_eq!(snap["search"]["total"], 5);
        assert_eq!(snap["search"]["avgTotalMs"], 40);
        assert_eq!(snap["search"]["p95TotalMs"], 100);
        assert_eq!(snap["search"]["last"]["totalMs"], 100);
        assert_eq!(snap["search"]["last"]["hits"], 1);
    }

    #[test]
    fn indexing_reading_and_error_tracking() {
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

        metrics.record_index_event(&json!({"event": "error", "message": "worker died", "fatal": true}));
        let errs = metrics.snapshot()["recentErrors"].as_array().unwrap().clone();
        assert_eq!(errs.len(), 1);
        assert_eq!(errs[0]["message"], "worker died");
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
        let before = metrics.snapshot();
        assert_eq!(before["search"]["encoder"]["error"], "missing model");
        assert_eq!(before["search"]["encoder"]["source"], "llama-cpu");

        metrics.record_search_event(&json!({"event": "exit"}));
        let after = metrics.snapshot();
        assert_eq!(after["search"]["encoder"]["state"], "stopped");
        assert!(after["search"]["encoder"]["error"].is_null());
        assert!(after["search"]["encoder"]["loadSeconds"].is_null());
        assert!(after["search"]["encoder"]["source"].is_null());
    }

    #[test]
    fn redact_home_case_insensitive_windows_and_boundary_safe() {
        assert_eq!(
            redact_home(r"failed to open c:\users\Alice\Docs\a.pdf", r"C:\Users\Alice", true),
            r"failed to open ~\Docs\a.pdf"
        );
        assert_eq!(
            redact_home("path c:/users/alice/Docs/a.pdf", r"C:\Users\Alice\", true),
            "path ~/Docs/a.pdf"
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
    fn markdown_report_includes_key_sections_and_device_fallback() {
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
        let md = format_markdown_report(&snap);
        assert!(md.contains("DigUp Diagnostics Report"));
        assert!(md.contains("Device:** `npu`"));
        assert!(md.contains("1/8 stages cached"));
        assert!(md.contains("text 31 ms"));
        assert!(md.contains("avg 32 ms"));
    }
}
