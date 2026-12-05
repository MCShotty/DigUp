//! Windows application discovery from `.exe` files, Start Menu `.lnk` shortcuts, and the Registry (`App Paths`,
//! `Uninstall`). Runs asynchronously on a background thread so startup stays instant, deduplicates apps by canonical
//! target path, reads PE `FileDescription`/`ProductName` for friendly titles, and caches native 32×32 `.exe` icons
//! as PNGs for the search panel and window.

#![cfg_attr(not(windows), allow(dead_code))]
use serde_json::{json, Value};
use std::collections::HashMap;
#[cfg(windows)]
use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::{Arc, RwLock};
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
    /// Cached PNG icon path (populated lazily on match/scan on Windows).
    pub icon_path: Option<String>,
    pub modified: u64,
    pub size: u64,
}

pub struct AppCatalog {
    entries: RwLock<Vec<AppEntry>>,
    icon_cache: PathBuf,
}

impl AppCatalog {
    pub fn new(icon_cache: PathBuf) -> Arc<Self> {
        Arc::new(Self {
            entries: RwLock::new(Vec::new()),
            icon_cache,
        })
    }

    pub fn icon_cache_dir(&self) -> &Path {
        &self.icon_cache
    }

    /// Scans all Windows app locations + user indexed folders in the background and swaps the catalog atomically.
    pub fn refresh_async(self: &Arc<Self>, extra_folders: Vec<String>, skipped: Vec<String>) {
        #[cfg(not(windows))]
        {
            let _ = (extra_folders, skipped);
        }
        #[cfg(windows)]
        {
            let catalog = self.clone();
            std::thread::spawn(move || {
                let discovered = discover_windows_apps(&extra_folders, &skipped, &catalog.icon_cache);
                if let Ok(mut guard) = catalog.entries.write() {
                    *guard = discovered;
                }
            });
        }
    }

    /// Instant in-memory search over discovered apps, strongest matches first.
    pub fn search(&self, query: &str, limit: usize) -> Vec<Value> {
        if limit == 0 {
            return Vec::new();
        }
        let guard = match self.entries.read() {
            Ok(g) => g,
            Err(_) => return Vec::new(),
        };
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

        scored
            .into_iter()
            .enumerate()
            .map(|(index, (score, entry))| {
                #[cfg(windows)]
                let icon = entry
                    .icon_path
                    .clone()
                    .or_else(|| ensure_icon_png(&entry.path, &self.icon_cache));
                #[cfg(not(windows))]
                let icon = entry.icon_path.clone();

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
    }
}

/// Scores an app against `query` using its friendly name and aliases (e.g. `.exe` stem).
pub fn score_app(entry: &AppEntry, query: &str) -> Option<f64> {
    let q = query.trim().to_ascii_lowercase();
    if q.len() < 2 {
        return None;
    }
    let name = entry.name.to_ascii_lowercase();
    let best_single = |candidate: &str, penalty: f64| -> Option<f64> {
        if candidate == q {
            return Some((1.0 - penalty).max(0.5));
        }
        if candidate.starts_with(&q) {
            return Some((0.95 - penalty).max(0.5));
        }
        let words: Vec<&str> = candidate
            .split(|c: char| !c.is_ascii_alphanumeric())
            .filter(|w| !w.is_empty())
            .collect();
        if words.iter().any(|w| *w == q) {
            return Some((0.90 - penalty).max(0.5));
        }
        if words.iter().any(|w| w.starts_with(&q)) {
            return Some((0.84 - penalty).max(0.5));
        }
        // Acronym match ("vsc" → "Visual Studio Code", "obs" → "OBS Studio").
        if words.len() >= 2 && q.len() >= 2 && q.len() <= words.len() {
            let acronym: String = words.iter().filter_map(|w| w.chars().next()).collect();
            if acronym.starts_with(&q) {
                return Some((0.82 - penalty).max(0.5));
            }
        }
        if candidate.contains(&q) && q.len() >= 3 {
            return Some((0.74 - penalty).max(0.5));
        }
        // Multi-token match across words.
        let tokens: Vec<&str> = q
            .split(|c: char| !c.is_ascii_alphanumeric())
            .filter(|t| !t.is_empty())
            .collect();
        if tokens.len() >= 2
            && tokens
                .iter()
                .all(|t| words.iter().any(|w| w.starts_with(t)) || candidate.contains(t))
        {
            return Some((0.82 - penalty).max(0.5));
        }
        None
    };

    let mut best = best_single(&name, 0.0);
    for alias in &entry.aliases {
        let lower = alias.to_ascii_lowercase();
        if let Some(s) = best_single(&lower, 0.03) {
            best = Some(best.map_or(s, |cur| cur.max(s)));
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

/// Merges candidate entries by canonicalized path (case-insensitive), keeping the best display name and all aliases.
pub fn deduplicate_apps(candidates: Vec<AppEntry>) -> Vec<AppEntry> {
    let mut by_key: HashMap<String, AppEntry> = HashMap::new();
    for entry in candidates {
        let key = entry.path.replace('/', "\\").to_ascii_lowercase();
        match by_key.get_mut(&key) {
            Some(existing) => {
                // Prefer Start Menu / Registry display names over raw folder scans.
                let prefer_new = source_priority(&entry.source) > source_priority(&existing.source)
                    || (source_priority(&entry.source) == source_priority(&existing.source)
                        && entry.name.len() > existing.name.len());
                if prefer_new {
                    let old_name = std::mem::replace(&mut existing.name, entry.name);
                    if !old_name.eq_ignore_ascii_case(&existing.name) {
                        existing.aliases.push(old_name);
                    }
                    existing.source = entry.source;
                    // Prefer `.lnk` launch_path from Start Menu when present so arguments/AUMIDs work.
                    if entry.launch_path.to_ascii_lowercase().ends_with(".lnk") {
                        existing.launch_path = entry.launch_path;
                    }
                } else if !entry.name.eq_ignore_ascii_case(&existing.name) {
                    existing.aliases.push(entry.name);
                }
                for alias in entry.aliases {
                    if !alias.eq_ignore_ascii_case(&existing.name)
                        && !existing.aliases.iter().any(|a| a.eq_ignore_ascii_case(&alias))
                    {
                        existing.aliases.push(alias);
                    }
                }
                if existing.icon_path.is_none() {
                    existing.icon_path = entry.icon_path;
                }
            }
            None => {
                by_key.insert(key, entry);
            }
        }
    }
    let mut out: Vec<AppEntry> = by_key.into_values().collect();
    out.sort_by(|a, b| a.name.to_ascii_lowercase().cmp(&b.name.to_ascii_lowercase()));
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

/// Best-effort pure-Rust parser for Windows `.lnk` (MS-SHLLINK) files to extract the local `.exe` target path
/// (without requiring COM initialization). Returns `None` for non-local/UWP/malformed links.
pub fn parse_lnk_target_exe(bytes: &[u8]) -> Option<String> {
    if bytes.len() < 0x4C {
        return None;
    }
    // HeaderSize == 0x4C, LinkCLSID == 00021401-0000-0000-C000-000000000046
    let header_size = u32::from_le_bytes(bytes[0..4].try_into().ok()?);
    if header_size != 0x4C {
        return None;
    }
    let flags = u32::from_le_bytes(bytes[0x14..0x18].try_into().ok()?);
    let has_link_target_id_list = (flags & 0x01) != 0;
    let has_link_info = (flags & 0x02) != 0;
    if !has_link_info {
        return None;
    }

    let mut pos = 0x4Cusize;
    if has_link_target_id_list {
        if pos + 2 > bytes.len() {
            return None;
        }
        let id_list_size = u16::from_le_bytes(bytes[pos..pos + 2].try_into().ok()?) as usize;
        pos = pos.checked_add(2)?.checked_add(id_list_size)?;
    }
    if pos + 0x1C > bytes.len() {
        return None;
    }
    let link_info_size = u32::from_le_bytes(bytes[pos..pos + 4].try_into().ok()?) as usize;
    let link_info_header_size = u32::from_le_bytes(bytes[pos + 4..pos + 8].try_into().ok()?) as usize;
    let link_info_flags = u32::from_le_bytes(bytes[pos + 8..pos + 12].try_into().ok()?);
    let end = pos.checked_add(link_info_size)?.min(bytes.len());
    // VolumeIDAndLocalBasePath == 0x01
    if (link_info_flags & 0x01) == 0 {
        return None;
    }
    // Prefer Unicode LocalBasePathOffsetUnicode when header >= 0x24.
    let path = if link_info_header_size >= 0x24 && pos + 0x24 <= end {
        let base_off = u32::from_le_bytes(bytes[pos + 0x1C..pos + 0x20].try_into().ok()?) as usize;
        let suffix_off = u32::from_le_bytes(bytes[pos + 0x20..pos + 0x24].try_into().ok()?) as usize;
        let base = read_utf16_nul(&bytes[pos..end], base_off)?;
        let suffix = read_utf16_nul(&bytes[pos..end], suffix_off).unwrap_or_default();
        format!("{base}{suffix}")
    } else {
        let base_off = u32::from_le_bytes(bytes[pos + 0x10..pos + 0x14].try_into().ok()?) as usize;
        let suffix_off = u32::from_le_bytes(bytes[pos + 0x18..pos + 0x1C].try_into().ok()?) as usize;
        let base = read_ascii_nul(&bytes[pos..end], base_off)?;
        let suffix = read_ascii_nul(&bytes[pos..end], suffix_off).unwrap_or_default();
        format!("{base}{suffix}")
    };
    if path.to_ascii_lowercase().ends_with(".exe") {
        Some(path)
    } else {
        None
    }
}

fn read_ascii_nul(slice: &[u8], offset: usize) -> Option<String> {
    if offset >= slice.len() {
        return None;
    }
    let tail = &slice[offset..];
    let len = tail.iter().position(|&b| b == 0).unwrap_or(tail.len());
    Some(String::from_utf8_lossy(&tail[..len]).into_owned())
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

#[cfg(windows)]
fn discover_windows_apps(extra_folders: &[String], skipped: &[String], icon_cache: &Path) -> Vec<AppEntry> {
    let _ = std::fs::create_dir_all(icon_cache);
    let mut candidates = Vec::new();
    let skipped_lower: Vec<String> = skipped.iter().map(|s| s.replace('/', "\\").to_ascii_lowercase()).collect();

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
        exe_roots.push((PathBuf::from(pf), 2, "Program Files".into()));
    }
    if let Ok(pf86) = std::env::var("ProgramFiles(x86)") {
        exe_roots.push((PathBuf::from(pf86), 2, "Program Files (x86)".into()));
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
        seen_roots.insert(root.display().to_string().to_ascii_lowercase());
    }
    for folder in extra_folders {
        let p = PathBuf::from(folder);
        let key = p.display().to_string().to_ascii_lowercase();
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
        let lower_stem = stem.to_ascii_lowercase();
        if lower_stem.contains("uninstall")
            || lower_stem.contains("readme")
            || lower_stem.contains("help")
            || lower_stem.contains("license")
            || lower_stem.contains("website")
            || lower_stem.contains("manual")
        {
            continue;
        }
        let target = std::fs::read(&path)
            .ok()
            .and_then(|bytes| parse_lnk_target_exe(&bytes))
            .filter(|t| Path::new(t).is_file());
        if let Some(ref exe) = target {
            if let Some(exe_name) = Path::new(exe).file_name().and_then(|n| n.to_str()) {
                if is_noise_exe(exe_name) {
                    continue;
                }
            }
        }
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
    let dir_lower = dir.display().to_string().replace('/', "\\").to_ascii_lowercase();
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
        let full = path.display().to_string();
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
            let exe = clean_reg_exe_path(&raw);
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
            let Some(display_name) = reg_read_string(root, &key_path, "DisplayName") else { continue };
            let display_name = display_name.trim().to_string();
            if display_name.is_empty() {
                continue;
            }
            let Some(raw_icon) = reg_read_string(root, &key_path, "DisplayIcon") else { continue };
            let exe = clean_reg_exe_path(&raw_icon);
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

/// Strips quotes and trailing icon index (e.g. `"C:\App\foo.exe",0` → `C:\App\foo.exe`).
pub fn clean_reg_exe_path(raw: &str) -> String {
    let trimmed = raw.trim();
    let without_idx = match trimmed.rfind(',') {
        Some(idx) if trimmed[idx + 1..].trim().chars().all(|c| c.is_ascii_digit() || c == '-') => {
            &trimmed[..idx]
        }
        _ => trimmed,
    };
    without_idx.trim().trim_matches('"').to_string()
}

#[cfg(windows)]
fn reg_enum_subkeys(root: windows_sys::Win32::System::Registry::HKEY, subkey: &str) -> Vec<String> {
    use windows_sys::Win32::Foundation::{ERROR_NO_MORE_ITEMS, ERROR_SUCCESS};
    use windows_sys::Win32::System::Registry::{RegCloseKey, RegEnumKeyExW, RegOpenKeyExW, HKEY, KEY_READ};
    let wide: Vec<u16> = subkey.encode_utf16().chain(std::iter::once(0)).collect();
    let mut hkey: HKEY = std::ptr::null_mut();
    let opened = unsafe { RegOpenKeyExW(root, wide.as_ptr(), 0, KEY_READ, &mut hkey) };
    if opened != ERROR_SUCCESS || hkey.is_null() {
        return Vec::new();
    }
    let mut names = Vec::new();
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
        if status == ERROR_SUCCESS {
            names.push(String::from_utf16_lossy(&buf[..len as usize]));
        }
    }
    unsafe { RegCloseKey(hkey) };
    names
}

#[cfg(windows)]
fn reg_read_string(
    root: windows_sys::Win32::System::Registry::HKEY,
    subkey: &str,
    value_name: &str,
) -> Option<String> {
    use windows_sys::Win32::Foundation::ERROR_SUCCESS;
    use windows_sys::Win32::System::Registry::{
        RegCloseKey, RegOpenKeyExW, RegQueryValueExW, HKEY, KEY_READ, REG_EXPAND_SZ, REG_SZ,
    };
    let sub_w: Vec<u16> = subkey.encode_utf16().chain(std::iter::once(0)).collect();
    let mut hkey: HKEY = std::ptr::null_mut();
    if unsafe { RegOpenKeyExW(root, sub_w.as_ptr(), 0, KEY_READ, &mut hkey) } != ERROR_SUCCESS || hkey.is_null() {
        return None;
    }
    let val_w: Vec<u16> = value_name.encode_utf16().chain(std::iter::once(0)).collect();
    let mut kind = 0u32;
    let mut size = 0u32;
    let first = unsafe {
        RegQueryValueExW(hkey, val_w.as_ptr(), std::ptr::null(), &mut kind, std::ptr::null_mut(), &mut size)
    };
    if first != ERROR_SUCCESS || size == 0 || (kind != REG_SZ && kind != REG_EXPAND_SZ) {
        unsafe { RegCloseKey(hkey) };
        return None;
    }
    let mut buf = vec![0u16; (size as usize / 2) + 1];
    let second = unsafe {
        RegQueryValueExW(
            hkey,
            val_w.as_ptr(),
            std::ptr::null(),
            &mut kind,
            buf.as_mut_ptr() as *mut u8,
            &mut size,
        )
    };
    unsafe { RegCloseKey(hkey) };
    if second != ERROR_SUCCESS {
        return None;
    }
    let len = buf.iter().position(|&c| c == 0).unwrap_or(buf.len());
    let mut text = String::from_utf16_lossy(&buf[..len]);
    if kind == REG_EXPAND_SZ {
        text = expand_env_vars(&text);
    }
    Some(text)
}

#[cfg(windows)]
fn expand_env_vars(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    let mut rest = input;
    while let Some(start) = rest.find('%') {
        out.push_str(&rest[..start]);
        let after = &rest[start + 1..];
        if let Some(end) = after.find('%') {
            let var = &after[..end];
            if !var.is_empty() {
                if let Ok(val) = std::env::var(var) {
                    out.push_str(&val);
                    rest = &after[end + 1..];
                    continue;
                }
            }
            out.push('%');
            out.push_str(var);
            out.push('%');
            rest = &after[end + 1..];
        } else {
            out.push('%');
            rest = after;
        }
    }
    out.push_str(rest);
    out
}

/// Reads `FileDescription` or `ProductName` from a Windows PE executable's version resource.
#[cfg(windows)]
fn pe_display_name(path: &Path) -> Option<String> {
    use windows_sys::Win32::Storage::FileSystem::{GetFileVersionInfoSizeW, GetFileVersionInfoW, VerQueryValueW};
    let wide: Vec<u16> = path.as_os_str().to_string_lossy().encode_utf16().chain(std::iter::once(0)).collect();
    let mut handle = 0u32;
    let size = unsafe { GetFileVersionInfoSizeW(wide.as_ptr(), &mut handle) };
    if size == 0 || size > 4 * 1024 * 1024 {
        return None;
    }
    let mut data = vec![0u8; size as usize];
    if unsafe { GetFileVersionInfoW(wide.as_ptr(), handle, size, data.as_mut_ptr() as *mut _) } == 0 {
        return None;
    }
    // Look up the first translation (lang, codepage) pair, falling back to US English UTF-16 (040904B0).
    let mut lang_cp = "040904B0".to_string();
    let trans_q: Vec<u16> = r"\VarFileInfo\Translation".encode_utf16().chain(std::iter::once(0)).collect();
    let mut trans_ptr: *mut core::ffi::c_void = std::ptr::null_mut();
    let mut trans_len = 0u32;
    if unsafe { VerQueryValueW(data.as_ptr() as *const _, trans_q.as_ptr(), &mut trans_ptr, &mut trans_len) } != 0
        && !trans_ptr.is_null()
        && trans_len >= 4
    {
        let pair = unsafe { std::slice::from_raw_parts(trans_ptr as *const u16, 2) };
        lang_cp = format!("{:04X}{:04X}", pair[0], pair[1]);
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
                && !ptr.is_null()
                && len > 1
            {
                let slice = unsafe { std::slice::from_raw_parts(ptr as *const u16, len as usize) };
                let nul = slice.iter().position(|&c| c == 0).unwrap_or(slice.len());
                let text = String::from_utf16_lossy(&slice[..nul]).trim().to_string();
                if text.len() >= 2 && !text.eq_ignore_ascii_case("application") {
                    return Some(text);
                }
            }
        }
    }
    None
}

/// Extracts the native 32×32 icon of `exe_path` into `<icon_cache>/<hash>.png` and returns its path.
#[cfg(windows)]
fn ensure_icon_png(exe_path: &str, icon_cache: &Path) -> Option<String> {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for byte in exe_path.to_ascii_lowercase().as_bytes() {
        hash ^= u64::from(*byte);
        hash = hash.wrapping_mul(0x0100_0000_01b3);
    }
    let out_file = icon_cache.join(format!("{hash:016x}.png"));
    if out_file.is_file() {
        return Some(out_file.display().to_string());
    }
    let (w, h, rgba) = extract_icon_rgba(exe_path)?;
    let png = encode_rgba_png(w, h, &rgba)?;
    let _ = std::fs::create_dir_all(icon_cache);
    let tmp = out_file.with_extension("png.new");
    if std::fs::write(&tmp, &png).is_ok() && std::fs::rename(&tmp, &out_file).is_ok() {
        return Some(out_file.display().to_string());
    }
    None
}

#[cfg(windows)]
fn extract_icon_rgba(path: &str) -> Option<(u32, u32, Vec<u8>)> {
    use windows_sys::Win32::Graphics::Gdi::{
        CreateCompatibleDC, DeleteDC, DeleteObject, GetDIBits, GetObjectW, BITMAP, BITMAPINFO, BITMAPINFOHEADER,
        BI_RGB, DIB_RGB_COLORS,
    };
    use windows_sys::Win32::UI::Shell::{SHGetFileInfoW, SHFILEINFOW, SHGFI_ICON, SHGFI_LARGEICON};
    use windows_sys::Win32::UI::WindowsAndMessaging::{DestroyIcon, GetIconInfo, ICONINFO};

    let wide: Vec<u16> = path.encode_utf16().chain(std::iter::once(0)).collect();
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

    let mut icon_info: ICONINFO = unsafe { std::mem::zeroed() };
    let got_info = unsafe { GetIconInfo(shfi.hIcon, &mut icon_info) } != 0;
    unsafe { DestroyIcon(shfi.hIcon) };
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
        let mut bgra = vec![0u8; (width as usize) * (height as usize) * 4];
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
        unsafe { DeleteDC(hdc) };
        if lines == 0 {
            return None;
        }
        // Convert BGRA → RGBA; if every alpha byte is 0 (legacy non-alpha icon), make non-black pixels opaque.
        let any_alpha = bgra.chunks_exact(4).any(|px| px[3] != 0);
        for px in bgra.chunks_exact_mut(4) {
            px.swap(0, 2); // B ↔ R
            if !any_alpha {
                px[3] = if px[0] != 0 || px[1] != 0 || px[2] != 0 { 255 } else { 0 };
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
    fn deduplicates_lnk_and_exe_preserving_aliases() {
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
        let lnk_entry = AppEntry {
            name: "Visual Studio Code".into(),
            path: r"c:\users\me\appdata\local\programs\microsoft vs code\code.exe".into(),
            launch_path: r"C:\Users\Me\AppData\Roaming\Microsoft\Windows\Start Menu\Programs\Visual Studio Code\Visual Studio Code.lnk".into(),
            aliases: vec!["Code".into()],
            source: "Start Menu".into(),
            icon_path: None,
            modified: 100,
            size: 1000,
        };
        let merged = deduplicate_apps(vec![exe_entry, lnk_entry]);
        assert_eq!(merged.len(), 1);
        assert_eq!(merged[0].name, "Visual Studio Code");
        assert!(merged[0].launch_path.ends_with(".lnk"));
        assert!(score_app(&merged[0], "code").unwrap() > 0.85);
        assert!(score_app(&merged[0], "vsc").unwrap() > 0.75);
        assert!(score_app(&merged[0], "visual studio").unwrap() > 0.90);
    }

    #[test]
    fn cleans_registry_icon_paths() {
        assert_eq!(clean_reg_exe_path(r#""C:\Program Files\App\app.exe",0"#), r"C:\Program Files\App\app.exe");
        assert_eq!(clean_reg_exe_path(r"C:\Tools\foo.exe,-101"), r"C:\Tools\foo.exe");
        assert_eq!(clean_reg_exe_path(r#""C:\Tools\foo.exe""#), r"C:\Tools\foo.exe");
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
