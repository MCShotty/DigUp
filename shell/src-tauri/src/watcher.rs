//! Watching the chosen folders: a change where indexing reads asks the index helper to sync, two seconds after the last
//! one (a camera import or an unzip is a burst of events); in code search's folders a minute after the code goes quiet
//! (ten at most), as on the Mac, so the code index doesn't follow every save. `notify` uses ReadDirectoryChangesW on Windows, inotify on
//! Linux, FSEvents on a Mac. Changes where the crawl never goes are passed over (the engine's `Rules.isWalked`): hidden
//! folders (a leading dot, or Windows' hidden flag, which AppData has), developer folders, `.noindex` folders, skipped
//! folders, and DigUp's own index. With a home folder chosen, other apps' caches would ask for a sync every few seconds.

use notify::{RecursiveMode, Watcher};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc};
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
    _watcher: Option<notify::RecommendedWatcher>,
    stopped: Arc<AtomicBool>,
}

impl Drop for FolderWatcher {
    fn drop(&mut self) {
        self.stopped.store(true, Ordering::SeqCst);
        self._watcher = None;
    }
}

impl FolderWatcher {
    /// Watches `folders` (less `skipped` inside them); `changed` runs on the watcher's own thread after each burst of
    /// changes: once nothing has changed for `quiet`, or `longest` after the burst began. Dropping it stops without
    /// firing a trailing `changed`.
    pub fn start(
        folders: &[PathBuf],
        skipped: Vec<PathBuf>,
        ignore: Option<PathBuf>,
        quiet: Duration,
        longest: Duration,
        code: bool,
        changed: impl Fn() + Send + 'static,
    ) -> FolderWatcher {
        let stopped = Arc::new(AtomicBool::new(false));
        let (sender, receiver) = mpsc::sync_channel::<()>(1);
        let roots = folders.to_vec();
        let ignore_norm = ignore.as_ref().map(|p| normalize_str(&p.to_string_lossy(), cfg!(windows)));
        let watcher = notify::recommended_watcher(move |result: notify::Result<notify::Event>| {
            let Ok(event) = result else { return };
            if event.kind.is_access() {
                return;
            }
            let ours = |path: &PathBuf| {
                ignore_norm.as_deref().is_some_and(|folder| {
                    path_is_under_norm(&normalize_str(&path.to_string_lossy(), cfg!(windows)), folder)
                })
            };
            // No paths: the system dropped events (an overflow), so anything may have changed.
            if event.paths.is_empty()
                || event.paths.iter().any(|path| !ours(path) && walked_with(path, &roots, &skipped, code, cfg!(windows)))
            {
                let _ = sender.try_send(());
            }
        });
        let mut watcher = match watcher {
            Ok(watcher) => watcher,
            Err(error) => {
                eprintln!("digup-shell: can't watch folders: {error}");
                return FolderWatcher { _watcher: None, stopped };
            }
        };
        for folder in folders {
            if let Err(error) = watcher.watch(folder, RecursiveMode::Recursive) {
                eprintln!("digup-shell: can't watch {}: {error}", folder.display());
            }
        }
        let thread_stopped = stopped.clone();
        std::thread::spawn(move || {
            run_debounce_loop(receiver, thread_stopped, quiet, longest, changed);
        });
        FolderWatcher { _watcher: Some(watcher), stopped }
    }
}

fn run_debounce_loop(
    receiver: mpsc::Receiver<()>,
    stopped: Arc<AtomicBool>,
    quiet: Duration,
    longest: Duration,
    changed: impl Fn(),
) {
    while receiver.recv().is_ok() {
        if stopped.load(Ordering::SeqCst) {
            return;
        }
        let began = Instant::now();
        loop {
            let remaining = longest.saturating_sub(began.elapsed());
            if remaining.is_zero() {
                break;
            }
            match receiver.recv_timeout(quiet.min(remaining)) {
                Ok(()) => continue,
                Err(mpsc::RecvTimeoutError::Timeout) => break,
                Err(mpsc::RecvTimeoutError::Disconnected) => return,
            }
        }
        if stopped.load(Ordering::SeqCst) {
            return;
        }
        // Drain any coalesced signal queued right at the boundary before running `changed`.
        while receiver.try_recv().is_ok() {}
        changed();
    }
}

/// Normalizes slashes, optional Windows `\\?\` prefix, trailing slashes (keeping `/` and `C:/`), and case when
/// `case_insensitive` is true.
fn normalize_str(path: &str, case_insensitive: bool) -> String {
    let mut s = path.replace('\\', "/");
    if let Some(rest) = s.strip_prefix("//?/") {
        s = rest.to_string();
    }
    while s.len() > 1 && s.ends_with('/') {
        let bytes = s.as_bytes();
        if bytes.len() == 3 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':' {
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

/// The crawl reads `path`: it's inside a chosen folder, and nothing on the way to it from there is skipped. A skipped
/// folder counts only inside the chosen folders that contain it (one chosen inside it is read whole).
fn walked_with(path: &Path, roots: &[PathBuf], skipped: &[PathBuf], code: bool, case_insensitive: bool) -> bool {
    let path_raw = path.to_string_lossy();
    let path_orig = normalize_str(&path_raw, false);
    let path_cmp = if case_insensitive { path_orig.to_ascii_lowercase() } else { path_orig.clone() };
    let skipped_norm: Vec<String> =
        skipped.iter().map(|s| normalize_str(&s.to_string_lossy(), case_insensitive)).collect();

    roots.iter().any(|root| {
        let root_raw = root.to_string_lossy();
        let root_orig = normalize_str(&root_raw, false);
        let root_cmp = if case_insensitive { root_orig.to_ascii_lowercase() } else { root_orig };
        if root_cmp.is_empty() {
            return false;
        }
        let below_start = if path_cmp == root_cmp {
            path_cmp.len()
        } else if root_cmp.ends_with('/') && path_cmp.starts_with(&root_cmp) {
            root_cmp.len()
        } else if path_cmp.starts_with(&root_cmp) && path_cmp.as_bytes().get(root_cmp.len()) == Some(&b'/') {
            root_cmp.len() + 1
        } else {
            return false;
        };
        let below = &path_orig[below_start..];
        let mut folder_fs = root.clone();
        let mut folder_norm = root_cmp;
        below.split('/').filter(|part| !part.is_empty()).all(|part| {
            folder_fs.push(part);
            if !folder_norm.ends_with('/') {
                folder_norm.push('/');
            }
            if case_insensitive {
                folder_norm.push_str(&part.to_ascii_lowercase());
            } else {
                folder_norm.push_str(part);
            }
            let is_dev = DEVELOPER_FOLDERS.iter().any(|&name| {
                if case_insensitive { part.eq_ignore_ascii_case(name) } else { part == name }
            });
            let is_code_skip = code
                && CODE_SKIPPED_FOLDERS.iter().any(|&name| {
                    if case_insensitive { part.eq_ignore_ascii_case(name) } else { part == name }
                });
            let is_noindex = if case_insensitive {
                part.to_ascii_lowercase().ends_with(".noindex")
            } else {
                part.ends_with(".noindex")
            };
            !(part.starts_with('.')
                || is_dev
                || is_code_skip
                || is_noindex
                || skipped_norm.iter().any(|s| s == &folder_norm)
                || hidden(&folder_fs))
        })
    })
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
            run_debounce_loop(rx, stopped, Duration::from_secs(5), Duration::from_secs(10), move || {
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
            run_debounce_loop(rx, stopped, Duration::from_millis(60), Duration::from_millis(120), move || {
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
}
