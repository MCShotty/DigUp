//! Windows application discovery from `.exe` files, Start Menu `.lnk` shortcuts, and the Registry (`App Paths`,
//! `Uninstall`). Runs asynchronously on a background thread so startup stays instant, deduplicates apps by canonical
//! target path, reads PE `FileDescription`/`ProductName` for friendly titles, and caches native 32×32 `.exe` icons
//! as PNGs for the search panel and window.

#![cfg_attr(not(windows), allow(dead_code))]
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::AtomicU64;
#[cfg(windows)]
use std::sync::atomic::Ordering;
#[cfg(windows)]
use std::sync::{Mutex, OnceLock};
use std::sync::{Arc, RwLock};
use std::time::{Duration, Instant};
#[cfg(windows)]
use std::time::UNIX_EPOCH;

#[derive(Clone, Debug)]
pub struct AppEntry {
    /// Friendly display name ("Visual Studio Code", "OBS Studio", "Spotify").
    pub name: String,
    /// Canonical `.exe` path (or `.lnk` path if target couldn't be resolved). Used for deduplication and "Show in Explorer".
    pub path: String,
    /// What to execute when opened (often the `.lnk` to preserve arguments/AUMID, or the `.exe` itself).
    pub launch_path: String,
    /// Extra searchable names (exe stem like "code", "obs64", Start Menu name, registry name).
    pub aliases: Vec<String>,
    /// Where it was found ("Start Menu", "Program Files", "WindowsApps", folder name).
    pub source: String,
    /// Cached PNG icon path (populated from disk cache during scan or asynchronously off the search thread).
    pub icon_path: Option<String>,
    pub modified: u64,
    pub size: u64,
}

#[cfg(windows)]
struct IconJob {
    exe_path: String,
    cache_filename: String,
    icon_cache: PathBuf,
}

/// In-memory icon resolution entry: caches extracted PNGs indefinitely and transient failures only with bounded
/// exponential backoff (never permanently negative-caching an AV/file-lock error).
#[derive(Clone, Debug)]
enum CachedIcon {
    Ready(String),
    Failed { attempts: u8, retry_after: Instant },
}

impl CachedIcon {
    fn failed_after(prev_attempts: u8, now: Instant) -> Self {
        let attempts = prev_attempts.saturating_add(1).min(5);
        let shift = u32::from(attempts.saturating_sub(1).min(4));
        let backoff = Duration::from_secs(30u64 << shift); // 30s, 60s, 120s, 240s, 480s
        Self::Failed { attempts, retry_after: now + backoff }
    }

    fn should_retry(&self, now: Instant) -> bool {
        match self {
            Self::Ready(_) => false,
            Self::Failed { retry_after, .. } => now >= *retry_after,
        }
    }
}

pub struct AppCatalog {
    entries: RwLock<Vec<AppEntry>>,
    icon_cache: PathBuf,
    generation: AtomicU64,
    #[cfg(windows)]
    commit_lock: Mutex<()>,
    /// In-memory cache of `cache_filename -> CachedIcon`.
    icon_memo: Arc<RwLock<HashMap<String, CachedIcon>>>,
    #[cfg(windows)]
    icon_in_flight: Arc<Mutex<HashSet<String>>>,
    #[cfg(windows)]
    icon_tx: OnceLock<std::sync::mpsc::SyncSender<IconJob>>,
}

impl AppCatalog {
    pub fn new(icon_cache: PathBuf) -> Arc<Self> {
        Arc::new(Self {
            entries: RwLock::new(Vec::new()),
            icon_cache,
            generation: AtomicU64::new(0),
            #[cfg(windows)]
            commit_lock: Mutex::new(()),
            icon_memo: Arc::new(RwLock::new(HashMap::new())),
            #[cfg(windows)]
            icon_in_flight: Arc::new(Mutex::new(HashSet::new())),
            #[cfg(windows)]
            icon_tx: OnceLock::new(),
        })
    }

    pub fn icon_cache_dir(&self) -> &Path {
        &self.icon_cache
    }

    /// Queues icon extraction onto a dedicated STA COM worker thread without blocking search or Tokio workers.
    #[cfg(windows)]
    fn enqueue_icon(&self, exe_path: String, cache_filename: String) {
        {
            let mut in_flight = self.icon_in_flight.lock().unwrap_or_else(|e| e.into_inner());
            if !in_flight.insert(cache_filename.clone()) {
                return;
            }
        }
        let tx = self.icon_tx.get_or_init(|| {
            let (tx, rx) = std::sync::mpsc::sync_channel::<IconJob>(256);
            let memo = self.icon_memo.clone();
            let in_flight = self.icon_in_flight.clone();
            let _ = std::thread::Builder::new().name("digup-icon-sta".into()).spawn(move || {
                let _com = StaComGuard::enter();
                while let Ok(job) = rx.recv() {
                    let extracted = ensure_icon_png(&job.exe_path, &job.cache_filename, &job.icon_cache);
                    {
                        let mut guard = memo.write().unwrap_or_else(|e| e.into_inner());
                        match extracted {
                            Some(path) => {
                                guard.insert(job.cache_filename.clone(), CachedIcon::Ready(path));
                            }
                            None => {
                                let prev = match guard.get(&job.cache_filename) {
                                    Some(CachedIcon::Failed { attempts, .. }) => *attempts,
                                    _ => 0,
                                };
                                guard.insert(
                                    job.cache_filename.clone(),
                                    CachedIcon::failed_after(prev, Instant::now()),
                                );
                            }
                        }
                    }
                    in_flight
                        .lock()
                        .unwrap_or_else(|e| e.into_inner())
                        .remove(&job.cache_filename);
                }
            });
            tx
        });
        let job = IconJob {
            exe_path,
            cache_filename: cache_filename.clone(),
            icon_cache: self.icon_cache.clone(),
        };
        if tx.try_send(job).is_err() {
            self.icon_in_flight
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .remove(&cache_filename);
        }
    }

    /// Scans all Windows app locations + user indexed folders in the background and swaps the catalog atomically.
    pub fn refresh_async(self: &Arc<Self>, extra_folders: Vec<String>, skipped: Vec<String>) {
        #[cfg(not(windows))]
        {
            let _ = (extra_folders, skipped);
        }
        #[cfg(windows)]
        {
            let generation = self.generation.fetch_add(1, Ordering::SeqCst) + 1;
            let catalog = self.clone();
            std::thread::spawn(move || {
                let mut discovered = discover_windows_apps(&extra_folders, &skipped, &catalog.icon_cache);
                // Pre-populate cached icon paths with a single `read_dir` instead of per-keystroke `stat` calls.
                let existing_pngs: HashSet<String> = std::fs::read_dir(&catalog.icon_cache)
                    .into_iter()
                    .flatten()
                    .flatten()
                    .filter_map(|e| e.file_name().into_string().ok())
                    .filter(|name| name.ends_with(".png"))
                    .collect();
                let mut active_pngs: HashSet<String> = HashSet::with_capacity(discovered.len());
                let mut warm_memo: Vec<(String, String)> = Vec::new();
                let mut to_preextract: Vec<(String, String)> = Vec::new();
                for entry in &mut discovered {
                    let cache_file = icon_cache_filename(&entry.path, entry.modified, entry.size);
                    active_pngs.insert(cache_file.clone());
                    if existing_pngs.contains(&cache_file) {
                        let full = catalog.icon_cache.join(&cache_file).display().to_string();
                        entry.icon_path = Some(full.clone());
                        warm_memo.push((cache_file, full));
                    } else if matches!(entry.source.as_str(), "Start Menu" | "Installed App")
                        && to_preextract.len() < 128
                    {
                        to_preextract.push((entry.path.clone(), cache_file));
                    }
                }
                {
                    let _commit = catalog.commit_lock.lock().unwrap_or_else(|e| e.into_inner());
                    if catalog.generation.load(Ordering::SeqCst) != generation {
                        return;
                    }
                    let pruned = if !discovered.is_empty() {
                        prune_orphaned_icons(&catalog.icon_cache, &existing_pngs, &active_pngs)
                    } else {
                        Vec::new()
                    };
                    {
                        let mut guard = catalog.entries.write().unwrap_or_else(|e| e.into_inner());
                        *guard = discovered;
                    }
                    {
                        let mut memo = catalog.icon_memo.write().unwrap_or_else(|e| e.into_inner());
                        // Clear transient failure entries on catalog refresh so previously locked apps retry cleanly.
                        memo.retain(|_, val| matches!(val, CachedIcon::Ready(_)));
                        for removed in &pruned {
                            memo.remove(removed);
                        }
                        for (key, path) in warm_memo {
                            memo.insert(key, CachedIcon::Ready(path));
                        }
                    }
                }
                if catalog.generation.load(Ordering::SeqCst) != generation {
                    return;
                }
                for (exe_path, cache_file) in to_preextract {
                    catalog.enqueue_icon(exe_path, cache_file);
                }
            });
        }
    }

    /// Instant in-memory search over discovered apps, strongest matches first.
    /// Never blocks on synchronous `SHGetFileInfoW` or disk `stat`: returns already-cached icon paths immediately
    /// and kicks off off-thread STA COM extraction for uncached icons.
    pub fn search(&self, query: &str, limit: usize) -> Vec<Value> {
        if limit == 0 {
            return Vec::new();
        }
        // Score, sort, and clone the top `limit` entries while holding `entries.read()`, then release the lock.
        let top: Vec<(f64, AppEntry)> = {
            let guard = self.entries.read().unwrap_or_else(|e| e.into_inner());
            let mut scored: Vec<(f64, &AppEntry)> = guard
                .iter()
                .filter_map(|entry| score_app(entry, query).map(|s| (s, entry)))
                .collect();
            scored.sort_by(|a, b| {
                b.0.partial_cmp(&a.0)
                    .unwrap_or(std::cmp::Ordering::Equal)
                    .then_with(|| a.1.name.len().cmp(&b.1.name.len()))
                    .then_with(|| a.1.name.cmp(&b.1.name))
            });
            scored.truncate(limit);
            scored.into_iter().map(|(s, e)| (s, e.clone())).collect()
        };

        let now = Instant::now();
        let mut to_extract: Vec<(String, String)> = Vec::new();
        let results = {
            let memo = self.icon_memo.read().unwrap_or_else(|e| e.into_inner());
            top.into_iter()
                .enumerate()
                .map(|(index, (score, entry))| {
                    let cache_file = icon_cache_filename(&entry.path, entry.modified, entry.size);
                    let icon = if entry.icon_path.is_some() {
                        entry.icon_path.clone()
                    } else {
                        match memo.get(&cache_file) {
                            Some(CachedIcon::Ready(path)) => Some(path.clone()),
                            Some(failed) if !failed.should_retry(now) => None,
                            _ => {
                                to_extract.push((entry.path.clone(), cache_file));
                                None
                            }
                        }
                    };

                    let mut info = json!({
                        "source": entry.source,
                        "launch": entry.launch_path,
                    });
                    if let Some(icon_file) = icon {
                        info["icon"] = json!(icon_file);
                    }
                    let folder = Path::new(&entry.path)
                        .parent()
                        .map(|p| p.display().to_string())
                        .unwrap_or_else(|| entry.source.clone());
                    json!({
                        "path": entry.path,
                        "kind": "app",
                        "segment": "app",
                        "title": entry.name,
                        "subtitle": folder,
                        "excerpt": format!("App · {}", entry.source),
                        "score": score,
                        "z": 1.0,
                        "keyword_rank": index + 1,
                        "modified": entry.modified,
                        "size": entry.size,
                        "info": info,
                    })
                })
                .collect()
        };

        #[cfg(windows)]
        for (exe_path, cache_file) in to_extract {
            self.enqueue_icon(exe_path, cache_file);
        }
        #[cfg(not(windows))]
        let _ = to_extract;

        results
    }
}

/// Removes stale `<16-hex>.png` cache files under `icon_cache` that are no longer referenced by any discovered app.
fn prune_orphaned_icons(
    icon_cache: &Path,
    existing_pngs: &HashSet<String>,
    active_pngs: &HashSet<String>,
) -> Vec<String> {
    let mut removed = Vec::new();
    for file in existing_pngs {
        if active_pngs.contains(file) {
            continue;
        }
        let is_hashed_png = file.len() == 20
            && file.ends_with(".png")
            && file[..16].bytes().all(|b| b.is_ascii_hexdigit());
        if !is_hashed_png {
            continue;
        }
        if std::fs::remove_file(icon_cache.join(file)).is_ok() {
            removed.push(file.clone());
        }
    }
    removed
}

/// Normalizes a Windows path for deduplication and icon cache keys (`/` → `\`, collapses duplicate `\`, trims
/// trailing `\`, lowercases, while preserving a UNC `\\server\share` prefix).
pub fn normalize_path_key(path: &str) -> String {
    let replaced = path.replace('/', "\\");
    let is_unc = replaced.starts_with(r"\\");
    let body = replaced.trim_start_matches('\\');
    let mut collapsed = String::with_capacity(replaced.len());
    if is_unc {
        collapsed.push_str(r"\\");
    }
    let mut prev_sep = false;
    for ch in body.chars() {
        if ch == '\\' {
            if !prev_sep {
                collapsed.push('\\');
                prev_sep = true;
            }
        } else {
            collapsed.push(ch);
            prev_sep = false;
        }
    }
    while collapsed.ends_with('\\') && collapsed.len() > if is_unc { 2 } else { 0 } {
        collapsed.pop();
    }
    collapsed.to_lowercase()
}

/// Deterministic cache filename `<fnv1a-64>.png` incorporating normalized path, mtime, and file size so updated app
/// binaries automatically invalidate stale cached icons.
pub fn icon_cache_filename(path: &str, modified: u64, size: u64) -> String {
    let normalized = normalize_path_key(path);
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for byte in normalized
        .as_bytes()
        .iter()
        .copied()
        .chain([0xff])
        .chain(modified.to_le_bytes())
        .chain(size.to_le_bytes())
    {
        hash ^= u64::from(byte);
        hash = hash.wrapping_mul(0x0100_0000_01b3);
    }
    format!("{hash:016x}.png")
}

/// Scores an app against `query` using its friendly name and aliases (e.g. `.exe` stem).
pub fn score_app(entry: &AppEntry, query: &str) -> Option<f64> {
    let q = query.trim().to_lowercase();
    let q_chars = q.chars().count();
    if q_chars < 2 {
        return None;
    }
    let tokens: Vec<&str> = q
        .split(|c: char| !c.is_alphanumeric())
        .filter(|t| !t.is_empty())
        .collect();

    let token_matches = |t: &str, words: &[&str], haystack: &str| -> bool {
        let t_chars = t.chars().count();
        words.iter().any(|w| *w == t)
            || (t_chars >= 2 && words.iter().any(|w| w.starts_with(t)))
            || (t_chars >= 3 && haystack.contains(t))
    };

    let best_single = |candidate: &str, penalty: f64| -> Option<f64> {
        if candidate == q {
            return Some((1.0 - penalty).max(0.5));
        }
        if candidate.starts_with(&q) {
            return Some((0.95 - penalty).max(0.5));
        }
        let words: Vec<&str> = candidate
            .split(|c: char| !c.is_alphanumeric())
            .filter(|w| !w.is_empty())
            .collect();
        if words.iter().any(|w| *w == q) {
            return Some((0.90 - penalty).max(0.5));
        }
        if words.iter().any(|w| w.starts_with(&q)) {
            return Some((0.84 - penalty).max(0.5));
        }
        // Acronym match ("vsc" → "Visual Studio Code", "obs" → "OBS Studio").
        if words.len() >= 2 && q_chars >= 2 && q_chars <= words.len() {
            let acronym: String = words.iter().filter_map(|w| w.chars().next()).collect();
            if acronym.starts_with(&q) {
                return Some((0.82 - penalty).max(0.5));
            }
        }
        if q_chars >= 3 && candidate.contains(&q) {
            return Some((0.74 - penalty).max(0.5));
        }
        // Multi-token match across words with min-length guards so queries like "a b" don't match every app.
        if tokens.len() >= 2 && tokens.iter().all(|t| token_matches(t, &words, candidate)) {
            return Some((0.82 - penalty).max(0.5));
        }
        None
    };

    let name = entry.name.to_lowercase();
    let mut best = best_single(&name, 0.0);
    let lower_aliases: Vec<String> = entry.aliases.iter().map(|a| a.to_lowercase()).collect();
    for lower in &lower_aliases {
        if let Some(s) = best_single(lower, 0.03) {
            best = Some(best.map_or(s, |cur| cur.max(s)));
        }
    }

    // Cross-field multi-token fallback across `name` + `aliases` (e.g. "adobe ps" matching "Adobe Photoshop" + "ps").
    if best.is_none() && tokens.len() >= 2 && !lower_aliases.is_empty() {
        let mut combined = String::with_capacity(name.len() + 32);
        combined.push_str(&name);
        for alias in &lower_aliases {
            combined.push(' ');
            combined.push_str(alias);
        }
        let all_words: Vec<&str> = combined
            .split(|c: char| !c.is_alphanumeric())
            .filter(|w| !w.is_empty())
            .collect();
        if tokens.iter().all(|t| token_matches(t, &all_words, &combined)) {
            best = Some(0.78);
        }
    }

    best
}

/// Returns true if an `.exe` filename looks like an uninstaller, updater, crash handler, redistributable,
/// or background helper rather than a user-facing app.
pub fn is_noise_exe(file_name: &str) -> bool {
    let lower = file_name.to_ascii_lowercase();
    let Some(stem) = lower.strip_suffix(".exe") else {
        return true;
    };
    if stem.is_empty() {
        return true;
    }
    const EXACT: &[&str] = &[
        "uninstall", "uninst", "unins000", "unins001", "unins002", "setup", "install", "installer",
        "update", "updater", "autoupdate", "squirrel", "createdump", "crashreporter", "crashpad_handler",
        "crashhandler", "crashhandler64", "elevation_service", "notification_helper", "chrome_pwa_launcher",
        "chrome_proxy", "werfault", "wermgr", "vc_redist", "vcredist_x64", "vcredist_x86", "dxsetup",
        "msiexec", "regsvr32", "rundll32", "conhost", "dllhost", "svchost", "taskhostw", "nssm",
        "7z", "7za", "7zg", "aria2c", "curl", "tar", "git-bash", "git-cmd", "sh", "bash",
    ];
    if EXACT.contains(&stem) {
        return true;
    }
    const PREFIXES: &[&str] = &[
        "unins", "uninstall", "vcredist", "vc_redist", "crashpad", "crash_", "crash-",
        "updater", "update_", "setup_", "install_", "helper_", "elevat",
    ];
    if PREFIXES.iter().any(|p| stem.starts_with(p)) {
        return true;
    }
    const SUFFIXES: &[&str] = &[
        "_uninst", "-uninst", "uninstall", "uninstaller", "_updater", "-updater", "updater",
        "_helper", "-helper", "helper", "_service", "-service", "service", "_daemon", "-daemon",
        "crashhandler", "crashreporter", "_installer", "-installer", "installer", "_setup", "-setup",
        "redist", "diagnostics", "telemetry", "broker", "launcher_helper",
    ];
    if SUFFIXES.iter().any(|s| stem.ends_with(s)) {
        return true;
    }
    false
}

/// Folders inside user roots or Program Files that hold internal runtimes/build outputs rather than apps.
pub fn is_skipped_app_dir(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    matches!(
        lower.as_str(),
        ".git"
            | "node_modules"
            | "target"
            | "build"
            | "dist"
            | "obj"
            | "venv"
            | ".venv"
            | "__pycache__"
            | "site-packages"
            | "cache"
            | "caches"
            | "temp"
            | "tmp"
            | "logs"
            | "locales"
            | "resources"
            | "swiftshader"
            | "crashpad"
            | "plugins"
            | "extensions"
            | "drivers"
            | "sdk"
            | "include"
            | "lib"
            | "libs"
            | "share"
            | "docs"
            | "samples"
            | "tests"
            | "test"
    ) || lower.starts_with('.')
}

/// Turns an `.exe` filename stem ("my_cool-app64") into a readable fallback title ("My Cool App64").
pub fn clean_exe_stem(stem: &str) -> String {
    let words: Vec<String> = stem
        .split(|c: char| c == '_' || c == '-' || c == '.')
        .filter(|w| !w.is_empty())
        .map(|w| {
            let mut chars = w.chars();
            match chars.next() {
                Some(first) if w.chars().all(|c| c.is_ascii_lowercase()) => {
                    first.to_uppercase().collect::<String>() + chars.as_str()
                }
                _ => w.to_string(),
            }
        })
        .collect();
    if words.is_empty() {
        stem.to_string()
    } else {
        words.join(" ")
    }
}

fn push_unique_alias(existing: &mut AppEntry, candidate: String) {
    if !candidate.is_empty()
        && !candidate.eq_ignore_ascii_case(&existing.name)
        && !existing.aliases.iter().any(|a| a.eq_ignore_ascii_case(&candidate))
    {
        existing.aliases.push(candidate);
    }
}

/// Merges candidate entries by canonicalized path (case-insensitive), keeping the best display name and all aliases.
pub fn deduplicate_apps(candidates: Vec<AppEntry>) -> Vec<AppEntry> {
    let mut by_key: HashMap<String, AppEntry> = HashMap::new();
    for entry in candidates {
        let key = normalize_path_key(&entry.path);
        match by_key.get_mut(&key) {
            Some(existing) => {
                // Prefer Start Menu / Registry display names over raw folder scans.
                let prefer_new = source_priority(&entry.source) > source_priority(&existing.source)
                    || (source_priority(&entry.source) == source_priority(&existing.source)
                        && entry.name.len() > existing.name.len());
                if prefer_new {
                    let old_name = std::mem::replace(&mut existing.name, entry.name);
                    push_unique_alias(existing, old_name);
                    existing.source = entry.source;
                    // Prefer `.lnk` launch_path from Start Menu when present so arguments/AUMIDs work.
                    if entry.launch_path.to_ascii_lowercase().ends_with(".lnk") {
                        existing.launch_path = entry.launch_path;
                    }
                } else {
                    push_unique_alias(existing, entry.name);
                }
                for alias in entry.aliases {
                    push_unique_alias(existing, alias);
                }
                if existing.icon_path.is_none() {
                    existing.icon_path = entry.icon_path;
                }
                if existing.modified == 0 && entry.modified != 0 {
                    existing.modified = entry.modified;
                }
                if existing.size == 0 && entry.size != 0 {
                    existing.size = entry.size;
                }
            }
            None => {
                by_key.insert(key, entry);
            }
        }
    }
    let mut out: Vec<AppEntry> = by_key.into_values().collect();
    out.sort_by(|a, b| a.name.to_lowercase().cmp(&b.name.to_lowercase()));
    out
}

fn source_priority(source: &str) -> u8 {
    match source {
        "Start Menu" => 4,
        "Installed App" => 3,
        "App Paths" => 2,
        "WindowsApps" => 2,
        _ => 1,
    }
}

/// Classification of a Windows `.lnk` (MS-SHLLINK) shortcut target.
#[cfg_attr(not(test), allow(dead_code))]
#[derive(Debug, PartialEq, Eq)]
enum LnkTarget {
    /// Local filesystem `.exe` path (may contain `%ENV%` references from `EnvironmentVariableDataBlock`).
    Exe(String),
    /// Local filesystem target that is NOT an `.exe` (e.g. `.pdf`, `.html`, `.chm`, folder).
    NonExe(String),
    /// Non-local / virtual shell target (e.g. UWP / Microsoft Store app shortcut without a filesystem path).
    Virtual,
}

fn classify_lnk_path(path: String) -> LnkTarget {
    if path.to_ascii_lowercase().ends_with(".exe") {
        LnkTarget::Exe(path)
    } else {
        LnkTarget::NonExe(path)
    }
}

/// Joins MS-SHLLINK `LocalBasePath` and `CommonPathSuffix`, inserting `\` when both parts are non-empty and lack a
/// boundary separator.
fn join_lnk_base_suffix(base: String, suffix: &str) -> String {
    if suffix.is_empty() {
        base
    } else if base.ends_with('\\') || suffix.starts_with('\\') {
        format!("{base}{suffix}")
    } else {
        format!("{base}\\{suffix}")
    }
}

/// Pure-Rust parser for Windows `.lnk` (MS-SHLLINK) files: validates `LinkInfo` offsets against `LinkInfoHeaderSize`,
/// supports Unicode and Windows ANSI paths as well as `EnvironmentVariableDataBlock` (`0xA0000001`), and distinguishes
/// non-local UWP shortcuts from non-exe local shortcuts.
fn parse_lnk_target(bytes: &[u8]) -> LnkTarget {
    if bytes.len() < 0x4C {
        return LnkTarget::Virtual;
    }
    // HeaderSize == 0x4C
    let header_size = u32::from_le_bytes(bytes[0..4].try_into().unwrap());
    if header_size != 0x4C {
        return LnkTarget::Virtual;
    }
    let flags = u32::from_le_bytes(bytes[0x14..0x18].try_into().unwrap());
    let has_link_target_id_list = (flags & 0x01) != 0;
    let has_link_info = (flags & 0x02) != 0;
    let is_unicode_strings = (flags & 0x80) != 0;

    let mut pos = 0x4Cusize;
    if has_link_target_id_list {
        if pos + 2 > bytes.len() {
            return LnkTarget::Virtual;
        }
        let id_list_size = u16::from_le_bytes(bytes[pos..pos + 2].try_into().unwrap()) as usize;
        let Some(next) = pos.checked_add(2).and_then(|p| p.checked_add(id_list_size)) else {
            return LnkTarget::Virtual;
        };
        if next > bytes.len() {
            return LnkTarget::Virtual;
        }
        pos = next;
    }

    if has_link_info && pos + 0x1C <= bytes.len() {
        let link_info_size = u32::from_le_bytes(bytes[pos..pos + 4].try_into().unwrap()) as usize;
        let link_info_header_size = u32::from_le_bytes(bytes[pos + 4..pos + 8].try_into().unwrap()) as usize;
        let link_info_flags = u32::from_le_bytes(bytes[pos + 8..pos + 12].try_into().unwrap());
        if link_info_size >= 0x1C && link_info_header_size >= 0x1C && link_info_header_size <= link_info_size {
            if let Some(raw_end) = pos.checked_add(link_info_size) {
                let end = raw_end.min(bytes.len());
                let info = &bytes[pos..end];
                // VolumeIDAndLocalBasePath == 0x01
                if (link_info_flags & 0x01) != 0 {
                    let unicode_path = if link_info_header_size >= 0x24 && info.len() >= 0x24 {
                        let base_off = u32::from_le_bytes(info[0x1C..0x20].try_into().unwrap()) as usize;
                        let suffix_off = u32::from_le_bytes(info[0x20..0x24].try_into().unwrap()) as usize;
                        if base_off >= link_info_header_size && base_off < info.len() {
                            let base = read_utf16_nul(info, base_off);
                            let suffix = if suffix_off >= link_info_header_size && suffix_off < info.len() {
                                read_utf16_nul(info, suffix_off).unwrap_or_default()
                            } else {
                                String::new()
                            };
                            base.filter(|b| !b.is_empty()).map(|b| join_lnk_base_suffix(b, &suffix))
                        } else {
                            None
                        }
                    } else {
                        None
                    };
                    if let Some(path) = unicode_path {
                        return classify_lnk_path(path);
                    }

                    let base_off = u32::from_le_bytes(info[0x10..0x14].try_into().unwrap()) as usize;
                    let suffix_off = u32::from_le_bytes(info[0x18..0x1C].try_into().unwrap()) as usize;
                    if base_off >= link_info_header_size && base_off < info.len() {
                        if let Some(base) = read_ansi_nul(info, base_off).filter(|b| !b.is_empty()) {
                            let suffix = if suffix_off >= link_info_header_size && suffix_off < info.len() {
                                read_ansi_nul(info, suffix_off).unwrap_or_default()
                            } else {
                                String::new()
                            };
                            return classify_lnk_path(join_lnk_base_suffix(base, &suffix));
                        }
                    }
                }
                pos = end;
            }
        }
    }

    // Skip StringData sections (Name, RelativePath, WorkingDir, Arguments, IconLocation) to reach ExtraData.
    let unit_bytes = if is_unicode_strings { 2usize } else { 1usize };
    for flag in [0x04u32, 0x08, 0x10, 0x20, 0x40] {
        if (flags & flag) != 0 {
            if pos + 2 > bytes.len() {
                return LnkTarget::Virtual;
            }
            let count = u16::from_le_bytes(bytes[pos..pos + 2].try_into().unwrap()) as usize;
            let Some(next) = count
                .checked_mul(unit_bytes)
                .and_then(|n| pos.checked_add(2)?.checked_add(n))
            else {
                return LnkTarget::Virtual;
            };
            if next > bytes.len() {
                return LnkTarget::Virtual;
            }
            pos = next;
        }
    }

    // Scan ExtraData blocks for EnvironmentVariableDataBlock (signature 0xA0000001, size 0x314).
    while pos + 4 <= bytes.len() {
        let block_size = u32::from_le_bytes(bytes[pos..pos + 4].try_into().unwrap()) as usize;
        if block_size < 4 {
            break;
        }
        let Some(next) = pos.checked_add(block_size) else { break };
        if next > bytes.len() {
            break;
        }
        if block_size >= 0x314 {
            let sig = u32::from_le_bytes(bytes[pos + 4..pos + 8].try_into().unwrap());
            if sig == 0xA000_0001 {
                let target = read_utf16_nul(&bytes[pos + 268..pos + 788], 0)
                    .filter(|s| !s.is_empty())
                    .or_else(|| read_ansi_nul(&bytes[pos + 8..pos + 268], 0).filter(|s| !s.is_empty()));
                if let Some(path) = target {
                    return classify_lnk_path(path);
                }
            }
        }
        pos = next;
    }

    LnkTarget::Virtual
}

/// Best-effort pure-Rust parser for Windows `.lnk` (MS-SHLLINK) files to extract the local `.exe` target path
/// (without requiring COM initialization). Returns `None` for non-local/UWP/non-exe/malformed links.
#[cfg_attr(not(test), allow(dead_code))]
pub fn parse_lnk_target_exe(bytes: &[u8]) -> Option<String> {
    match parse_lnk_target(bytes) {
        LnkTarget::Exe(path) => Some(path),
        _ => None,
    }
}

fn read_ansi_nul(slice: &[u8], offset: usize) -> Option<String> {
    if offset >= slice.len() {
        return None;
    }
    let tail = &slice[offset..];
    let len = tail.iter().position(|&b| b == 0).unwrap_or(tail.len());
    let raw = &tail[..len];
    if raw.is_empty() {
        return Some(String::new());
    }
    #[cfg(windows)]
    {
        if !raw.is_ascii() {
            if let Some(decoded) = decode_windows_ansi(raw) {
                return Some(decoded);
            }
        }
    }
    Some(String::from_utf8_lossy(raw).into_owned())
}

#[cfg(windows)]
fn decode_windows_ansi(bytes: &[u8]) -> Option<String> {
    #[link(name = "kernel32")]
    extern "system" {
        fn MultiByteToWideChar(
            code_page: u32,
            dw_flags: u32,
            lp_multi_byte_str: *const u8,
            cb_multi_byte: i32,
            lp_wide_char_str: *mut u16,
            cch_wide_char: i32,
        ) -> i32;
    }
    const CP_ACP: u32 = 0;
    let byte_len = i32::try_from(bytes.len()).ok()?;
    let needed = unsafe { MultiByteToWideChar(CP_ACP, 0, bytes.as_ptr(), byte_len, std::ptr::null_mut(), 0) };
    if needed <= 0 || needed > 32_768 {
        return None;
    }
    let mut wide = vec![0u16; needed as usize];
    let written = unsafe { MultiByteToWideChar(CP_ACP, 0, bytes.as_ptr(), byte_len, wide.as_mut_ptr(), needed) };
    if written <= 0 || written > needed {
        return None;
    }
    Some(String::from_utf16_lossy(&wide[..written as usize]))
}

fn read_utf16_nul(slice: &[u8], offset: usize) -> Option<String> {
    if offset + 2 > slice.len() {
        return None;
    }
    let mut units = Vec::new();
    let mut i = offset;
    while i + 2 <= slice.len() {
        let unit = u16::from_le_bytes([slice[i], slice[i + 1]]);
        if unit == 0 {
            break;
        }
        units.push(unit);
        i += 2;
    }
    Some(String::from_utf16_lossy(&units))
}

/// Safely decodes up to `max_units` little-endian `u16` values from an arbitrarily aligned byte slice.
fn read_unaligned_u16s(bytes: &[u8], max_units: usize) -> Vec<u16> {
    let units = (bytes.len() / 2).min(max_units);
    let mut out = Vec::with_capacity(units);
    for chunk in bytes[..units * 2].chunks_exact(2) {
        out.push(u16::from_le_bytes([chunk[0], chunk[1]]));
    }
    out
}

/// Decodes a NUL-terminated UTF-16LE PE version string from arbitrarily aligned bytes and validates it as a display name.
fn decode_pe_string_bytes(bytes: &[u8], max_units: usize) -> Option<String> {
    let units = read_unaligned_u16s(bytes, max_units);
    let nul = units.iter().position(|&c| c == 0).unwrap_or(units.len());
    let text = String::from_utf16_lossy(&units[..nul]).trim().to_string();
    if text.chars().count() >= 2 && !text.eq_ignore_ascii_case("application") {
        Some(text)
    } else {
        None
    }
}

/// Encodes an RGBA image (`width * height * 4` bytes) into a valid PNG byte buffer using uncompressed zlib blocks
/// (zero external dependencies; a 32×32 icon is ~4.2 KB on disk).
pub fn encode_rgba_png(width: u32, height: u32, rgba: &[u8]) -> Option<Vec<u8>> {
    if width == 0 || height == 0 || rgba.len() != (width as usize) * (height as usize) * 4 {
        return None;
    }
    let row_bytes = (width as usize) * 4;
    let mut raw = Vec::with_capacity((row_bytes + 1) * (height as usize));
    for y in 0..(height as usize) {
        raw.push(0); // filter type 0 (None)
        raw.extend_from_slice(&rgba[y * row_bytes..(y + 1) * row_bytes]);
    }
    // Wrap `raw` in a valid zlib stream of stored (non-compressed) deflate blocks (max 65535 bytes each).
    let mut zlib = Vec::with_capacity(raw.len() + 32);
    zlib.push(0x78); // CMF: deflate, 32K window
    zlib.push(0x01); // FLG: no dict, check bits valid (0x7801 % 31 == 0)
    let mut pos = 0usize;
    while pos < raw.len() {
        let chunk_len = (raw.len() - pos).min(65535);
        let is_last = pos + chunk_len >= raw.len();
        zlib.push(if is_last { 0x01 } else { 0x00 });
        let len_u16 = chunk_len as u16;
        zlib.extend_from_slice(&len_u16.to_le_bytes());
        zlib.extend_from_slice(&(!len_u16).to_le_bytes());
        zlib.extend_from_slice(&raw[pos..pos + chunk_len]);
        pos += chunk_len;
    }
    zlib.extend_from_slice(&adler32(&raw).to_be_bytes());

    let mut out = Vec::with_capacity(zlib.len() + 64);
    out.extend_from_slice(&[137, 80, 78, 71, 13, 10, 26, 10]); // PNG signature
    let mut ihdr = [0u8; 13];
    ihdr[0..4].copy_from_slice(&width.to_be_bytes());
    ihdr[4..8].copy_from_slice(&height.to_be_bytes());
    ihdr[8] = 8; // bit depth
    ihdr[9] = 6; // color type RGBA
    ihdr[10] = 0; // compression
    ihdr[11] = 0; // filter
    ihdr[12] = 0; // interlace
    push_png_chunk(&mut out, b"IHDR", &ihdr);
    push_png_chunk(&mut out, b"IDAT", &zlib);
    push_png_chunk(&mut out, b"IEND", &[]);
    Some(out)
}

fn push_png_chunk(out: &mut Vec<u8>, kind: &[u8; 4], data: &[u8]) {
    out.extend_from_slice(&(data.len() as u32).to_be_bytes());
    out.extend_from_slice(kind);
    out.extend_from_slice(data);
    let crc = crc32(kind, data);
    out.extend_from_slice(&crc.to_be_bytes());
}

fn adler32(data: &[u8]) -> u32 {
    let mut a: u32 = 1;
    let mut b: u32 = 0;
    for &byte in data {
        a = (a + u32::from(byte)) % 65521;
        b = (b + a) % 65521;
    }
    (b << 16) | a
}

fn crc32(kind: &[u8; 4], data: &[u8]) -> u32 {
    let mut crc: u32 = 0xFFFF_FFFF;
    for &byte in kind.iter().chain(data.iter()) {
        crc ^= u32::from(byte);
        for _ in 0..8 {
            crc = if (crc & 1) != 0 {
                (crc >> 1) ^ 0xEDB8_8320
            } else {
                crc >> 1
            };
        }
    }
    !crc
}

#[cfg(windows)]
fn file_stats(path: &Path) -> (u64, u64) {
    match std::fs::metadata(path) {
        Ok(meta) => {
            let modified = meta
                .modified()
                .ok()
                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                .map(|d| d.as_secs())
                .unwrap_or(0);
            (modified, meta.len())
        }
        Err(_) => (0, 0),
    }
}

/// Expands Windows 8.3 short paths (`PROGRA~1` → `Program Files`) so Start Menu/Registry/folder entries deduplicate.
#[cfg(windows)]
fn normalize_long_path(path: &str) -> String {
    if !path.contains('~') {
        return path.to_string();
    }
    #[link(name = "kernel32")]
    extern "system" {
        fn GetLongPathNameW(lpsz_short_path: *const u16, lpsz_long_path: *mut u16, cch_buffer: u32) -> u32;
    }
    let wide: Vec<u16> = path.encode_utf16().chain(std::iter::once(0)).collect();
    let needed = unsafe { GetLongPathNameW(wide.as_ptr(), std::ptr::null_mut(), 0) };
    if needed == 0 || needed > 32_768 {
        return path.to_string();
    }
    let mut buf = vec![0u16; needed as usize];
    let written = unsafe { GetLongPathNameW(wide.as_ptr(), buf.as_mut_ptr(), needed) };
    if written == 0 || written >= needed {
        return path.to_string();
    }
    String::from_utf16_lossy(&buf[..written as usize])
}

#[cfg(windows)]
fn discover_windows_apps(extra_folders: &[String], skipped: &[String], icon_cache: &Path) -> Vec<AppEntry> {
    let _ = std::fs::create_dir_all(icon_cache);
    let mut candidates = Vec::new();
    let skipped_lower: Vec<String> = skipped
        .iter()
        .map(|s| normalize_path_key(s))
        .filter(|s| !s.is_empty())
        .collect();

    // 1. Start Menu (.lnk shortcuts)
    for var in ["ProgramData", "APPDATA"] {
        if let Ok(root) = std::env::var(var) {
            let start_menu = PathBuf::from(root).join(r"Microsoft\Windows\Start Menu\Programs");
            if start_menu.is_dir() {
                scan_start_menu(&start_menu, 0, 4, &mut candidates);
            }
        }
    }

    // 2. Registry App Paths & Uninstall entries
    scan_registry_app_paths(&mut candidates);
    scan_registry_uninstall(&mut candidates);

    // 3. Direct `.exe` scanning in standard install & portable locations
    let mut exe_roots: Vec<(PathBuf, usize, String)> = Vec::new();
    if let Ok(pf) = std::env::var("ProgramFiles") {
        exe_roots.push((PathBuf::from(pf), 3, "Program Files".into()));
    }
    if let Ok(pf86) = std::env::var("ProgramFiles(x86)") {
        exe_roots.push((PathBuf::from(pf86), 3, "Program Files (x86)".into()));
    }
    if let Ok(local) = std::env::var("LOCALAPPDATA") {
        let local_path = PathBuf::from(&local);
        exe_roots.push((local_path.join("Programs"), 3, "Local Programs".into()));
        exe_roots.push((local_path.join(r"Microsoft\WindowsApps"), 1, "WindowsApps".into()));
    }
    if let Ok(profile) = std::env::var("USERPROFILE") {
        let scoop = PathBuf::from(profile).join(r"scoop\apps");
        if scoop.is_dir() {
            exe_roots.push((scoop, 3, "Scoop".into()));
        }
    }

    // 4. Standalone `.exe` apps inside user's chosen indexed folders
    let mut seen_roots = HashSet::new();
    for (root, _, _) in &exe_roots {
        seen_roots.insert(normalize_path_key(&root.display().to_string()));
    }
    for folder in extra_folders {
        let p = PathBuf::from(folder);
        let key = normalize_path_key(&p.display().to_string());
        if p.is_dir() && seen_roots.insert(key) {
            let label = p
                .file_name()
                .map(|n| n.to_string_lossy().into_owned())
                .unwrap_or_else(|| "Indexed Folder".into());
            exe_roots.push((p, 3, label));
        }
    }

    for (root, max_depth, source) in exe_roots {
        if root.is_dir() {
            scan_exes(&root, 0, max_depth, &source, &skipped_lower, &mut candidates);
        }
    }

    deduplicate_apps(candidates)
}

/// Returns true if a Start Menu shortcut stem represents a non-app link (uninstaller, readme, docs, license, website)
/// without dropping genuine apps like Windows' built-in `"Get Help"`.
fn is_noise_shortcut_name(stem: &str) -> bool {
    let lower = stem.trim().to_ascii_lowercase();
    if lower.is_empty() {
        return true;
    }
    if lower == "get help" {
        return false;
    }
    if lower.contains("uninstall")
        || lower.contains("readme")
        || lower.contains("read me")
        || lower.contains("license")
        || lower.contains("website")
        || lower.contains("web site")
        || lower.contains("release notes")
        || lower.contains("changelog")
    {
        return true;
    }
    let words: Vec<&str> = lower
        .split(|c: char| !c.is_alphanumeric())
        .filter(|w| !w.is_empty())
        .collect();
    matches!(words.as_slice(), ["help"] | ["manual"] | ["manuals"] | ["documentation"])
        || words
            .last()
            .is_some_and(|w| matches!(*w, "help" | "manual" | "manuals" | "documentation"))
        || matches!(words.first(), Some(&"help" | &"manual") if words.get(1) == Some(&"for"))
}

#[cfg(windows)]
fn scan_start_menu(dir: &Path, depth: usize, max_depth: usize, out: &mut Vec<AppEntry>) {
    if depth > max_depth {
        return;
    }
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            scan_start_menu(&path, depth + 1, max_depth, out);
            continue;
        }
        let Some(ext) = path.extension().and_then(|e| e.to_str()) else { continue };
        if !ext.eq_ignore_ascii_case("lnk") {
            continue;
        }
        let Some(stem) = path.file_stem().and_then(|s| s.to_str()) else { continue };
        if is_noise_shortcut_name(stem) {
            continue;
        }
        let Ok(bytes) = std::fs::read(&path) else { continue };
        let target = match parse_lnk_target(&bytes) {
            LnkTarget::NonExe(_) => continue,
            LnkTarget::Exe(raw_exe) => {
                let expanded = if raw_exe.contains('%') { expand_env_vars(&raw_exe) } else { raw_exe };
                let exe = normalize_long_path(&expanded);
                if !Path::new(&exe).is_file() {
                    // Broken shortcut pointing to a deleted `.exe`: skip rather than indexing as a ghost app.
                    continue;
                }
                if let Some(exe_name) = Path::new(&exe).file_name().and_then(|n| n.to_str()) {
                    if is_noise_exe(exe_name) {
                        continue;
                    }
                }
                Some(exe)
            }
            LnkTarget::Virtual => None,
        };
        let canonical = target.clone().unwrap_or_else(|| path.display().to_string());
        let mut aliases = Vec::new();
        if let Some(ref exe) = target {
            if let Some(exe_stem) = Path::new(exe).file_stem().and_then(|s| s.to_str()) {
                if !exe_stem.eq_ignore_ascii_case(stem) {
                    aliases.push(exe_stem.to_string());
                }
            }
        }
        let (modified, size) = file_stats(Path::new(&canonical));
        out.push(AppEntry {
            name: stem.to_string(),
            path: canonical,
            launch_path: path.display().to_string(),
            aliases,
            source: "Start Menu".into(),
            icon_path: None,
            modified,
            size,
        });
    }
}

#[cfg(windows)]
fn scan_exes(
    dir: &Path,
    depth: usize,
    max_depth: usize,
    source: &str,
    skipped_lower: &[String],
    out: &mut Vec<AppEntry>,
) {
    if depth > max_depth {
        return;
    }
    let dir_lower = normalize_path_key(&dir.display().to_string());
    if skipped_lower
        .iter()
        .any(|s| dir_lower == *s || dir_lower.starts_with(&format!("{s}\\")))
    {
        return;
    }
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    for entry in entries.flatten() {
        let Ok(file_type) = entry.file_type() else { continue };
        let path = entry.path();
        if file_type.is_dir() {
            if let Some(name) = path.file_name().and_then(|n| n.to_str()) {
                if !is_skipped_app_dir(name) {
                    scan_exes(&path, depth + 1, max_depth, source, skipped_lower, out);
                }
            }
            continue;
        }
        // WindowsApps uses reparse-point App Execution Aliases (0-byte symlinks that are valid `.exe` launchers).
        let is_windows_apps = source == "WindowsApps";
        if !file_type.is_file() && !is_windows_apps {
            continue;
        }
        let Some(file_name) = path.file_name().and_then(|n| n.to_str()) else { continue };
        if is_noise_exe(file_name) {
            continue;
        }
        let stem = path
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or(file_name);
        let friendly = if is_windows_apps {
            None
        } else {
            pe_display_name(&path)
        };
        let name = friendly.unwrap_or_else(|| clean_exe_stem(stem));
        let mut aliases = Vec::new();
        if !stem.eq_ignore_ascii_case(&name) {
            aliases.push(stem.to_string());
        }
        let (modified, size) = file_stats(&path);
        let full = normalize_long_path(&path.display().to_string());
        out.push(AppEntry {
            name,
            path: full.clone(),
            launch_path: full,
            aliases,
            source: source.to_string(),
            icon_path: None,
            modified,
            size,
        });
    }
}

#[cfg(windows)]
fn scan_registry_app_paths(out: &mut Vec<AppEntry>) {
    use windows_sys::Win32::System::Registry::{HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE};
    let subkey = r"SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths";
    for root in [HKEY_LOCAL_MACHINE, HKEY_CURRENT_USER] {
        for name in reg_enum_subkeys(root, subkey) {
            if !name.to_ascii_lowercase().ends_with(".exe") || is_noise_exe(&name) {
                continue;
            }
            let key_path = format!(r"{subkey}\{name}");
            let Some(raw) = reg_read_string(root, &key_path, "") else { continue };
            let exe = normalize_long_path(&clean_reg_exe_path(&raw));
            let p = Path::new(&exe);
            if !p.is_file() {
                continue;
            }
            let stem = p.file_stem().and_then(|s| s.to_str()).unwrap_or(&name);
            let friendly = pe_display_name(p).unwrap_or_else(|| clean_exe_stem(stem));
            let mut aliases = Vec::new();
            if !stem.eq_ignore_ascii_case(&friendly) {
                aliases.push(stem.to_string());
            }
            let (modified, size) = file_stats(p);
            out.push(AppEntry {
                name: friendly,
                path: exe.clone(),
                launch_path: exe,
                aliases,
                source: "App Paths".into(),
                icon_path: None,
                modified,
                size,
            });
        }
    }
}

#[cfg(windows)]
fn scan_registry_uninstall(out: &mut Vec<AppEntry>) {
    use windows_sys::Win32::System::Registry::{HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE};
    let paths = [
        (HKEY_LOCAL_MACHINE, r"SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall"),
        (HKEY_LOCAL_MACHINE, r"SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall"),
        (HKEY_CURRENT_USER, r"SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall"),
    ];
    for (root, subkey) in paths {
        for sub in reg_enum_subkeys(root, subkey) {
            let key_path = format!(r"{subkey}\{sub}");
            // Skip hidden system components, sub-patches, and hotfixes.
            if reg_read_dword(root, &key_path, "SystemComponent") == Some(1) {
                continue;
            }
            if reg_read_string(root, &key_path, "ParentKeyName").is_some_and(|s| !s.trim().is_empty()) {
                continue;
            }
            if reg_read_string(root, &key_path, "ReleaseType").is_some_and(|s| {
                let lower = s.trim().to_ascii_lowercase();
                matches!(lower.as_str(), "security update" | "update" | "hotfix")
            }) {
                continue;
            }
            let Some(display_name) = reg_read_string(root, &key_path, "DisplayName") else { continue };
            let display_name = display_name.trim().to_string();
            if display_name.is_empty() {
                continue;
            }
            let Some(raw_icon) = reg_read_string(root, &key_path, "DisplayIcon") else { continue };
            let exe = normalize_long_path(&clean_reg_exe_path(&raw_icon));
            if !exe.to_ascii_lowercase().ends_with(".exe") {
                continue;
            }
            let p = Path::new(&exe);
            if !p.is_file() {
                continue;
            }
            if let Some(fname) = p.file_name().and_then(|n| n.to_str()) {
                if is_noise_exe(fname) {
                    continue;
                }
            }
            let mut aliases = Vec::new();
            if let Some(stem) = p.file_stem().and_then(|s| s.to_str()) {
                if !stem.eq_ignore_ascii_case(&display_name) {
                    aliases.push(stem.to_string());
                }
            }
            let (modified, size) = file_stats(p);
            out.push(AppEntry {
                name: display_name,
                path: exe.clone(),
                launch_path: exe,
                aliases,
                source: "Installed App".into(),
                icon_path: None,
                modified,
                size,
            });
        }
    }
}

fn strip_trailing_icon_index(s: &str) -> &str {
    match s.rfind(',') {
        Some(idx) => {
            let suffix = s[idx + 1..].trim();
            let digits = suffix.strip_prefix('-').unwrap_or(suffix);
            if !digits.is_empty() && digits.chars().all(|c| c.is_ascii_digit()) {
                s[..idx].trim()
            } else {
                s
            }
        }
        None => s,
    }
}

/// Strips quotes, trailing icon index (both `"C:\App\foo.exe",0` and `"C:\App\foo.exe,0"`), and trailing CLI args
/// (e.g. `"C:\App\foo.exe" /silent` or `C:\App\foo.exe --flag`).
pub fn clean_reg_exe_path(raw: &str) -> String {
    let trimmed = raw.trim();
    if let Some(after_open) = trimmed.strip_prefix('"') {
        let inside = match after_open.find('"') {
            Some(close) => &after_open[..close],
            None => after_open,
        };
        return strip_trailing_icon_index(inside.trim()).trim().to_string();
    }
    let without_idx = strip_trailing_icon_index(trimmed);
    let lower = without_idx.to_ascii_lowercase();
    if let Some(exe_pos) = lower.find(".exe") {
        let after_exe = exe_pos + 4;
        if after_exe == without_idx.len()
            || without_idx[after_exe..].starts_with(|c: char| c.is_whitespace())
        {
            return without_idx[..after_exe].trim().to_string();
        }
    }
    without_idx.trim().trim_matches('"').to_string()
}

#[cfg(windows)]
struct RegKey(windows_sys::Win32::System::Registry::HKEY);

#[cfg(windows)]
impl Drop for RegKey {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe {
                windows_sys::Win32::System::Registry::RegCloseKey(self.0);
            }
        }
    }
}

#[cfg(windows)]
fn reg_enum_subkeys(root: windows_sys::Win32::System::Registry::HKEY, subkey: &str) -> Vec<String> {
    use windows_sys::Win32::Foundation::{ERROR_MORE_DATA, ERROR_NO_MORE_ITEMS, ERROR_SUCCESS};
    use windows_sys::Win32::System::Registry::{RegEnumKeyExW, RegOpenKeyExW, HKEY, KEY_READ};
    let wide: Vec<u16> = subkey.encode_utf16().chain(std::iter::once(0)).collect();
    let mut raw_hkey: HKEY = std::ptr::null_mut();
    let opened = unsafe { RegOpenKeyExW(root, wide.as_ptr(), 0, KEY_READ, &mut raw_hkey) };
    if opened != ERROR_SUCCESS || raw_hkey.is_null() {
        return Vec::new();
    }
    let key = RegKey(raw_hkey);
    let mut names = Vec::new();
    let mut index = 0u32;
    let mut buf = vec![0u16; 256];
    loop {
        let mut len = buf.len() as u32;
        let status = unsafe {
            RegEnumKeyExW(
                key.0,
                index,
                buf.as_mut_ptr(),
                &mut len,
                std::ptr::null(),
                std::ptr::null_mut(),
                std::ptr::null_mut(),
                std::ptr::null_mut(),
            )
        };
        if status == ERROR_SUCCESS {
            let actual = (len as usize).min(buf.len());
            names.push(String::from_utf16_lossy(&buf[..actual]));
            let Some(next) = index.checked_add(1) else { break };
            index = next;
        } else if status == ERROR_MORE_DATA {
            if buf.len() < 1024 {
                buf.resize(buf.len() * 2, 0);
            } else {
                let Some(next) = index.checked_add(1) else { break };
                index = next;
            }
        } else if status == ERROR_NO_MORE_ITEMS {
            break;
        } else {
            // Break immediately on any unexpected registry error (e.g. ERROR_KEY_DELETED / ERROR_ACCESS_DENIED)
            // instead of spinning to u32::MAX and leaking the key handle.
            break;
        }
    }
    names
}

#[cfg(windows)]
fn reg_read_dword(
    root: windows_sys::Win32::System::Registry::HKEY,
    subkey: &str,
    value_name: &str,
) -> Option<u32> {
    use windows_sys::Win32::Foundation::ERROR_SUCCESS;
    use windows_sys::Win32::System::Registry::{RegOpenKeyExW, RegQueryValueExW, HKEY, KEY_READ, REG_DWORD};
    let sub_w: Vec<u16> = subkey.encode_utf16().chain(std::iter::once(0)).collect();
    let mut raw_hkey: HKEY = std::ptr::null_mut();
    if unsafe { RegOpenKeyExW(root, sub_w.as_ptr(), 0, KEY_READ, &mut raw_hkey) } != ERROR_SUCCESS || raw_hkey.is_null() {
        return None;
    }
    let key = RegKey(raw_hkey);
    let val_w: Vec<u16> = value_name.encode_utf16().chain(std::iter::once(0)).collect();
    let mut kind = 0u32;
    let mut value = 0u32;
    let mut size = std::mem::size_of::<u32>() as u32;
    let status = unsafe {
        RegQueryValueExW(
            key.0,
            val_w.as_ptr(),
            std::ptr::null(),
            &mut kind,
            (&mut value as *mut u32).cast::<u8>(),
            &mut size,
        )
    };
    (status == ERROR_SUCCESS && kind == REG_DWORD && size == 4).then_some(value)
}

#[cfg(windows)]
fn reg_read_string(
    root: windows_sys::Win32::System::Registry::HKEY,
    subkey: &str,
    value_name: &str,
) -> Option<String> {
    use windows_sys::Win32::Foundation::ERROR_SUCCESS;
    use windows_sys::Win32::System::Registry::{
        RegOpenKeyExW, RegQueryValueExW, HKEY, KEY_READ, REG_EXPAND_SZ, REG_SZ,
    };
    let sub_w: Vec<u16> = subkey.encode_utf16().chain(std::iter::once(0)).collect();
    let mut raw_hkey: HKEY = std::ptr::null_mut();
    if unsafe { RegOpenKeyExW(root, sub_w.as_ptr(), 0, KEY_READ, &mut raw_hkey) } != ERROR_SUCCESS || raw_hkey.is_null() {
        return None;
    }
    let key = RegKey(raw_hkey);
    let val_w: Vec<u16> = value_name.encode_utf16().chain(std::iter::once(0)).collect();
    let mut kind = 0u32;
    let mut size = 0u32;
    let first = unsafe {
        RegQueryValueExW(key.0, val_w.as_ptr(), std::ptr::null(), &mut kind, std::ptr::null_mut(), &mut size)
    };
    if first != ERROR_SUCCESS || size == 0 || size > 65_536 || (kind != REG_SZ && kind != REG_EXPAND_SZ) {
        return None;
    }
    let mut buf = vec![0u16; (size as usize).div_ceil(2) + 1];
    let mut buf_bytes = (buf.len() * 2) as u32;
    let second = unsafe {
        RegQueryValueExW(
            key.0,
            val_w.as_ptr(),
            std::ptr::null(),
            &mut kind,
            buf.as_mut_ptr() as *mut u8,
            &mut buf_bytes,
        )
    };
    if second != ERROR_SUCCESS {
        return None;
    }
    let valid_units = (buf_bytes as usize / 2).min(buf.len());
    let slice = &buf[..valid_units];
    let len = slice.iter().position(|&c| c == 0).unwrap_or(slice.len());
    let mut text = String::from_utf16_lossy(&slice[..len]);
    if kind == REG_EXPAND_SZ || text.contains('%') {
        text = expand_env_vars(&text);
    }
    Some(text)
}

#[cfg(windows)]
fn expand_env_vars(input: &str) -> String {
    if !input.contains('%') {
        return input.to_string();
    }
    #[link(name = "kernel32")]
    extern "system" {
        fn ExpandEnvironmentStringsW(lp_src: *const u16, lp_dst: *mut u16, n_size: u32) -> u32;
    }
    let wide: Vec<u16> = input.encode_utf16().chain(std::iter::once(0)).collect();
    let needed = unsafe { ExpandEnvironmentStringsW(wide.as_ptr(), std::ptr::null_mut(), 0) };
    if needed == 0 || needed > 32_768 {
        return input.to_string();
    }
    let mut buf = vec![0u16; needed as usize];
    let written = unsafe { ExpandEnvironmentStringsW(wide.as_ptr(), buf.as_mut_ptr(), needed) };
    if written == 0 || written > needed {
        return input.to_string();
    }
    let slice = &buf[..(written as usize).saturating_sub(1)];
    let end = slice.iter().position(|&c| c == 0).unwrap_or(slice.len());
    String::from_utf16_lossy(&slice[..end])
}

/// Reads `FileDescription` or `ProductName` from a Windows PE executable's version resource without unaligned `u16` UB.
#[cfg(windows)]
fn pe_display_name(path: &Path) -> Option<String> {
    use windows_sys::Win32::Storage::FileSystem::{GetFileVersionInfoSizeW, GetFileVersionInfoW, VerQueryValueW};
    let wide: Vec<u16> = path.as_os_str().to_string_lossy().encode_utf16().chain(std::iter::once(0)).collect();
    let mut handle = 0u32;
    let size = unsafe { GetFileVersionInfoSizeW(wide.as_ptr(), &mut handle) };
    if size == 0 || size > 4 * 1024 * 1024 {
        return None;
    }
    // Allocate 4-byte aligned storage for GetFileVersionInfoW and bound all VerQueryValueW pointers inside it.
    let mut data = vec![0u32; (size as usize).div_ceil(4)];
    if unsafe { GetFileVersionInfoW(wide.as_ptr(), handle, size, data.as_mut_ptr() as *mut _) } == 0 {
        return None;
    }
    let buf_base = data.as_ptr() as usize;
    let buf_end = buf_base + size as usize;

    let bounded_bytes = |ptr: *const core::ffi::c_void, req_bytes: usize| -> Option<&[u8]> {
        if ptr.is_null() {
            return None;
        }
        let addr = ptr as usize;
        if addr < buf_base || addr > buf_end {
            return None;
        }
        let avail = buf_end - addr;
        let len = req_bytes.min(avail);
        // SAFETY: `[addr .. addr + len]` lies strictly within `data`'s live byte range and `u8` has alignment 1.
        Some(unsafe { std::slice::from_raw_parts(ptr as *const u8, len) })
    };

    // Look up the first translation (lang, codepage) pair, falling back to US English UTF-16 (040904B0).
    let mut lang_cp = "040904B0".to_string();
    let trans_q: Vec<u16> = r"\VarFileInfo\Translation".encode_utf16().chain(std::iter::once(0)).collect();
    let mut trans_ptr: *mut core::ffi::c_void = std::ptr::null_mut();
    let mut trans_len = 0u32;
    if unsafe { VerQueryValueW(data.as_ptr() as *const _, trans_q.as_ptr(), &mut trans_ptr, &mut trans_len) } != 0
        && trans_len >= 4
    {
        if let Some(raw) = bounded_bytes(trans_ptr, trans_len as usize) {
            let pair = read_unaligned_u16s(raw, 2);
            if pair.len() == 2 {
                lang_cp = format!("{:04X}{:04X}", pair[0], pair[1]);
            }
        }
    }

    for field in ["FileDescription", "ProductName"] {
        for code in [lang_cp.as_str(), "040904B0", "040904E4"] {
            let query: Vec<u16> = format!(r"\StringFileInfo\{code}\{field}")
                .encode_utf16()
                .chain(std::iter::once(0))
                .collect();
            let mut ptr: *mut core::ffi::c_void = std::ptr::null_mut();
            let mut len = 0u32;
            if unsafe { VerQueryValueW(data.as_ptr() as *const _, query.as_ptr(), &mut ptr, &mut len) } != 0
                && len > 1
            {
                let req_bytes = (len as usize).saturating_mul(2);
                if let Some(raw) = bounded_bytes(ptr, req_bytes) {
                    if let Some(text) = decode_pe_string_bytes(raw, len as usize) {
                        return Some(text);
                    }
                }
            }
        }
    }
    None
}

#[cfg(windows)]
struct StaComGuard {
    initialized: bool,
}

#[cfg(windows)]
impl StaComGuard {
    fn enter() -> Self {
        #[link(name = "ole32")]
        extern "system" {
            fn CoInitializeEx(pv_reserved: *mut core::ffi::c_void, dw_co_init: u32) -> i32;
        }
        const COINIT_APARTMENTTHREADED: u32 = 0x2;
        const COINIT_DISABLE_OLE1DDE: u32 = 0x4;
        const S_OK: i32 = 0;
        const S_FALSE: i32 = 1;
        let hr = unsafe { CoInitializeEx(std::ptr::null_mut(), COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE) };
        Self { initialized: hr == S_OK || hr == S_FALSE }
    }
}

#[cfg(windows)]
impl Drop for StaComGuard {
    fn drop(&mut self) {
        if self.initialized {
            #[link(name = "ole32")]
            extern "system" {
                fn CoUninitialize();
            }
            unsafe {
                CoUninitialize();
            }
        }
    }
}

/// Extracts the native 32×32 icon of `exe_path` into `<icon_cache>/<cache_filename>` atomically via a unique temp file.
#[cfg(windows)]
fn ensure_icon_png(exe_path: &str, cache_filename: &str, icon_cache: &Path) -> Option<String> {
    static TMP_NONCE: AtomicU64 = AtomicU64::new(1);
    let out_file = icon_cache.join(cache_filename);
    if out_file.is_file() {
        return Some(out_file.display().to_string());
    }
    let (w, h, rgba) = extract_icon_rgba(exe_path)?;
    let png = encode_rgba_png(w, h, &rgba)?;
    let _ = std::fs::create_dir_all(icon_cache);
    let nonce = TMP_NONCE.fetch_add(1, Ordering::Relaxed);
    let tmp = icon_cache.join(format!("{cache_filename}.{}.{nonce}.tmp", std::process::id()));
    if std::fs::write(&tmp, &png).is_err() {
        let _ = std::fs::remove_file(&tmp);
        return None;
    }
    match std::fs::rename(&tmp, &out_file) {
        Ok(()) => Some(out_file.display().to_string()),
        Err(_) => {
            let _ = std::fs::remove_file(&tmp);
            out_file.is_file().then(|| out_file.display().to_string())
        }
    }
}

#[cfg(windows)]
fn extract_icon_rgba(path: &str) -> Option<(u32, u32, Vec<u8>)> {
    use windows_sys::Win32::Graphics::Gdi::{
        CreateCompatibleDC, DeleteDC, DeleteObject, GetDIBits, GetObjectW, BITMAP, BITMAPINFO, BITMAPINFOHEADER,
        BI_RGB, DIB_RGB_COLORS,
    };
    use windows_sys::Win32::UI::Shell::{SHGetFileInfoW, SHFILEINFOW, SHGFI_ICON, SHGFI_LARGEICON};
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        DestroyIcon, GetIconInfo, PrivateExtractIconsW, HICON, ICONINFO,
    };

    let normalized = path.replace('/', "\\");
    let wide: Vec<u16> = normalized.encode_utf16().chain(std::iter::once(0)).collect();

    // Prefer crisp HiDPI 64×64 / 48×48 icons directly from PE resources for `.exe` targets, falling back to
    // `SHGetFileInfoW` for `.lnk`, UWP WindowsApps aliases, and icons without native HiDPI PE entries.
    let mut hicon: HICON = std::ptr::null_mut();
    if normalized.to_ascii_lowercase().ends_with(".exe") {
        for size in [64i32, 48i32] {
            let mut candidate: HICON = std::ptr::null_mut();
            let mut icon_id: u32 = 0;
            let count = unsafe {
                PrivateExtractIconsW(wide.as_ptr(), 0, size, size, &mut candidate, &mut icon_id, 1, 0)
            };
            if count != 0 && count != u32::MAX && !candidate.is_null() {
                hicon = candidate;
                break;
            }
        }
    }
    if hicon.is_null() {
        let mut shfi: SHFILEINFOW = unsafe { std::mem::zeroed() };
        let ok = unsafe {
            SHGetFileInfoW(
                wide.as_ptr(),
                0,
                &mut shfi,
                std::mem::size_of::<SHFILEINFOW>() as u32,
                SHGFI_ICON | SHGFI_LARGEICON,
            )
        };
        if ok == 0 || shfi.hIcon.is_null() {
            return None;
        }
        hicon = shfi.hIcon;
    }

    let mut icon_info: ICONINFO = unsafe { std::mem::zeroed() };
    let got_info = unsafe { GetIconInfo(hicon, &mut icon_info) } != 0;
    unsafe { DestroyIcon(hicon) };
    if !got_info {
        return None;
    }

    let result = (|| {
        if icon_info.hbmColor.is_null() {
            return None;
        }
        let mut bmp: BITMAP = unsafe { std::mem::zeroed() };
        let got_bmp = unsafe {
            GetObjectW(
                icon_info.hbmColor as *mut _,
                std::mem::size_of::<BITMAP>() as i32,
                &mut bmp as *mut _ as *mut _,
            )
        };
        if got_bmp == 0 || bmp.bmWidth <= 0 || bmp.bmHeight <= 0 || bmp.bmWidth > 256 || bmp.bmHeight > 256 {
            return None;
        }
        let width = bmp.bmWidth as u32;
        let height = bmp.bmHeight as u32;
        let hdc = unsafe { CreateCompatibleDC(std::ptr::null_mut()) };
        if hdc.is_null() {
            return None;
        }
        let mut bmi: BITMAPINFO = unsafe { std::mem::zeroed() };
        bmi.bmiHeader = BITMAPINFOHEADER {
            biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
            biWidth: bmp.bmWidth,
            biHeight: -bmp.bmHeight, // top-down DIB
            biPlanes: 1,
            biBitCount: 32,
            biCompression: BI_RGB,
            ..Default::default()
        };
        let byte_len = (width as usize) * (height as usize) * 4;
        let mut bgra = vec![0u8; byte_len];
        let lines = unsafe {
            GetDIBits(
                hdc,
                icon_info.hbmColor,
                0,
                height,
                bgra.as_mut_ptr() as *mut _,
                &mut bmi,
                DIB_RGB_COLORS,
            )
        };
        if lines != height as i32 {
            unsafe { DeleteDC(hdc) };
            return None;
        }
        // Convert BGRA → RGBA; for legacy icons without an alpha channel, apply the Win32 AND mask (`hbmMask`) so
        // pure-black foreground pixels remain opaque while masked background pixels become transparent.
        let any_alpha = bgra.chunks_exact(4).any(|px| px[3] != 0);
        let mask_bgra = if !any_alpha && !icon_info.hbmMask.is_null() {
            let mut mask_bmp: BITMAP = unsafe { std::mem::zeroed() };
            let got_mask = unsafe {
                GetObjectW(
                    icon_info.hbmMask as *mut _,
                    std::mem::size_of::<BITMAP>() as i32,
                    &mut mask_bmp as *mut _ as *mut _,
                )
            };
            if got_mask != 0 && mask_bmp.bmWidth == bmp.bmWidth && mask_bmp.bmHeight == bmp.bmHeight {
                let mut mask_bmi: BITMAPINFO = unsafe { std::mem::zeroed() };
                mask_bmi.bmiHeader = BITMAPINFOHEADER {
                    biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                    biWidth: bmp.bmWidth,
                    biHeight: -bmp.bmHeight,
                    biPlanes: 1,
                    biBitCount: 32,
                    biCompression: BI_RGB,
                    ..Default::default()
                };
                let mut buf = vec![0u8; byte_len];
                let mask_lines = unsafe {
                    GetDIBits(
                        hdc,
                        icon_info.hbmMask,
                        0,
                        height,
                        buf.as_mut_ptr() as *mut _,
                        &mut mask_bmi,
                        DIB_RGB_COLORS,
                    )
                };
                (mask_lines == height as i32).then_some(buf)
            } else {
                None
            }
        } else {
            None
        };
        unsafe { DeleteDC(hdc) };

        for (i, px) in bgra.chunks_exact_mut(4).enumerate() {
            px.swap(0, 2); // B ↔ R
            if !any_alpha {
                if let Some(ref mask) = mask_bgra {
                    // In Win32 icon AND masks, 0 = opaque foreground, non-zero (0xFF) = transparent background.
                    px[3] = if mask[i * 4] == 0 { 255 } else { 0 };
                } else {
                    px[3] = if px[0] != 0 || px[1] != 0 || px[2] != 0 { 255 } else { 0 };
                }
            }
        }
        Some((width, height, bgra))
    })();

    unsafe {
        if !icon_info.hbmColor.is_null() {
            DeleteObject(icon_info.hbmColor as *mut _);
        }
        if !icon_info.hbmMask.is_null() {
            DeleteObject(icon_info.hbmMask as *mut _);
        }
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn filters_noise_exes_and_keeps_real_apps() {
        assert!(is_noise_exe("unins000.exe"));
        assert!(is_noise_exe("Uninstall.exe"));
        assert!(is_noise_exe("Update.exe"));
        assert!(is_noise_exe("crashpad_handler.exe"));
        assert!(is_noise_exe("vc_redist.x64.exe"));
        assert!(is_noise_exe("MyApp_updater.exe"));
        assert!(is_noise_exe("readme.txt"));

        assert!(!is_noise_exe("Code.exe"));
        assert!(!is_noise_exe("Spotify.exe"));
        assert!(!is_noise_exe("obs64.exe"));
        assert!(!is_noise_exe("wt.exe"));
        assert!(!is_noise_exe("Blender.exe"));
    }

    #[test]
    fn shortcut_name_filter_keeps_get_help_and_drops_noise_links() {
        assert!(!is_noise_shortcut_name("Get Help"));
        assert!(!is_noise_shortcut_name("Visual Studio Code"));
        assert!(!is_noise_shortcut_name("OBS Studio"));

        assert!(is_noise_shortcut_name("Uninstall DigUp"));
        assert!(is_noise_shortcut_name("App Readme"));
        assert!(is_noise_shortcut_name("7-Zip Help"));
        assert!(is_noise_shortcut_name("Python 3.12 Manuals"));
        assert!(is_noise_shortcut_name("User Manual"));
        assert!(is_noise_shortcut_name("Visit Website"));
        assert!(is_noise_shortcut_name("License"));
    }

    #[test]
    fn deduplicates_lnk_and_exe_preserving_aliases_and_nonzero_stats() {
        let lnk_zero_stats = AppEntry {
            name: "Visual Studio Code".into(),
            path: r"c:\users\me\appdata\local\programs\microsoft vs code\\code.exe".into(),
            launch_path: r"C:\Users\Me\AppData\Roaming\Microsoft\Windows\Start Menu\Programs\Visual Studio Code\Visual Studio Code.lnk".into(),
            aliases: vec!["Code".into()],
            source: "Start Menu".into(),
            icon_path: None,
            modified: 0,
            size: 0,
        };
        let exe_entry = AppEntry {
            name: "Code".into(),
            path: r"C:\Users\Me\AppData\Local\Programs\Microsoft VS Code\Code.exe".into(),
            launch_path: r"C:\Users\Me\AppData\Local\Programs\Microsoft VS Code\Code.exe".into(),
            aliases: vec!["code".into()],
            source: "Local Programs".into(),
            icon_path: None,
            modified: 100,
            size: 1000,
        };
        let merged = deduplicate_apps(vec![lnk_zero_stats, exe_entry]);
        assert_eq!(merged.len(), 1);
        assert_eq!(merged[0].name, "Visual Studio Code");
        assert!(merged[0].launch_path.ends_with(".lnk"));
        assert_eq!(merged[0].modified, 100);
        assert_eq!(merged[0].size, 1000);
        // Aliases must not contain duplicates of "Code".
        assert_eq!(merged[0].aliases.iter().filter(|a| a.eq_ignore_ascii_case("code")).count(), 1);
        assert!(score_app(&merged[0], "code").unwrap() > 0.85);
        assert!(score_app(&merged[0], "vsc").unwrap() > 0.75);
        assert!(score_app(&merged[0], "visual studio").unwrap() > 0.90);
    }

    #[test]
    fn score_app_guards_noise_tokens_and_supports_unicode_and_cross_field_tokens() {
        let app = AppEntry {
            name: "Visual Studio Code".into(),
            path: r"C:\Apps\Code.exe".into(),
            launch_path: r"C:\Apps\Code.exe".into(),
            aliases: vec!["vscode".into(), "editor".into()],
            source: "Start Menu".into(),
            icon_path: None,
            modified: 0,
            size: 0,
        };
        // "a b" / "v s" must not match arbitrary apps via 1-char substring or prefix.
        assert_eq!(score_app(&app, "a b"), None);
        assert_eq!(score_app(&app, "v s"), None);
        assert_eq!(score_app(&app, "is"), None);
        // Cross-field multi-token match across `name` + `aliases`.
        assert!(score_app(&app, "visual editor").is_some());

        // Non-ASCII app name & query.
        let unicode_app = AppEntry {
            name: "Über Editor".into(),
            path: r"C:\Apps\uber.exe".into(),
            launch_path: r"C:\Apps\uber.exe".into(),
            aliases: vec![],
            source: "Start Menu".into(),
            icon_path: None,
            modified: 0,
            size: 0,
        };
        assert!(score_app(&unicode_app, "über").unwrap() >= 0.90);
    }

    #[test]
    fn cleans_registry_icon_paths() {
        assert_eq!(clean_reg_exe_path(r#""C:\Program Files\App\app.exe",0"#), r"C:\Program Files\App\app.exe");
        assert_eq!(clean_reg_exe_path(r#""C:\Program Files\App\app.exe,0""#), r"C:\Program Files\App\app.exe");
        assert_eq!(clean_reg_exe_path(r#""C:\Program Files\App\app.exe,-101""#), r"C:\Program Files\App\app.exe");
        assert_eq!(clean_reg_exe_path(r#""C:\Program Files\App\app.exe" /silent --arg"#), r"C:\Program Files\App\app.exe");
        assert_eq!(clean_reg_exe_path(r"C:\Tools\foo.exe,-101"), r"C:\Tools\foo.exe");
        assert_eq!(clean_reg_exe_path(r"C:\Tools\foo.exe /arg"), r"C:\Tools\foo.exe");
        assert_eq!(clean_reg_exe_path(r#""C:\Tools\foo.exe""#), r"C:\Tools\foo.exe");
        assert_eq!(clean_reg_exe_path(r"C:\Program Files\My,App\foo.exe"), r"C:\Program Files\My,App\foo.exe");
    }

    #[test]
    fn decodes_pe_strings_from_unaligned_bytes() {
        let mut raw = vec![0xAAu8]; // force odd alignment at offset 1
        for unit in "OBS Studio\0".encode_utf16() {
            raw.extend_from_slice(&unit.to_le_bytes());
        }
        let unaligned = &raw[1..];
        assert_eq!((unaligned.as_ptr() as usize) % 2, 1);
        assert_eq!(decode_pe_string_bytes(unaligned, 64), Some("OBS Studio".into()));
        assert_eq!(read_unaligned_u16s(&[0x09, 0x04, 0xB0, 0x04], 2), vec![0x0409, 0x04B0]);
    }

    #[test]
    fn lnk_parser_guards_zero_offsets_joins_suffix_and_classifies_targets() {
        // Construct a minimal MS-SHLLINK with LinkInfo where base_off = 0x1C and suffix_off = 0 (must NOT read header!).
        let mut lnk = vec![0u8; 0x4C];
        lnk[0..4].copy_from_slice(&0x4Cu32.to_le_bytes());
        lnk[0x14..0x18].copy_from_slice(&0x02u32.to_le_bytes()); // HasLinkInfo
        let path_bytes = b"C:\\Apps\\Tool.exe\0";
        let link_info_header_size = 0x1Cu32;
        let link_info_size = link_info_header_size + path_bytes.len() as u32;
        let mut info = vec![0u8; link_info_header_size as usize];
        info[0..4].copy_from_slice(&link_info_size.to_le_bytes());
        info[4..8].copy_from_slice(&link_info_header_size.to_le_bytes());
        info[8..12].copy_from_slice(&0x01u32.to_le_bytes()); // VolumeIDAndLocalBasePath
        info[0x10..0x14].copy_from_slice(&link_info_header_size.to_le_bytes()); // LocalBasePathOffset
        info[0x18..0x1C].copy_from_slice(&0u32.to_le_bytes()); // CommonPathSuffixOffset = 0 (must be ignored!)
        info.extend_from_slice(path_bytes);
        lnk.extend_from_slice(&info);
        assert_eq!(parse_lnk_target_exe(&lnk), Some(r"C:\Apps\Tool.exe".into()));

        // ANSI LocalBasePath + non-empty CommonPathSuffix without trailing `\` must insert `\`.
        let mut split_ansi = vec![0u8; 0x4C];
        split_ansi[0..4].copy_from_slice(&0x4Cu32.to_le_bytes());
        split_ansi[0x14..0x18].copy_from_slice(&0x02u32.to_le_bytes());
        let base_a = b"C:\\Program Files\\App\0";
        let suffix_a = b"app.exe\0";
        let mut info_a = vec![0u8; 0x1C];
        let total_a = 0x1Cu32 + base_a.len() as u32 + suffix_a.len() as u32;
        info_a[0..4].copy_from_slice(&total_a.to_le_bytes());
        info_a[4..8].copy_from_slice(&0x1Cu32.to_le_bytes());
        info_a[8..12].copy_from_slice(&0x01u32.to_le_bytes());
        info_a[0x10..0x14].copy_from_slice(&0x1Cu32.to_le_bytes());
        info_a[0x18..0x1C].copy_from_slice(&(0x1Cu32 + base_a.len() as u32).to_le_bytes());
        info_a.extend_from_slice(base_a);
        info_a.extend_from_slice(suffix_a);
        split_ansi.extend_from_slice(&info_a);
        assert_eq!(parse_lnk_target_exe(&split_ansi), Some(r"C:\Program Files\App\app.exe".into()));

        // Unicode LocalBasePathUnicode + non-empty CommonPathSuffixUnicode must also insert `\`.
        let mut split_uni = vec![0u8; 0x4C];
        split_uni[0..4].copy_from_slice(&0x4Cu32.to_le_bytes());
        split_uni[0x14..0x18].copy_from_slice(&0x02u32.to_le_bytes());
        let base_u: Vec<u8> = "C:\\Program Files\\App\0".encode_utf16().flat_map(u16::to_le_bytes).collect();
        let suffix_u: Vec<u8> = "app.exe\0".encode_utf16().flat_map(u16::to_le_bytes).collect();
        let mut info_u = vec![0u8; 0x24];
        let total_u = 0x24u32 + base_u.len() as u32 + suffix_u.len() as u32;
        info_u[0..4].copy_from_slice(&total_u.to_le_bytes());
        info_u[4..8].copy_from_slice(&0x24u32.to_le_bytes());
        info_u[8..12].copy_from_slice(&0x01u32.to_le_bytes());
        info_u[0x1C..0x20].copy_from_slice(&0x24u32.to_le_bytes());
        info_u[0x20..0x24].copy_from_slice(&(0x24u32 + base_u.len() as u32).to_le_bytes());
        info_u.extend_from_slice(&base_u);
        info_u.extend_from_slice(&suffix_u);
        split_uni.extend_from_slice(&info_u);
        assert_eq!(parse_lnk_target_exe(&split_uni), Some(r"C:\Program Files\App\app.exe".into()));

        // Base offset 0 must be rejected (never reading LinkInfoSize header as path).
        let mut bad_base = lnk.clone();
        bad_base[0x4C + 0x10..0x4C + 0x14].copy_from_slice(&0u32.to_le_bytes());
        assert_eq!(parse_lnk_target_exe(&bad_base), None);

        // Non-exe local target classified as NonExe (not Virtual).
        let mut pdf_lnk = vec![0u8; 0x4C];
        pdf_lnk[0..4].copy_from_slice(&0x4Cu32.to_le_bytes());
        pdf_lnk[0x14..0x18].copy_from_slice(&0x02u32.to_le_bytes());
        let pdf_bytes = b"C:\\Docs\\Manual.pdf\0";
        let mut pdf_info = vec![0u8; 0x1C];
        pdf_info[0..4].copy_from_slice(&(0x1Cu32 + pdf_bytes.len() as u32).to_le_bytes());
        pdf_info[4..8].copy_from_slice(&0x1Cu32.to_le_bytes());
        pdf_info[8..12].copy_from_slice(&0x01u32.to_le_bytes());
        pdf_info[0x10..0x14].copy_from_slice(&0x1Cu32.to_le_bytes());
        pdf_info.extend_from_slice(pdf_bytes);
        pdf_lnk.extend_from_slice(&pdf_info);
        assert_eq!(parse_lnk_target(&pdf_lnk), LnkTarget::NonExe(r"C:\Docs\Manual.pdf".into()));
        assert_eq!(parse_lnk_target_exe(&pdf_lnk), None);

        // UWP-style shortcut without LinkInfo classified as Virtual.
        let mut uwp_lnk = vec![0u8; 0x4C];
        uwp_lnk[0..4].copy_from_slice(&0x4Cu32.to_le_bytes());
        assert_eq!(parse_lnk_target(&uwp_lnk), LnkTarget::Virtual);
    }

    #[test]
    fn icon_memo_uses_timed_backoff_and_prunes_orphaned_pngs() {
        let now = Instant::now();
        let failed = CachedIcon::failed_after(0, now);
        assert!(!failed.should_retry(now));
        assert!(failed.should_retry(now + Duration::from_secs(31)));
        let ready = CachedIcon::Ready("icon.png".into());
        assert!(!ready.should_retry(now + Duration::from_secs(999)));

        let dir = std::env::temp_dir().join(format!("digup-icon-prune-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let active_name = icon_cache_filename(r"C:\Apps\Keep.exe", 1, 2);
        let stale_name = icon_cache_filename(r"C:\Apps\Deleted.exe", 1, 2);
        let custom_name = "custom.png".to_string();
        std::fs::write(dir.join(&active_name), b"png").unwrap();
        std::fs::write(dir.join(&stale_name), b"png").unwrap();
        std::fs::write(dir.join(&custom_name), b"png").unwrap();

        let existing: HashSet<String> = [active_name.clone(), stale_name.clone(), custom_name.clone()].into();
        let active: HashSet<String> = [active_name.clone()].into();
        let removed = prune_orphaned_icons(&dir, &existing, &active);
        assert_eq!(removed, vec![stale_name.clone()]);
        assert!(dir.join(&active_name).is_file());
        assert!(!dir.join(&stale_name).exists());
        assert!(dir.join(&custom_name).is_file());
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn icon_cache_key_normalizes_slashes_and_invalidates_on_stat_change() {
        assert_eq!(
            icon_cache_filename("C:/Program Files/App/app.exe", 100, 2048),
            icon_cache_filename(r"c:\program files\\app\app.exe", 100, 2048)
        );
        assert_ne!(
            icon_cache_filename(r"C:\Apps\app.exe", 100, 2048),
            icon_cache_filename(r"C:\Apps\app.exe", 101, 2048)
        );
        assert_ne!(
            icon_cache_filename(r"C:\Apps\app.exe", 100, 2048),
            icon_cache_filename(r"C:\Apps\app.exe", 100, 4096)
        );
    }

    #[test]
    fn encodes_valid_png_signature_and_chunks() {
        let rgba = vec![255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255];
        let png = encode_rgba_png(2, 2, &rgba).expect("png");
        assert_eq!(&png[0..8], &[137, 80, 78, 71, 13, 10, 26, 10]);
        assert_eq!(&png[12..16], b"IHDR");
        assert_eq!(&png[png.len() - 8..png.len() - 4], b"IEND");
    }
}
