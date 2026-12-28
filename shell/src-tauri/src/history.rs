//! Persisted Recent Searches and Pinned/Starred Files (`history.json` in the app's config directory), synced across
//! Search Window and Quick Panel via `"history-changed"` events.

use crate::hours::now_epoch_secs;
use crate::metrics::basename;
use crate::settings::{load_json_resilient, save_atomic_with_backup};
use crate::watcher::same_path;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::path::Path;

pub const MAX_RECENT_SEARCHES: usize = 15;
pub const MAX_PINNED_FILES: usize = 30;

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct RecentSearch {
    pub query: String,
    pub filter: Option<String>,
    pub code: bool,
    pub timestamp: u64,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct PinnedFile {
    pub path: String,
    pub kind: String,
    pub title: String,
    pub segment_id: Option<i64>,
    pub loc: Option<f64>,
    pub pinned_at: u64,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct History {
    pub recent: Vec<RecentSearch>,
    pub pinned: Vec<PinnedFile>,
}

impl History {
    pub fn load(path: &Path) -> History {
        let mut history: History = load_json_resilient(path, "history");
        history.recent.truncate(MAX_RECENT_SEARCHES);
        history.pinned.truncate(MAX_PINNED_FILES);
        history
    }

    pub fn save(&self, path: &Path) -> std::io::Result<()> {
        let bytes = serde_json::to_vec_pretty(self)
            .map_err(|error| std::io::Error::new(std::io::ErrorKind::InvalidData, error))?;
        save_atomic_with_backup(path, &bytes)
    }

    /// Records a non-empty search query, deduplicating case-insensitively on `(query, filter, code)` and capping at 15.
    /// Returns `true` if `recent` was modified.
    pub fn record_recent(&mut self, query: &str, filter: Option<String>, code: bool) -> bool {
        self.record_recent_at(query, filter, code, now_epoch_secs())
    }

    fn record_recent_at(&mut self, query: &str, filter: Option<String>, code: bool, timestamp: u64) -> bool {
        let trimmed = query.trim();
        if trimmed.is_empty() {
            return false;
        }
        let normalized_filter = filter
            .map(|f| f.trim().to_string())
            .filter(|f| !f.is_empty());
        let q_lower = trimmed.to_lowercase();
        let f_lower = normalized_filter.as_deref().map(str::to_lowercase);
        self.recent.retain(|entry| {
            !(entry.query.to_lowercase() == q_lower
                && entry.filter.as_deref().map(str::to_lowercase) == f_lower
                && entry.code == code)
        });
        self.recent.insert(
            0,
            RecentSearch {
                query: trimmed.to_string(),
                filter: normalized_filter,
                code,
                timestamp,
            },
        );
        self.recent.truncate(MAX_RECENT_SEARCHES);
        true
    }

    /// Removes a specific recent search (case-insensitively) or clears all recent searches when `query` is `None`.
    /// When `filter` and `code` are both `None`, removes all entries matching `query` (backwards-compatible).
    /// When `code` is `Some(c)`, matches `(query_ci, normalized_filter_ci, c)` exactly (including `filter: None`).
    /// When only `filter` is `Some`, matches `(query_ci, normalized_filter_ci)` regardless of `code`.
    /// Returns `true` if anything was removed.
    pub fn remove_recent(&mut self, query: Option<&str>, filter: Option<&str>, code: Option<bool>) -> bool {
        let before = self.recent.len();
        match query {
            None => self.recent.clear(),
            Some(target) => {
                let needle = target.trim().to_lowercase();
                if needle.is_empty() {
                    return false;
                }
                let f_lower = filter
                    .map(|f| f.trim().to_lowercase())
                    .filter(|f| !f.is_empty());
                self.recent.retain(|entry| {
                    if entry.query.to_lowercase() != needle {
                        return true;
                    }
                    match (filter, code) {
                        (None, None) => false,
                        (_, Some(c)) => {
                            !(entry.filter.as_deref().map(str::to_lowercase) == f_lower
                                && entry.code == c)
                        }
                        (Some(_), None) => {
                            entry.filter.as_deref().map(str::to_lowercase) != f_lower
                        }
                    }
                });
            }
        }
        self.recent.len() != before
    }

    /// Pins or unpins `path` (deduplicated via `watcher::same_path`, capped at 30).
    /// Returns `true` if the file is now pinned, `false` if it was unpinned.
    pub fn toggle_pin(
        &mut self,
        path: String,
        kind: String,
        title: Option<String>,
        segment_id: Option<i64>,
        loc: Option<f64>,
    ) -> bool {
        self.toggle_pin_at(path, kind, title, segment_id, loc, now_epoch_secs())
    }

    fn toggle_pin_at(
        &mut self,
        path: String,
        kind: String,
        title: Option<String>,
        segment_id: Option<i64>,
        loc: Option<f64>,
        pinned_at: u64,
    ) -> bool {
        if let Some(pos) = self.pinned.iter().position(|item| same_path(&item.path, &path)) {
            self.pinned.remove(pos);
            return false;
        }
        let resolved_title = title
            .map(|t| t.trim().to_string())
            .filter(|t| !t.is_empty())
            .unwrap_or_else(|| basename(&path));
        self.pinned.insert(
            0,
            PinnedFile {
                path,
                kind,
                title: resolved_title,
                segment_id,
                loc: loc.filter(|v| v.is_finite()),
                pinned_at,
            },
        );
        self.pinned.truncate(MAX_PINNED_FILES);
        true
    }

    /// Serializes history for the UI, checking `Path::exists()` for each pinned file (call from a blocking thread).
    pub fn to_value(&self) -> Value {
        let pinned: Vec<Value> = self
            .pinned
            .iter()
            .map(|item| {
                json!({
                    "path": item.path,
                    "kind": item.kind,
                    "title": item.title,
                    "segmentId": item.segment_id,
                    "loc": item.loc,
                    "pinnedAt": item.pinned_at,
                    "exists": Path::new(&item.path).exists(),
                })
            })
            .collect();
        json!({
            "recent": self.recent,
            "pinned": pinned,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recent_searches_dedup_order_and_cap() {
        let mut h = History::default();
        assert!(!h.record_recent_at("   ", None, false, 100));
        assert!(h.record_recent_at("invoice", Some("pdf".into()), false, 101));
        assert!(h.record_recent_at("receipt", None, false, 102));
        // Same (query, filter, code) case-insensitively moves to front with updated timestamp.
        assert!(h.record_recent_at("  INVOICE ", Some("PDF".into()), false, 200));
        assert_eq!(h.recent.len(), 2);
        assert_eq!(h.recent[0].query, "INVOICE");
        assert_eq!(h.recent[0].timestamp, 200);
        // Same query in code mode is kept distinct.
        assert!(h.record_recent_at("invoice", Some("pdf".into()), true, 201));
        assert_eq!(h.recent.len(), 3);

        // Cap at MAX_RECENT_SEARCHES (15).
        for i in 0..20 {
            h.record_recent_at(&format!("query-{i}"), None, false, 300 + i as u64);
        }
        assert_eq!(h.recent.len(), MAX_RECENT_SEARCHES);
        assert_eq!(h.recent[0].query, "query-19");

        // Remove single query case-insensitively (backwards-compatible when filter/code are None), then clear all.
        assert!(h.remove_recent(Some("QUERY-19"), None, None));
        assert_eq!(h.recent.len(), MAX_RECENT_SEARCHES - 1);
        assert!(!h.remove_recent(Some("nonexistent"), None, None));
        assert!(h.remove_recent(None, None, None));
        assert!(h.recent.is_empty());

        // Scoped removal only deletes matching (query, filter, code).
        assert!(h.record_recent_at("invoice", None, false, 400));
        assert!(h.record_recent_at("invoice", Some("pdf".into()), false, 401));
        assert!(h.record_recent_at("invoice", Some("pdf".into()), true, 402));
        // Removing (invoice, None, Some(false)) must keep both pdf variants.
        assert!(h.remove_recent(Some("INVOICE"), None, Some(false)));
        assert_eq!(h.recent.len(), 2);
        // Removing (invoice, Some("PDF"), Some(false)) must keep the code variant.
        assert!(h.remove_recent(Some("invoice"), Some("PDF"), Some(false)));
        assert_eq!(h.recent.len(), 1);
        assert!(h.recent[0].code);
        assert_eq!(h.recent[0].filter.as_deref(), Some("pdf"));
        // Removing with only filter matches across code modes.
        assert!(h.remove_recent(Some("invoice"), Some("pdf"), None));
        assert!(h.recent.is_empty());
    }

    #[test]
    fn pinned_files_toggle_dedup_and_cap() {
        let mut h = History::default();
        assert!(h.toggle_pin_at("/docs/report.pdf".into(), "pdf".into(), None, Some(42), Some(3.0), 1000));
        assert_eq!(h.pinned.len(), 1);
        assert_eq!(h.pinned[0].title, "report.pdf");
        assert_eq!(h.pinned[0].segment_id, Some(42));
        assert_eq!(h.pinned[0].loc, Some(3.0));

        // Toggling the same path (normalized trailing slash / separator) unpins it.
        assert!(!h.toggle_pin_at("/docs/report.pdf/".into(), "pdf".into(), None, None, None, 1001));
        assert!(h.pinned.is_empty());

        // Non-finite loc is stripped.
        assert!(h.toggle_pin_at("/docs/a.mp4".into(), "video".into(), Some("Clip".into()), None, Some(f64::NAN), 1002));
        assert_eq!(h.pinned[0].loc, None);
        assert_eq!(h.pinned[0].title, "Clip");

        // Cap at MAX_PINNED_FILES (30).
        for i in 0..35 {
            assert!(h.toggle_pin_at(format!("/docs/f{i}.txt"), "doc".into(), None, None, None, 2000 + i as u64));
        }
        assert_eq!(h.pinned.len(), MAX_PINNED_FILES);
        assert_eq!(h.pinned[0].path, "/docs/f34.txt");
    }

    #[test]
    fn persistence_round_trip_and_exists_reporting() {
        let dir = std::env::temp_dir().join(format!("digup-history-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();

        let existing = dir.join("sample.pdf");
        std::fs::write(&existing, b"pdf").unwrap();
        let missing = dir.join("gone.pdf");

        let history_path = dir.join("history.json");
        let mut h = History::default();
        h.record_recent_at("sunset", Some("image".into()), false, 500);
        h.toggle_pin_at(existing.display().to_string(), "pdf".into(), Some("Sample".into()), None, Some(1.0), 501);
        h.toggle_pin_at(missing.display().to_string(), "pdf".into(), None, None, None, 502);
        h.save(&history_path).unwrap();

        let loaded = History::load(&history_path);
        assert_eq!(loaded, h);

        let val = loaded.to_value();
        let pinned = val["pinned"].as_array().unwrap();
        assert_eq!(pinned.len(), 2);
        assert_eq!(pinned[0]["exists"], false);
        assert_eq!(pinned[1]["exists"], true);
        assert_eq!(pinned[1]["title"], "Sample");
        assert_eq!(val["recent"][0]["query"], "sunset");

        let _ = std::fs::remove_dir_all(&dir);
    }
}
