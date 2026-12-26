//! Starting programs outside DigUp: a result's app, the file manager, a code editor. From the Linux AppImage they must
//! not inherit the launcher's environment: AppRun puts the bundled libraries first on LD_LIBRARY_PATH and its hooks
//! set the bundled GTK and GStreamer up, which is right for DigUp and wrong for anything else. A viewer linking a
//! newer glib than the bundled one dies on that library path (Evince on Arch), and GTK_THEME would force Adwaita on
//! every app opened from here. DigUp's own helpers keep the environment (helper.rs).

use std::ffi::OsStr;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

/// A command for a program outside DigUp. From the AppImage (`APPDIR` set), the entries AppRun and its hooks put
/// under the AppImage come off every list it changed, a list left empty goes, and its plain settings & AppImage
/// runtime markers go.
pub fn outside(program: impl AsRef<OsStr>) -> Command {
    let command = Command::new(program);
    #[cfg(target_os = "linux")]
    let command = without_appimage(command);
    command
}

#[cfg(target_os = "linux")]
fn without_appimage(mut command: Command) -> Command {
    let Ok(appdir) = std::env::var("APPDIR") else { return command };
    if appdir.trim_end_matches('/').is_empty() {
        return command;
    }
    for name in LISTS_APPRUN_CHANGES {
        if let Ok(value) = std::env::var(name) {
            match without(&value, &appdir) {
                kept if kept.is_empty() => {
                    command.env_remove(name);
                }
                kept => {
                    command.env(name, kept);
                }
            }
        }
    }
    for name in SETTINGS_APPRUN_MAKES {
        command.env_remove(name);
    }
    command
}

/// The colon-separated lists AppImageKit's AppRun and linuxdeploy's GTK and GStreamer hooks prepend to or set
/// (`$APPDIR/usr/lib` on the library path first of all).
#[cfg(target_os = "linux")]
const LISTS_APPRUN_CHANGES: [&str; 16] = [
    "LD_LIBRARY_PATH", "PATH", "XDG_DATA_DIRS", "PYTHONPATH", "PERLLIB", "QT_PLUGIN_PATH", "GSETTINGS_SCHEMA_DIR",
    "GTK_DATA_PREFIX", "GI_TYPELIB_PATH", "GIO_MODULE_DIR", "GTK_EXE_PREFIX", "GTK_PATH", "GTK_IM_MODULE_FILE",
    "GDK_PIXBUF_MODULE_FILE", "GST_PLUGIN_SYSTEM_PATH_1_0", "GST_PLUGIN_PATH_1_0",
];
/// What the hooks and AppImage runtime set outright, not path lists: the theme, GStreamer scanner settings, and the
/// AppImage runtime markers themselves so launched child apps never inherit DigUp's AppImage context.
#[cfg(target_os = "linux")]
const SETTINGS_APPRUN_MAKES: [&str; 8] = [
    "GTK_THEME",
    "GST_REGISTRY_REUSE_PLUGIN_SCANNER",
    "GST_PLUGIN_SCANNER_1_0",
    "GST_PTP_HELPER_1_0",
    "APPDIR",
    "APPIMAGE",
    "ARGV0",
    "OWD",
];

/// `list` (colon-separated) without the entries under `appdir`.
#[cfg(any(target_os = "linux", test))]
pub fn without(list: &str, appdir: &str) -> String {
    let appdir = appdir.trim_end_matches('/');
    if appdir.is_empty() {
        return list.to_string();
    }
    let prefix = format!("{appdir}/");
    list.split(':')
        .filter(|entry| !entry.is_empty() && *entry != appdir && !entry.starts_with(&prefix))
        .collect::<Vec<_>>()
        .join(":")
}

/// Single lazy reaper thread for detached Unix child processes so launching apps never leaks one OS thread per app,
/// using exponential backoff (250 ms → 5 s) while long-lived GUI apps remain open.
#[cfg(not(windows))]
fn reap_later(child: std::process::Child) {
    use std::process::Child;
    use std::sync::{Arc, Condvar, Mutex, OnceLock};
    use std::time::Duration;

    const MIN_POLL_MS: u64 = 250;
    const MAX_POLL_MS: u64 = 5_000;

    static REAPER: OnceLock<Arc<(Mutex<Vec<Child>>, Condvar)>> = OnceLock::new();
    let state = REAPER.get_or_init(|| {
        let shared = Arc::new((Mutex::new(Vec::<Child>::new()), Condvar::new()));
        let worker = shared.clone();
        let _ = std::thread::Builder::new().name("digup-reaper".into()).spawn(move || {
            let (lock, cv) = &*worker;
            let mut children = lock.lock().unwrap_or_else(|e| e.into_inner());
            let mut delay_ms = MIN_POLL_MS;
            loop {
                while children.is_empty() {
                    delay_ms = MIN_POLL_MS;
                    children = cv.wait(children).unwrap_or_else(|e| e.into_inner());
                }
                let before = children.len();
                children.retain_mut(|child| matches!(child.try_wait(), Ok(None)));
                if children.is_empty() {
                    delay_ms = MIN_POLL_MS;
                    continue;
                }
                if children.len() < before {
                    delay_ms = MIN_POLL_MS;
                }
                let prev_len = children.len();
                let (guard, wait_res) = cv
                    .wait_timeout(children, Duration::from_millis(delay_ms))
                    .unwrap_or_else(|e| e.into_inner());
                children = guard;
                if !wait_res.timed_out() || children.len() != prev_len {
                    delay_ms = MIN_POLL_MS;
                } else {
                    delay_ms = delay_ms.saturating_mul(2).min(MAX_POLL_MS);
                }
            }
        });
        shared
    });
    let (lock, cv) = &**state;
    lock.lock().unwrap_or_else(|e| e.into_inner()).push(child);
    cv.notify_one();
}

/// Starts `program` with `args`, without waiting for it: an editor's command line hands the file over and ends, an
/// app that is its own program (a PDF viewer) stays; either way it's reaped when it ends without leaking threads.
pub fn start(program: &Path, args: &[String]) -> std::io::Result<()> {
    let mut command = outside(program);
    command.args(args).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null());
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        command.creation_flags(0x0800_0000); // CREATE_NO_WINDOW: a .cmd would otherwise flash a console
        let _child = command.spawn()?;
        return Ok(());
    }
    #[cfg(not(windows))]
    {
        let child = command.spawn()?;
        reap_later(child);
        Ok(())
    }
}

#[cfg(any(windows, test))]
fn is_windows_uri(target: &str) -> bool {
    let lower = target.to_ascii_lowercase();
    lower.starts_with("ms-settings:") || lower.starts_with("shell:")
}

#[cfg(any(windows, test))]
fn normalize_windows_path(target: &str) -> String {
    if is_windows_uri(target) {
        target.to_string()
    } else {
        target.replace('/', "\\")
    }
}

#[cfg(any(target_os = "linux", test))]
fn is_uri_scheme(target: &str) -> bool {
    let Some((scheme, _)) = target.split_once(':') else { return false };
    scheme.len() >= 2
        && scheme.as_bytes()[0].is_ascii_alphabetic()
        && scheme
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'-' | b'.'))
        && target[scheme.len()..].starts_with("://")
}

#[cfg(target_os = "linux")]
fn open_linux_target(target: &str) -> Result<(), String> {
    if start(Path::new("xdg-open"), &[target.to_string()]).is_ok() {
        return Ok(());
    }
    start(Path::new("gio"), &["open".to_string(), target.to_string()])
        .map_err(|error| format!("couldn't open {target}: {error}"))
}

/// Resolves the directory to open for `open_folder`: the directory itself if `path` is a directory, otherwise its
/// parent directory if that parent exists.
fn resolve_folder_target(path: &str) -> Result<PathBuf, String> {
    #[cfg(windows)]
    let candidate = PathBuf::from(normalize_windows_path(path));
    #[cfg(not(windows))]
    let candidate = PathBuf::from(path);

    if candidate.is_dir() {
        return Ok(candidate);
    }
    if let Some(parent) = candidate.parent().filter(|dir| !dir.as_os_str().is_empty() && dir.is_dir()) {
        return Ok(parent.to_path_buf());
    }
    Err(format!("folder doesn't exist: {path}"))
}

/// Opens `path` in its default app (or launches a Windows `ms-settings:`/`shell:` URI, `.exe`, `.lnk`, `.msc`, `.cpl`).
/// On Linux through `xdg-open` / `gio open` started here (so the AppImage environment is never leaked); on Windows via
/// `ShellExecuteW` for URIs/apps/tools and backslash-normalized paths for documents/folders.
#[cfg_attr(target_os = "linux", allow(unused_variables))]
pub fn open(app: &tauri::AppHandle, path: &str) -> Result<(), String> {
    #[cfg(windows)]
    {
        if let Some(result) = shell_execute_open(path) {
            return result;
        }
        let normalized = normalize_windows_path(path);
        use tauri_plugin_opener::OpenerExt;
        return app.opener().open_path(&normalized, None::<&str>).map_err(|error| error.to_string());
    }
    #[cfg(target_os = "linux")]
    {
        if !is_uri_scheme(path) && !Path::new(path).exists() {
            return Err(format!("file no longer exists: {path}"));
        }
        open_linux_target(path)
    }
    #[cfg(not(any(windows, target_os = "linux")))]
    {
        use tauri_plugin_opener::OpenerExt;
        app.opener().open_path(path, None::<&str>).map_err(|error| error.to_string())
    }
}

/// Opens a directory in the system file manager (or the parent directory if `path` points to a file).
pub fn open_folder(path: &str) -> Result<(), String> {
    let folder = resolve_folder_target(path)?;
    let target = folder.to_string_lossy().into_owned();
    #[cfg(windows)]
    {
        shell_execute_path(&target, false)
    }
    #[cfg(target_os = "linux")]
    {
        open_linux_target(&target)
    }
    #[cfg(target_os = "macos")]
    {
        start(Path::new("open"), &[target]).map_err(|error| error.to_string())
    }
    #[cfg(not(any(windows, target_os = "linux", target_os = "macos")))]
    {
        let _ = target;
        Err("open_folder is not supported on this platform".into())
    }
}

#[cfg(any(windows, test))]
fn should_shell_execute(target: &str) -> bool {
    let lower = target.to_ascii_lowercase();
    lower.starts_with("ms-settings:")
        || lower.starts_with("shell:")
        || lower.ends_with(".exe")
        || lower.ends_with(".lnk")
        || lower.ends_with(".msc")
        || lower.ends_with(".cpl")
}

#[cfg(any(windows, test))]
fn shell_execute_uses_parent_dir(target: &str) -> bool {
    let lower = target.to_ascii_lowercase();
    !lower.starts_with("ms-settings:") && !lower.starts_with("shell:") && !lower.ends_with(".lnk")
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

#[cfg(windows)]
fn shell_execute_path(target: &str, use_parent_dir: bool) -> Result<(), String> {
    use windows_sys::Win32::UI::Shell::ShellExecuteW;
    use windows_sys::Win32::UI::WindowsAndMessaging::SW_SHOWNORMAL;

    let _com = StaComGuard::enter();
    let normalized = normalize_windows_path(target);
    let file: Vec<u16> = normalized.encode_utf16().chain(std::iter::once(0)).collect();
    let work_dir: Option<Vec<u16>> = if use_parent_dir {
        Path::new(&normalized)
            .parent()
            .filter(|dir| dir.is_dir())
            .map(|dir| dir.as_os_str().to_string_lossy().encode_utf16().chain(std::iter::once(0)).collect())
    } else {
        None
    };
    let dir_ptr = work_dir.as_ref().map_or(std::ptr::null(), |v| v.as_ptr());
    // Pass NULL verb so Windows uses the target's default verb (respecting custom verbs, `.lnk` properties, and UAC
    // manifests) and NULL lpDirectory for `.lnk`/URIs/folders so shortcuts keep their own Working Directory.
    let res = unsafe {
        ShellExecuteW(
            std::ptr::null_mut(),
            std::ptr::null(),
            file.as_ptr(),
            std::ptr::null(),
            dir_ptr,
            SW_SHOWNORMAL,
        )
    };
    let code = res as isize;
    if code > 32 {
        Ok(())
    } else if code == 5 {
        Err("cancelled or access denied".into())
    } else {
        Err(format!("Windows couldn't open {target} (code {code})"))
    }
}

#[cfg(windows)]
fn shell_execute_open(target: &str) -> Option<Result<(), String>> {
    if !should_shell_execute(target) {
        return None;
    }
    Some(shell_execute_path(target, shell_execute_uses_parent_dir(target)))
}

/// Reveals `path` selected in Windows Explorer using STA COM + `SHOpenFolderAndSelectItems`, falling back to
/// `explorer.exe /select,"<path>"` when shell item selection fails.
#[cfg(windows)]
fn reveal_windows(path: &str) -> Result<(), String> {
    #[link(name = "shell32")]
    extern "system" {
        fn ILCreateFromPathW(psz_path: *const u16) -> *mut core::ffi::c_void;
        fn ILFree(pidl: *const core::ffi::c_void);
        fn SHOpenFolderAndSelectItems(
            pidl_folder: *const core::ffi::c_void,
            cidl: u32,
            apidl: *const *const core::ffi::c_void,
            dw_flags: u32,
        ) -> i32;
    }

    let normalized = normalize_windows_path(path);
    if !Path::new(&normalized).exists() {
        return Err(format!("file no longer exists: {normalized}"));
    }

    let _com = StaComGuard::enter();
    let wide: Vec<u16> = normalized.encode_utf16().chain(std::iter::once(0)).collect();
    let pidl = unsafe { ILCreateFromPathW(wide.as_ptr()) };
    if !pidl.is_null() {
        let hr = unsafe { SHOpenFolderAndSelectItems(pidl, 0, std::ptr::null(), 0) };
        unsafe { ILFree(pidl) };
        if hr >= 0 {
            return Ok(());
        }
    }

    use std::os::windows::process::CommandExt;
    let escaped = normalized.replace('"', "");
    let mut cmd = Command::new("explorer.exe");
    cmd.raw_arg(format!("/select,\"{escaped}\""))
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    cmd.spawn()
        .map(|_| ())
        .map_err(|error| format!("couldn't reveal {normalized}: {error}"))
}

/// Shows `path` in the file manager, selected. On Windows via `SHOpenFolderAndSelectItems` (with `explorer.exe /select,`
/// fallback); on Linux via D-Bus `org.freedesktop.FileManager1.ShowItems`, else opening its parent folder.
#[cfg_attr(any(windows, target_os = "linux"), allow(unused_variables))]
pub fn reveal(app: &tauri::AppHandle, path: &str) -> Result<(), String> {
    #[cfg(windows)]
    {
        return reveal_windows(path);
    }
    #[cfg(target_os = "linux")]
    {
        if !Path::new(path).exists() {
            return Err(format!("file no longer exists: {path}"));
        }
        if show_items(path).is_ok() {
            return Ok(());
        }
        return open_folder(path);
    }
    #[cfg(not(any(windows, target_os = "linux")))]
    {
        use tauri_plugin_opener::OpenerExt;
        app.opener().reveal_item_in_dir(path).map_err(|error| error.to_string())
    }
}

/// `org.freedesktop.FileManager1.ShowItems`, which Nautilus, Dolphin, Thunar and Nemo answer.
#[cfg(target_os = "linux")]
fn show_items(path: &str) -> Result<(), String> {
    let url = tauri::Url::from_file_path(path).map_err(|_| "not an absolute path".to_string())?;
    let connection = zbus::blocking::connection::Builder::session()
        .map_err(|error| error.to_string())?
        .method_timeout(std::time::Duration::from_secs(2))
        .build()
        .map_err(|error| error.to_string())?;
    let proxy = zbus::blocking::Proxy::new(&connection, "org.freedesktop.FileManager1", "/org/freedesktop/FileManager1",
                                           "org.freedesktop.FileManager1")
        .map_err(|error| error.to_string())?;
    proxy.call_method("ShowItems", &(vec![url.as_str()], "")).map_err(|error| error.to_string())?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_appimages_entries_come_off_a_list() {
        let appdir = "/tmp/.mount_DigUpAb12";
        assert_eq!(without("/tmp/.mount_DigUpAb12/usr/bin:/usr/local/bin:/usr/bin", appdir), "/usr/local/bin:/usr/bin");
        assert_eq!(without("/tmp/.mount_DigUpAb12//usr/lib:/tmp/.mount_DigUpAb12/usr/lib/x86_64-linux-gnu", appdir), "");
        assert_eq!(without("/opt/own/lib:/tmp/.mount_DigUpAb12/usr/lib", appdir), "/opt/own/lib");
        // Another mount with the same prefix isn't this one.
        assert_eq!(without("/tmp/.mount_DigUpAb12x/lib", appdir), "/tmp/.mount_DigUpAb12x/lib");
        assert_eq!(without("", appdir), "");
    }

    #[test]
    fn empty_or_root_appdir_never_wipes_path() {
        let path = "/usr/local/bin:/usr/bin:/bin";
        assert_eq!(without(path, ""), path);
        assert_eq!(without(path, "/"), path);
        assert_eq!(without(path, "///"), path);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn appimage_env_list_strips_runtime_markers() {
        for var in ["APPDIR", "APPIMAGE", "ARGV0", "OWD"] {
            assert!(SETTINGS_APPRUN_MAKES.contains(&var), "expected {var} in SETTINGS_APPRUN_MAKES");
        }
    }

    #[test]
    fn distinguishes_uri_schemes_from_filesystem_paths() {
        assert!(is_uri_scheme("https://example.com/file"));
        assert!(is_uri_scheme("file:///home/me/doc.pdf"));
        assert!(!is_uri_scheme("/home/me/doc.pdf"));
        assert!(!is_uri_scheme("C:/Users/me/doc.pdf"));
        assert!(!is_uri_scheme("C:\\Users\\me\\doc.pdf"));
    }

    #[test]
    fn normalizes_windows_paths_without_corrupting_uris() {
        assert_eq!(normalize_windows_path("D:/docs/report.pdf"), r"D:\docs\report.pdf");
        assert_eq!(normalize_windows_path("//server/share/doc.txt"), r"\\server\share\doc.txt");
        assert_eq!(normalize_windows_path("ms-settings:display"), "ms-settings:display");
        assert_eq!(
            normalize_windows_path(r"shell:AppsFolder\Foo!App"),
            r"shell:AppsFolder\Foo!App"
        );
    }

    #[test]
    fn resolves_folder_target_for_files_and_dirs() {
        let dir = std::env::temp_dir().join(format!("digup-launch-folder-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let file = dir.join("note.txt");
        std::fs::write(&file, "hi").unwrap();

        assert_eq!(resolve_folder_target(&dir.display().to_string()).unwrap(), dir);
        assert_eq!(resolve_folder_target(&file.display().to_string()).unwrap(), dir);
        assert!(resolve_folder_target("/nonexistent-digup-dir-12345/missing.txt").is_err());
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn classifies_windows_shell_execute_targets() {
        assert!(should_shell_execute("ms-settings:display"));
        assert!(should_shell_execute(r"shell:AppsFolder\Microsoft.WindowsTerminal_8wekyb3d8bbwe!App"));
        assert!(should_shell_execute(r"C:\Program Files\App\app.exe"));
        assert!(should_shell_execute(r"C:\ProgramData\Start Menu\App.lnk"));
        assert!(should_shell_execute("devmgmt.msc"));
        assert!(should_shell_execute("sysdm.cpl"));
        assert!(!should_shell_execute(r"C:\Users\me\report.pdf"));

        assert!(shell_execute_uses_parent_dir(r"C:\Program Files\App\app.exe"));
        assert!(!shell_execute_uses_parent_dir(r"C:\ProgramData\Start Menu\App.lnk"));
        assert!(!shell_execute_uses_parent_dir("ms-settings:display"));
        assert!(!shell_execute_uses_parent_dir(r"shell:AppsFolder\Foo!App"));
    }
}
