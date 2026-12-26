//! Watching the chosen folders: a change where indexing reads asks the index helper to sync, two seconds after the last
//! one (a camera import or an unzip is a burst of events); in code search's folders a minute after the code goes quiet
//! (ten at most), as on the Mac, so the code index doesn't follow every save. `notify` uses ReadDirectoryChangesW on Windows, inotify on
//! Linux, FSEvents on a Mac. Changes where the crawl never goes are passed over (the engine's `Rules.isWalked`): hidden
//! folders (a leading dot, or Windows' hidden flag, which AppData has), developer folders, `.noindex` folders, skipped
//! folders, and DigUp's own index. With a home folder chosen, other apps' caches would ask for a sync every few seconds.

use notify::event::{EventKind, ModifyKind};
use notify::{RecursiveMode, Watcher};
use std::collections::HashSet;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::time::{Duration, Instant};

/// Folders the crawl never walks into, by name: the engine's `Rules.skippedFolderNames`.
const DEVELOPER_FOLDERS: [&str; 8] =
    ["node_modules", "bower_components", "venv", "site-packages", "__pycache__", "DerivedData", "Pods", "Carthage"];

/// Additional build/vendored folders code search skips: the engine's `Rules.codeSkippedFolderNames`.
const CODE_SKIPPED_FOLDERS: [&str; 23] = [
    "vendor", "Vendor", "vendored", "third_party", "third-party", "thirdparty", "3rdparty", "external", "extern",
    "deps", "build", "Build", "dist", "out", "target", "obj", "coverage", "htmlcov", "generated", "__generated__",
    "wandb", "mlruns", "lightning_logs",
];

pub struct FolderWatcher {
    watcher: Arc<Mutex<Option<notify::RecommendedWatcher>>>,
    stopped: Arc<AtomicBool>,
}

impl Drop for FolderWatcher {
    fn drop(&mut self) {
        self.stopped.store(true, Ordering::SeqCst);
        let old = self.watcher.lock().unwrap_or_else(|e| e.into_inner()).take();
        drop(old);
    }
}

/// Pre-normalized & canonicalized filter built once at `FolderWatcher::start` so notify callbacks avoid per-event
/// allocations and correctly handle symlinked roots, DigUp's own directories, and excluded file extensions.
struct WatchFilter {
    roots: Vec<(String, PathBuf)>,
    skipped: HashSet<String>,
    ignore_dirs: Vec<String>,
    skip_types: HashSet<String>,
    code: bool,
    case_insensitive: bool,
}

impl WatchFilter {
    fn new(
        folders: &[PathBuf],
        skipped: &[PathBuf],
        ignore_dirs: &[PathBuf],
        skip_types: &[String],
        code: bool,
        case_insensitive: bool,
    ) -> WatchFilter {
        let mut seen_roots = HashSet::new();
        let mut roots = Vec::with_capacity(folders.len() * 2);
        let mut push_root = |path: PathBuf| {
            let norm = normalize_str(&path.to_string_lossy(), case_insensitive);
            if !norm.is_empty() && seen_roots.insert(norm.clone()) {
                roots.push((norm, path));
            }
        };
        for folder in folders {
            push_root(folder.clone());
            if let Ok(canon) = std::fs::canonicalize(folder) {
                push_root(canon);
            }
        }

        let mut skipped_set = HashSet::with_capacity(skipped.len() * 2);
        for skip in skipped {
            let norm = normalize_str(&skip.to_string_lossy(), case_insensitive);
            if !norm.is_empty() {
                skipped_set.insert(norm);
            }
            if let Ok(canon) = std::fs::canonicalize(skip) {
                let cnorm = normalize_str(&canon.to_string_lossy(), case_insensitive);
                if !cnorm.is_empty() {
                    skipped_set.insert(cnorm);
                }
            }
        }

        let mut ignore_seen = HashSet::new();
        let mut ignore_list = Vec::with_capacity(ignore_dirs.len() * 2);
        let mut push_ignore = |path: &Path| {
            let norm = normalize_str(&path.to_string_lossy(), case_insensitive);
            if !norm.is_empty() && ignore_seen.insert(norm.clone()) {
                ignore_list.push(norm);
            }
        };
        for dir in ignore_dirs {
            push_ignore(dir);
            if let Ok(canon) = std::fs::canonicalize(dir) {
                push_ignore(&canon);
            }
        }

        let skip_ext_set: HashSet<String> = skip_types
            .iter()
            .map(|ext| ext.trim().trim_start_matches('.').to_ascii_lowercase())
            .filter(|ext| !ext.is_empty())
            .collect();

        WatchFilter {
            roots,
            skipped: skipped_set,
            ignore_dirs: ignore_list,
            skip_types: skip_ext_set,
            code,
            case_insensitive,
        }
    }

    fn is_ignored_dir(&self, path_cmp: &str) -> bool {
        self.ignore_dirs.iter().any(|dir| path_is_under_norm(path_cmp, dir))
    }

    fn is_skipped_component(&self, part: &str) -> bool {
        if part.starts_with('.') {
            return true;
        }
        let is_dev = DEVELOPER_FOLDERS.iter().any(|&name| {
            if self.case_insensitive {
                part.eq_ignore_ascii_case(name)
            } else {
                part == name
            }
        });
        if is_dev {
            return true;
        }
        if self.code
            && CODE_SKIPPED_FOLDERS.iter().any(|&name| {
                if self.case_insensitive {
                    part.eq_ignore_ascii_case(name)
                } else {
                    part == name
                }
            })
        {
            return true;
        }
        if self.case_insensitive {
            part.to_ascii_lowercase().ends_with(".noindex")
        } else {
            part.ends_with(".noindex")
        }
    }

    fn should_skip_extension(&self, path: &Path) -> bool {
        if self.skip_types.is_empty() || path.is_dir() {
            return false;
        }
        path.extension()
            .and_then(|ext| ext.to_str())
            .is_some_and(|ext| self.skip_types.contains(&ext.to_ascii_lowercase()))
    }

    fn should_watch_path(&self, path: &Path) -> bool {
        let path_raw = path.to_string_lossy();
        let path_orig = normalize_str(&path_raw, false);
        let path_cmp = if self.case_insensitive {
            path_orig.to_ascii_lowercase()
        } else {
            path_orig.clone()
        };
        if self.is_ignored_dir(&path_cmp) || self.should_skip_extension(path) {
            return false;
        }
        self.roots.iter().any(|(root_cmp, root_fs)| {
            if root_cmp.is_empty() || self.skipped.contains(root_cmp) {
                return false;
            }
            let below_start = if path_cmp == *root_cmp {
                path_cmp.len()
            } else if root_cmp.ends_with('/') && path_cmp.starts_with(root_cmp.as_str()) {
                root_cmp.len()
            } else if path_cmp.starts_with(root_cmp.as_str()) && path_cmp.as_bytes().get(root_cmp.len()) == Some(&b'/') {
                root_cmp.len() + 1
            } else {
                return false;
            };
            let below = &path_orig[below_start..];
            let mut folder_fs = root_fs.clone();
            let mut folder_norm = root_cmp.clone();
            below.split('/').filter(|part| !part.is_empty()).all(|part| {
                folder_fs.push(part);
                if !folder_norm.ends_with('/') {
                    folder_norm.push('/');
                }
                if self.case_insensitive {
                    folder_norm.push_str(&part.to_ascii_lowercase());
                } else {
                    folder_norm.push_str(part);
                }
                !(self.is_skipped_component(part)
                    || self.skipped.contains(&folder_norm)
                    || hidden(&folder_fs))
            })
        })
    }

    /// Whether directory `dir` should be descended into and given an inotify watch on Linux.
    #[cfg_attr(not(any(target_os = "linux", test)), allow(dead_code))]
    fn should_descend_dir(&self, dir: &Path, is_root: bool) -> bool {
        let dir_cmp = normalize_str(&dir.to_string_lossy(), self.case_insensitive);
        if dir_cmp.is_empty() || self.is_ignored_dir(&dir_cmp) || self.skipped.contains(&dir_cmp) {
            return false;
        }
        if !is_root {
            if let Some(name) = dir.file_name().and_then(|n| n.to_str()) {
                if self.is_skipped_component(name) {
                    return false;
                }
            }
            if hidden(dir) || dir.join("CACHEDIR.TAG").is_file() {
                return false;
            }
        }
        true
    }
}

/// Ignores access events, metadata-only updates (atime feedback loops), and platform `Other` noise events.
fn should_ignore_event_kind(kind: &EventKind) -> bool {
    matches!(
        kind,
        EventKind::Access(_) | EventKind::Other | EventKind::Modify(ModifyKind::Metadata(_))
    )
}

/// Walks `roots` iteratively, skipping hidden/developer/code-skipped/`.noindex`/`CACHEDIR.TAG`/`skipped`/DigUp dirs,
/// returning all directories to watch with `RecursiveMode::NonRecursive` on Linux so `node_modules`/`.git`/`target`
/// never exhaust `fs.inotify.max_user_watches`.
#[cfg_attr(not(any(target_os = "linux", test)), allow(dead_code))]
fn walk_watchable_dirs(roots: &[PathBuf], filter: &WatchFilter, is_root_entry: bool) -> Vec<PathBuf> {
    let mut result = Vec::new();
    let mut stack: Vec<(PathBuf, bool)> = roots.iter().rev().cloned().map(|p| (p, is_root_entry)).collect();
    #[cfg(unix)]
    let mut visited: HashSet<(u64, u64)> = HashSet::new();

    while let Some((dir, is_root)) = stack.pop() {
        let is_watchable_dir = if is_root {
            dir.is_dir()
        } else {
            std::fs::symlink_metadata(&dir).is_ok_and(|meta| meta.file_type().is_dir())
        };
        if !is_watchable_dir || !filter.should_descend_dir(&dir, is_root) {
            continue;
        }
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            if let Ok(meta) = std::fs::metadata(&dir) {
                if !visited.insert((meta.dev(), meta.ino())) {
                    continue;
                }
            }
        }
        result.push(dir.clone());
        let Ok(entries) = std::fs::read_dir(&dir) else { continue };
        for entry in entries.flatten() {
            // Do not follow symlinks inside watched trees (matches `Crawler.swift` and prevents loops).
            let Ok(ft) = entry.file_type() else { continue };
            if ft.is_dir() {
                stack.push((entry.path(), false));
            }
        }
    }
    result
}

#[cfg(target_os = "linux")]
fn is_inotify_limit_error(error: &notify::Error) -> bool {
    matches!(error.kind, notify::ErrorKind::MaxFilesWatch)
        || matches!(&error.kind, notify::ErrorKind::Io(io) if io.raw_os_error() == Some(28))
}

#[cfg(target_os = "linux")]
fn watch_dirs_nonrecursive(
    watcher: &mut notify::RecommendedWatcher,
    dirs: &[PathBuf],
    limit_warned: &AtomicBool,
) {
    for dir in dirs {
        if let Err(error) = watcher.watch(dir, RecursiveMode::NonRecursive) {
            if is_inotify_limit_error(&error) {
                if !limit_warned.swap(true, Ordering::SeqCst) {
                    eprintln!(
                        "digup-shell: reached Linux inotify watch limit while watching {}: {error}",
                        dir.display()
                    );
                }
                break;
            }
            eprintln!("digup-shell: can't watch {}: {error}", dir.display());
        }
    }
}

impl FolderWatcher {
    /// Watches `folders` (less `skipped` inside them, ignoring DigUp's own `ignore_dirs` and `skip_types`); `changed`
    /// runs on the watcher's own thread after each burst of changes: once nothing has changed for `quiet`, or `longest`
    /// after the burst began. Dropping it stops without firing a trailing `changed`.
    pub fn start(
        folders: &[PathBuf],
        skipped: Vec<PathBuf>,
        ignore_dirs: Vec<PathBuf>,
        skip_types: Vec<String>,
        quiet: Duration,
        longest: Duration,
        code: bool,
        changed: impl Fn() + Send + 'static,
    ) -> FolderWatcher {
        let stopped = Arc::new(AtomicBool::new(false));
        let watcher_slot: Arc<Mutex<Option<notify::RecommendedWatcher>>> = Arc::new(Mutex::new(None));
        let (sender, receiver) = mpsc::sync_channel::<()>(1);
        #[cfg(target_os = "linux")]
        let (dir_tx, dir_rx) = mpsc::channel::<PathBuf>();

        let filter = Arc::new(WatchFilter::new(
            folders,
            &skipped,
            &ignore_dirs,
            &skip_types,
            code,
            cfg!(windows),
        ));
        let cb_filter = filter.clone();
        let watcher = notify::recommended_watcher(move |result: notify::Result<notify::Event>| {
            let Ok(event) = result else { return };
            if should_ignore_event_kind(&event.kind) {
                return;
            }
            // No paths: the system dropped events (an overflow), so anything may have changed.
            if event.paths.is_empty() {
                let _ = sender.try_send(());
                return;
            }
            let mut matched = false;
            #[cfg(target_os = "linux")]
            let may_add_dir = matches!(event.kind, EventKind::Create(_) | EventKind::Modify(ModifyKind::Name(_)));
            for path in &event.paths {
                if cb_filter.should_watch_path(path) {
                    matched = true;
                    #[cfg(target_os = "linux")]
                    if may_add_dir && std::fs::symlink_metadata(path).is_ok_and(|meta| meta.file_type().is_dir()) {
                        let _ = dir_tx.send(path.clone());
                    }
                }
            }
            if matched {
                let _ = sender.try_send(());
            }
        });
        let mut watcher = match watcher {
            Ok(watcher) => watcher,
            Err(error) => {
                eprintln!("digup-shell: can't watch folders: {error}");
                return FolderWatcher { watcher: watcher_slot, stopped };
            }
        };

        #[cfg(target_os = "linux")]
        let limit_warned = Arc::new(AtomicBool::new(false));
        #[cfg(target_os = "linux")]
        {
            let dirs = walk_watchable_dirs(folders, &filter, true);
            watch_dirs_nonrecursive(&mut watcher, &dirs, &limit_warned);
        }
        #[cfg(not(target_os = "linux"))]
        {
            for folder in folders {
                if let Err(error) = watcher.watch(folder, RecursiveMode::Recursive) {
                    eprintln!("digup-shell: can't watch {}: {error}", folder.display());
                }
            }
        }

        *watcher_slot.lock().unwrap_or_else(|e| e.into_inner()) = Some(watcher);

        let thread_stopped = stopped.clone();
        #[cfg(target_os = "linux")]
        let drain_new_dirs = {
            let slot = watcher_slot.clone();
            let filter = filter.clone();
            let warned = limit_warned.clone();
            move || {
                let mut added = Vec::new();
                while let Ok(dir) = dir_rx.try_recv() {
                    added.extend(walk_watchable_dirs(&[dir], &filter, false));
                }
                if !added.is_empty() {
                    if let Some(w) = slot.lock().unwrap_or_else(|e| e.into_inner()).as_mut() {
                        watch_dirs_nonrecursive(w, &added, &warned);
                    }
                }
            }
        };
        #[cfg(not(target_os = "linux"))]
        let drain_new_dirs = || {};

        std::thread::spawn(move || {
            run_debounce_loop(receiver, thread_stopped, quiet, longest, drain_new_dirs, changed);
        });
        FolderWatcher { watcher: watcher_slot, stopped }
    }
}

fn run_debounce_loop(
    receiver: mpsc::Receiver<()>,
    stopped: Arc<AtomicBool>,
    quiet: Duration,
    longest: Duration,
    on_event: impl Fn(),
    changed: impl Fn(),
) {
    while receiver.recv().is_ok() {
        if stopped.load(Ordering::SeqCst) {
            return;
        }
        on_event();
        let began = Instant::now();
        loop {
            let remaining = longest.saturating_sub(began.elapsed());
            if remaining.is_zero() {
                break;
            }
            match receiver.recv_timeout(quiet.min(remaining)) {
                Ok(()) => {
                    if stopped.load(Ordering::SeqCst) {
                        return;
                    }
                    on_event();
                    continue;
                }
                Err(mpsc::RecvTimeoutError::Timeout) => break,
                Err(mpsc::RecvTimeoutError::Disconnected) => return,
            }
        }
        if stopped.load(Ordering::SeqCst) {
            return;
        }
        // Drain any coalesced signal queued right at the boundary before running `changed`.
        while receiver.try_recv().is_ok() {}
        on_event();
        changed();
    }
}

/// Normalizes slashes, optional Windows `\\?\` / `\\?\UNC\` prefix, trailing slashes (keeping `/`, `//`, and `C:/`),
/// and case when `case_insensitive` is true.
fn normalize_str(path: &str, case_insensitive: bool) -> String {
    let mut s = path.replace('\\', "/");
    if let Some(rest) = s.strip_prefix("//?/") {
        if rest.len() >= 4 && rest[..4].eq_ignore_ascii_case("unc/") {
            s = format!("//{}", &rest[4..]);
        } else {
            s = rest.to_string();
        }
    }
    while s.len() > 1 && s.ends_with('/') {
        let bytes = s.as_bytes();
        if bytes.len() == 3 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':' {
            break;
        }
        if s == "//" {
            break;
        }
        s.pop();
    }
    if case_insensitive {
        s.to_ascii_lowercase()
    } else {
        s
    }
}

fn path_is_under_norm(path: &str, folder: &str) -> bool {
    if folder.is_empty() {
        return false;
    }
    if path == folder {
        return true;
    }
    if folder.ends_with('/') {
        path.starts_with(folder)
    } else {
        path.starts_with(folder) && path.as_bytes().get(folder.len()) == Some(&b'/')
    }
}

/// Platform-aware path equality (case-insensitive and separator-normalized on Windows).
pub fn same_path(a: &str, b: &str) -> bool {
    same_path_with(a, b, cfg!(windows))
}

fn same_path_with(a: &str, b: &str, case_insensitive: bool) -> bool {
    normalize_str(a, case_insensitive) == normalize_str(b, case_insensitive)
}

/// Platform-aware prefix check: `path` equals `folder` or is inside `folder`.
pub fn path_is_under(path: &str, folder: &str) -> bool {
    path_is_under_with(path, folder, cfg!(windows))
}

fn path_is_under_with(path: &str, folder: &str, case_insensitive: bool) -> bool {
    path_is_under_norm(&normalize_str(path, case_insensitive), &normalize_str(folder, case_insensitive))
}

/// Convenience helper for testing `WatchFilter` directly without touching real filesystem watchers.
#[cfg(test)]
fn walked_with(path: &Path, roots: &[PathBuf], skipped: &[PathBuf], code: bool, case_insensitive: bool) -> bool {
    WatchFilter::new(roots, skipped, &[], &[], code, case_insensitive).should_watch_path(path)
}

/// Windows' hidden flag; elsewhere a leading dot is the rule, checked above.
#[cfg(windows)]
fn hidden(path: &Path) -> bool {
    use std::os::windows::fs::MetadataExt;
    const FILE_ATTRIBUTE_HIDDEN: u32 = 0x2;
    std::fs::symlink_metadata(path).is_ok_and(|metadata| metadata.file_attributes() & FILE_ATTRIBUTE_HIDDEN != 0)
}

#[cfg(not(windows))]
fn hidden(_: &Path) -> bool {
    false
}

#[cfg(test)]
mod tests {
    use super::*;
    use notify::event::{AccessKind, CreateKind, DataChange, MetadataKind};
    use std::sync::atomic::AtomicUsize;

    #[test]
    fn walks_where_the_crawl_goes() {
        let home = PathBuf::from("/home/me");
        let roots = vec![home.clone(), home.join("Pictures/.private/shared")];
        let skipped = vec![home.join("Music"), home.join("Music/Mixes")];
        let read = |path: &str| walked_with(&home.join(path), &roots, &skipped, false, false);
        assert!(read("Documents/notes.md"));
        assert!(!read(".cache/thumbnails/x.png"));
        assert!(!read("code/app/node_modules/pkg/index.js"));
        assert!(!read("Archive.noindex/old.pdf"));
        assert!(!read("Music/song.mp3"));
        assert!(!read("Music/Mixes/one.mp3"));
        // A folder chosen inside a hidden or skipped one is read whole.
        assert!(read("Pictures/.private/shared/photo.jpg"));
        assert!(!walked_with(&PathBuf::from("/elsewhere/file.txt"), &roots, &skipped, false, false));

        // Code watcher skips build/vendored folders like target/ and dist/.
        assert!(!walked_with(&home.join("repo/target/debug/app"), &roots, &skipped, true, false));
        assert!(!walked_with(&home.join("repo/dist/bundle.js"), &roots, &skipped, true, false));
        assert!(walked_with(&home.join("repo/src/main.rs"), &roots, &skipped, true, false));
    }

    #[test]
    fn root_itself_in_skipped_is_excluded_and_skip_types_and_ignore_dirs_work() {
        let root = PathBuf::from("/workspace");
        let skipped = vec![root.clone()];
        assert!(!walked_with(&root.join("note.txt"), &[root.clone()], &skipped, false, false));

        let filter = WatchFilter::new(
            &[PathBuf::from("/home/me")],
            &[],
            &[
                PathBuf::from("/home/me/.local/share/digup/index"),
                PathBuf::from("/home/me/digup-logs"),
            ],
            &["heic".into(), ".TMP".into()],
            false,
            false,
        );
        assert!(!filter.should_watch_path(Path::new("/home/me/digup-logs/index.log")));
        assert!(!filter.should_watch_path(Path::new("/home/me/Photos/IMG_01.HEIC")));
        assert!(!filter.should_watch_path(Path::new("/home/me/Docs/draft.tmp")));
        assert!(filter.should_watch_path(Path::new("/home/me/Docs/report.pdf")));
    }

    #[test]
    fn ignores_access_metadata_and_other_event_kinds() {
        assert!(should_ignore_event_kind(&EventKind::Access(AccessKind::Any)));
        assert!(should_ignore_event_kind(&EventKind::Modify(ModifyKind::Metadata(MetadataKind::AccessTime))));
        assert!(should_ignore_event_kind(&EventKind::Other));
        assert!(!should_ignore_event_kind(&EventKind::Create(CreateKind::File)));
        assert!(!should_ignore_event_kind(&EventKind::Modify(ModifyKind::Data(DataChange::Content))));
    }

    #[test]
    fn walk_watchable_dirs_skips_noise_and_cachedir_tag() {
        let base = std::env::temp_dir().join(format!("digup-watch-walk-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        for sub in [
            "docs/sub",
            "docs/node_modules/pkg",
            "docs/.git/objects",
            "docs/Archive.noindex/old",
            "docs/cached_dir/inner",
            "docs/skipped_dir/sub",
            "docs/target/debug",
            "logs/nested",
        ] {
            std::fs::create_dir_all(base.join(sub)).unwrap();
        }
        std::fs::write(base.join("docs/cached_dir/CACHEDIR.TAG"), "Signature: 8a477f597d28d172789f06886806bc55\n").unwrap();

        let filter = WatchFilter::new(
            &[base.join("docs")],
            &[base.join("docs/skipped_dir")],
            &[base.join("logs")],
            &[],
            true,
            false,
        );
        let dirs = walk_watchable_dirs(&[base.join("docs")], &filter, true);
        assert!(dirs.contains(&base.join("docs")));
        assert!(dirs.contains(&base.join("docs/sub")));
        assert!(!dirs.iter().any(|d| d.to_string_lossy().contains("node_modules")));
        assert!(!dirs.iter().any(|d| d.to_string_lossy().contains(".git")));
        assert!(!dirs.iter().any(|d| d.to_string_lossy().contains(".noindex")));
        assert!(!dirs.iter().any(|d| d.to_string_lossy().contains("cached_dir")));
        assert!(!dirs.iter().any(|d| d.to_string_lossy().contains("skipped_dir")));
        assert!(!dirs.iter().any(|d| d.to_string_lossy().contains("target")));
        let _ = std::fs::remove_dir_all(&base);
    }

    #[cfg(unix)]
    #[test]
    fn filter_matches_canonical_symlinked_root() {
        let base = std::env::temp_dir().join(format!("digup-watch-symlink-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        let real_root = base.join("real_docs");
        let link_root = base.join("link_docs");
        std::fs::create_dir_all(&real_root).unwrap();
        std::os::unix::fs::symlink(&real_root, &link_root).unwrap();

        let filter = WatchFilter::new(&[link_root.clone()], &[], &[], &[], false, false);
        let real_file = std::fs::canonicalize(&real_root).unwrap().join("note.md");
        assert!(filter.should_watch_path(&real_file));
        assert!(filter.should_watch_path(&link_root.join("note.md")));

        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn windows_case_insensitive_and_slash_normalized_matching() {
        let roots = vec![PathBuf::from(r"C:\Users\Alice\Documents")];
        let skipped = vec![PathBuf::from(r"c:/users/alice/documents/Private")];
        assert!(walked_with(
            Path::new(r"c:\users\alice\documents\Notes\todo.md"),
            &roots,
            &skipped,
            false,
            true
        ));
        assert!(!walked_with(
            Path::new(r"C:\Users\Alice\Documents\private\secret.txt"),
            &roots,
            &skipped,
            false,
            true
        ));
        assert!(same_path_with(r"C:\Users\Alice\", "c:/users/alice", true));
        assert!(path_is_under_with(r"c:\users\alice\docs\a.pdf", r"C:\Users\Alice", true));
        assert!(!path_is_under_with(r"C:\Users\Alice2\a.pdf", r"C:\Users\Alice", true));
        assert!(path_is_under_with(r"D:\photo.jpg", r"D:\", true));
    }

    #[test]
    fn debounce_does_not_fire_on_channel_disconnect() {
        let (tx, rx) = mpsc::sync_channel::<()>(1);
        let stopped = Arc::new(AtomicBool::new(false));
        let fires = Arc::new(AtomicUsize::new(0));
        let fires_clone = fires.clone();
        let handle = std::thread::spawn(move || {
            run_debounce_loop(rx, stopped, Duration::from_secs(5), Duration::from_secs(10), || {}, move || {
                fires_clone.fetch_add(1, Ordering::SeqCst);
            });
        });
        tx.send(()).unwrap();
        std::thread::sleep(Duration::from_millis(20));
        drop(tx); // simulate dropping FolderWatcher mid-quiet-window
        handle.join().unwrap();
        assert_eq!(fires.load(Ordering::SeqCst), 0);
    }

    #[test]
    fn debounce_respects_longest_bound_under_continuous_events() {
        let (tx, rx) = mpsc::sync_channel::<()>(1);
        let stopped = Arc::new(AtomicBool::new(false));
        let fires = Arc::new(AtomicUsize::new(0));
        let fires_clone = fires.clone();
        let handle = std::thread::spawn(move || {
            run_debounce_loop(rx, stopped, Duration::from_millis(60), Duration::from_millis(120), || {}, move || {
                fires_clone.fetch_add(1, Ordering::SeqCst);
            });
        });
        // Send events every 20 ms for 200 ms: quiet (60 ms) never expires, so longest (120 ms) must fire.
        for _ in 0..10 {
            let _ = tx.try_send(());
            std::thread::sleep(Duration::from_millis(20));
        }
        drop(tx);
        handle.join().unwrap();
        assert!(fires.load(Ordering::SeqCst) >= 1);
    }

    #[test]
    fn windows_verbatim_unc_paths_normalize_case_insensitively() {
        assert_eq!(normalize_str(r"\\?\UNC\Server\Share\Docs\", true), "//server/share/docs");
        assert_eq!(normalize_str(r"\\?\unc\SERVER\Share\Docs", true), "//server/share/docs");
        assert_eq!(normalize_str(r"\\server\share\docs", true), "//server/share/docs");
        assert!(same_path_with(r"\\?\UNC\FileSrv\Team\Reports\", r"\\filesrv\team\reports", true));
        assert!(path_is_under_with(r"\\?\UNC\FileSrv\Team\Reports\q1.pdf", r"\\filesrv\team", true));
        assert_eq!(normalize_str(r"\\?\C:\Users\Alice\", true), "c:/users/alice");
        assert_eq!(normalize_str(r"\\?\D:\", true), "d:/");
    }

    #[cfg(unix)]
    #[test]
    fn walk_watchable_dirs_does_not_follow_non_root_directory_symlinks() {
        let base = std::env::temp_dir().join(format!("digup-watch-nonsym-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        let root = base.join("root");
        let outside = base.join("outside");
        let outside_sub = outside.join("nested");
        std::fs::create_dir_all(&root).unwrap();
        std::fs::create_dir_all(&outside_sub).unwrap();
        let link_inside = root.join("link_out");
        std::os::unix::fs::symlink(&outside, &link_inside).unwrap();

        let filter = WatchFilter::new(&[root.clone()], &[], &[], &[], false, false);
        // Queuing a newly created directory symlink as a non-root entry must NOT watch it or its target.
        let dirs = walk_watchable_dirs(&[link_inside.clone()], &filter, false);
        assert!(dirs.is_empty(), "non-root directory symlink should not be followed: {dirs:?}");

        // Root walk also skips the child symlink.
        let root_dirs = walk_watchable_dirs(&[root.clone()], &filter, true);
        assert!(root_dirs.contains(&root));
        assert!(!root_dirs.contains(&link_inside));
        assert!(!root_dirs.contains(&outside));

        // A symlinked root itself (is_root = true) IS still watched.
        let root_link = base.join("root_link");
        std::os::unix::fs::symlink(&root, &root_link).unwrap();
        let sym_filter = WatchFilter::new(&[root_link.clone()], &[], &[], &[], false, false);
        let sym_dirs = walk_watchable_dirs(&[root_link.clone()], &sym_filter, true);
        assert!(sym_dirs.contains(&root_link));

        let _ = std::fs::remove_dir_all(&base);
    }
}
