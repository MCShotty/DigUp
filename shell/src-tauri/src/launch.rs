//! Starting programs outside DigUp: a result's app, the file manager, a code editor. From the Linux AppImage they must
//! not inherit the launcher's environment: AppRun puts the bundled libraries first on LD_LIBRARY_PATH and its hooks
//! set the bundled GTK and GStreamer up, which is right for DigUp and wrong for anything else. A viewer linking a
//! newer glib than the bundled one dies on that library path (Evince on Arch), and GTK_THEME would force Adwaita on
//! every app opened from here. DigUp's own helpers keep the environment (helper.rs).

use std::ffi::OsStr;
use std::path::Path;
use std::process::{Command, Stdio};

/// A command for a program outside DigUp. From the AppImage (`APPDIR` set), the entries AppRun and its hooks put
/// under the AppImage come off every list it changed, a list left empty goes, and its two plain settings go.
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
/// What the hooks set outright, not paths: the theme (Adwaita, light or dark) and GStreamer's scanner settings.
#[cfg(target_os = "linux")]
const SETTINGS_APPRUN_MAKES: [&str; 4] =
    ["GTK_THEME", "GST_REGISTRY_REUSE_PLUGIN_SCANNER", "GST_PLUGIN_SCANNER_1_0", "GST_PTP_HELPER_1_0"];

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

/// Single lazy reaper thread for detached Unix child processes so launching apps never leaks one OS thread per app.
#[cfg(not(windows))]
fn reap_later(child: std::process::Child) {
    use std::process::Child;
    use std::sync::{Arc, Condvar, Mutex, OnceLock};
    use std::time::Duration;

    static REAPER: OnceLock<Arc<(Mutex<Vec<Child>>, Condvar)>> = OnceLock::new();
    let state = REAPER.get_or_init(|| {
        let shared = Arc::new((Mutex::new(Vec::<Child>::new()), Condvar::new()));
        let worker = shared.clone();
        let _ = std::thread::Builder::new().name("digup-reaper".into()).spawn(move || {
            let (lock, cv) = &*worker;
            let mut children = lock.lock().unwrap_or_else(|e| e.into_inner());
            loop {
                while children.is_empty() {
                    children = cv.wait(children).unwrap_or_else(|e| e.into_inner());
                }
                children.retain_mut(|child| matches!(child.try_wait(), Ok(None)));
                if !children.is_empty() {
                    let (guard, _) = cv
                        .wait_timeout(children, Duration::from_millis(250))
                        .unwrap_or_else(|e| e.into_inner());
                    children = guard;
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

/// Opens `path` in its default app (or launches a Windows `ms-settings:`/`shell:` URI, `.exe`, `.lnk`, `.msc`, `.cpl`).
/// On Linux through `xdg-open` started here (the opener plugin can't be told the environment); on Windows via
/// `ShellExecuteW` for URIs/apps/tools so settings URIs and executables start cleanly without duplicate UAC prompts.
pub fn open(app: &tauri::AppHandle, path: &str) -> Result<(), String> {
    #[cfg(windows)]
    if let Some(result) = shell_execute_open(path) {
        return result;
    }
    #[cfg(target_os = "linux")]
    if start(Path::new("xdg-open"), &[path.to_string()]).is_ok() {
        return Ok(());
    }
    use tauri_plugin_opener::OpenerExt;
    app.opener().open_path(path, None::<&str>).map_err(|error| error.to_string())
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
fn shell_execute_open(target: &str) -> Option<Result<(), String>> {
    use windows_sys::Win32::UI::Shell::ShellExecuteW;
    use windows_sys::Win32::UI::WindowsAndMessaging::SW_SHOWNORMAL;

    if !should_shell_execute(target) {
        return None;
    }

    let _com = StaComGuard::enter();
    let lower = target.to_ascii_lowercase();
    let is_uri = lower.starts_with("ms-settings:") || lower.starts_with("shell:");
    let normalized = if is_uri { target.to_string() } else { target.replace('/', "\\") };

    let file: Vec<u16> = normalized.encode_utf16().chain(std::iter::once(0)).collect();
    let work_dir: Option<Vec<u16>> = if shell_execute_uses_parent_dir(&normalized) {
        Path::new(&normalized)
            .parent()
            .filter(|dir| dir.is_dir())
            .map(|dir| dir.as_os_str().to_string_lossy().encode_utf16().chain(std::iter::once(0)).collect())
    } else {
        None
    };
    let dir_ptr = work_dir.as_ref().map_or(std::ptr::null(), |v| v.as_ptr());
    // Pass NULL verb so Windows uses the target's default verb (respecting custom verbs, `.lnk` properties, and UAC
    // manifests) and NULL lpDirectory for `.lnk`/URIs so shortcuts keep their own Working Directory.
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
        Some(Ok(()))
    } else if code == 5 {
        Some(Err("cancelled or access denied".into()))
    } else {
        Some(Err(format!("Windows couldn't open {target} (code {code})")))
    }
}

/// Shows `path` in the file manager, selected. On Linux the file manager is asked over D-Bus (it starts through the
/// bus, with its own environment), else its folder opens through `xdg-open`.
pub fn reveal(app: &tauri::AppHandle, path: &str) -> Result<(), String> {
    #[cfg(target_os = "linux")]
    {
        if show_items(path).is_ok() {
            return Ok(());
        }
        if let Some(folder) = Path::new(path).parent() {
            if start(Path::new("xdg-open"), &[folder.display().to_string()]).is_ok() {
                return Ok(());
            }
        }
    }
    use tauri_plugin_opener::OpenerExt;
    app.opener().reveal_item_in_dir(path).map_err(|error| error.to_string())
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
