//! What the person chose: the folders DigUp searches, what it skips in them, the hotkey, and whether setup is done. A
//! JSON file in the app's config folder (%APPDATA%\com.abdurrahim.DigUp on Windows, ~/.config/com.abdurrahim.DigUp on
//! Linux). Launch arguments (`--roots`, `--hotkey`) stand in for it in dev runs.

use crate::hours::Hours;
use serde::{Deserialize, Serialize};
use std::path::Path;

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct Settings {
    /// The folders searched and kept indexed.
    pub folders: Vec<String>,
    /// Folders inside them that aren't (`FolderSelection` in the engine).
    pub skipped: Vec<String>,
    /// File extensions left out ("heic", "txt").
    pub skip_types: Vec<String>,
    /// The panel's hotkey (Tauri's accelerator form); empty: the default.
    pub hotkey: String,
    /// Onboarding is done: the shell starts in the tray.
    pub set_up: bool,
    /// The panel sits centered where the desktop places windows itself (Wayland), in a window that fills the screen.
    pub center_panel: bool,
    /// Index only between these times of day (hours.rs); the times are kept while it's off.
    pub index_hours_on: bool,
    pub index_hours: Hours,
    /// Code search: its folders (an index of its own, code.sqlite), the folders skipped inside them, and the editor its
    /// results open in (editors.rs: an editor's id, "" for the first one found, "default" for the file's default app).
    pub code_folders: Vec<String>,
    pub code_skipped: Vec<String>,
    pub code_editor: String,
    /// Code search was turned off and its index is still to be deleted (Windows won't delete a file a helper has open).
    pub delete_code_index: bool,
    /// Where the window was left, for the next time it opens.
    pub window: Option<WindowPlace>,
    /// A click on the tray icon (Windows): "panel" shows the search panel, anything else opens the window.
    pub tray_click: String,
    /// The daily check for updates was turned off (Settings → General; it's on by default).
    pub update_checks_off: bool,
    /// The model runs on the processor even where the graphics card measured faster (Settings → General): for a card
    /// whose results come back wrong or empty. The helpers get `DIGUP_DEVICE=cpu`.
    pub processor_only: bool,
    /// Preferred compute device for the embedding model: "" (automatic — fastest measured), "npu" (Intel NPU via
    /// OpenVINO), "intel-gpu" (Intel GPU via OpenVINO), "gpu" (Vulkan/Metal), or "cpu". Supersedes `processor_only`
    /// when set.
    pub device_preference: String,
    /// Windows: also toggle the search panel when pressing the dedicated hardware Copilot key (Win+Shift+F23).
    pub copilot_key: bool,
    /// When DigUp last checked for updates (seconds since 1970).
    pub update_checked: u64,
    /// Persisted flag indicating folders were removed and `--prune` is still owed on the next index sync.
    pub needs_prune: bool,
}

/// The window's size inside its frame (logical pixels), where it was (physical; Wayland doesn't tell), whether it
/// filled the screen, and the preview pane's visibility and width.
#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct WindowPlace {
    pub width: f64,
    pub height: f64,
    pub x: Option<i32>,
    pub y: Option<i32>,
    pub maximized: bool,
    pub shows_preview: Option<bool>,
    pub preview_width: Option<f64>,
}

/// Normalizes and order-preservingly deduplicates comma/whitespace-separated extensions ("heic, .PNG, txt, png").
pub fn normalize_skip_types(types: &str) -> Vec<String> {
    let mut seen = std::collections::HashSet::new();
    let mut list = Vec::new();
    for raw in types.split(|c: char| c == ',' || c.is_whitespace()) {
        let ext = raw.trim().trim_start_matches('.').to_lowercase();
        if !ext.is_empty() && seen.insert(ext.clone()) {
            list.push(ext);
        }
    }
    list
}

fn path_with_suffix(path: &Path, suffix: &str) -> std::path::PathBuf {
    let mut os = path.as_os_str().to_os_string();
    os.push(suffix);
    std::path::PathBuf::from(os)
}

fn is_retryable_fs_error(error: &std::io::Error) -> bool {
    error.kind() == std::io::ErrorKind::PermissionDenied || matches!(error.raw_os_error(), Some(5 | 32))
}

/// Reads `path` with exponential backoff on transient Windows AV / sharing-violation locks.
pub(crate) fn read_with_retry(path: &Path) -> std::io::Result<Vec<u8>> {
    for attempt in 0..6u32 {
        match std::fs::read(path) {
            Ok(data) => return Ok(data),
            Err(error) if is_retryable_fs_error(&error) && attempt < 5 => {
                std::thread::sleep(std::time::Duration::from_millis(10u64 << attempt));
            }
            Err(error) => return Err(error),
        }
    }
    std::fs::read(path)
}

fn rename_with_retry(from: &Path, to: &Path) -> std::io::Result<()> {
    let mut last_error = None;
    for attempt in 0..6u32 {
        match std::fs::rename(from, to) {
            Ok(()) => return Ok(()),
            Err(error) => {
                let retryable = is_retryable_fs_error(&error);
                last_error = Some(error);
                if !retryable || attempt == 5 {
                    break;
                }
                std::thread::sleep(std::time::Duration::from_millis(10u64 << attempt));
            }
        }
    }
    Err(last_error.unwrap_or_else(|| std::io::Error::new(std::io::ErrorKind::Other, "rename failed")))
}

/// Atomically writes `bytes` to `path` using a unique temporary file + `sync_all()`, keeping an atomically replaced
/// `.bak` copy of the last known-good file when overwriting.
pub(crate) fn save_atomic_with_backup(path: &Path, bytes: &[u8]) -> std::io::Result<()> {
    use std::io::Write;
    use std::sync::atomic::{AtomicU64, Ordering};

    static SAVE_SEQ: AtomicU64 = AtomicU64::new(1);

    if let Some(folder) = path.parent() {
        std::fs::create_dir_all(folder)?;
    }
    if path.is_file() {
        if let Ok(existing) = read_with_retry(path) {
            let backup = path_with_suffix(path, ".bak");
            let bak_seq = SAVE_SEQ.fetch_add(1, Ordering::Relaxed);
            let bak_tmp = path_with_suffix(path, &format!(".bak.{}.{bak_seq}.tmp", std::process::id()));
            let wrote = (|| -> std::io::Result<()> {
                let mut file = std::fs::File::create(&bak_tmp)?;
                file.write_all(&existing)?;
                file.sync_all()?;
                Ok(())
            })();
            if wrote.is_ok() {
                if rename_with_retry(&bak_tmp, &backup).is_err() {
                    let _ = std::fs::remove_file(&bak_tmp);
                }
            } else {
                let _ = std::fs::remove_file(&bak_tmp);
            }
        }
    }
    let seq = SAVE_SEQ.fetch_add(1, Ordering::Relaxed);
    let temporary = path_with_suffix(path, &format!(".{}.{seq}.tmp", std::process::id()));
    let write_res = (|| -> std::io::Result<()> {
        let mut file = std::fs::File::create(&temporary)?;
        file.write_all(bytes)?;
        file.sync_all()?;
        Ok(())
    })();
    if let Err(error) = write_res {
        let _ = std::fs::remove_file(&temporary);
        return Err(error);
    }
    if let Err(error) = rename_with_retry(&temporary, path) {
        let _ = std::fs::remove_file(&temporary);
        return Err(error);
    }
    Ok(())
}

/// Loads a JSON file with sharing-violation retry, `.corrupt` backup on parse failure, and `.bak` recovery.
pub(crate) fn load_json_resilient<T>(path: &Path, label: &str) -> T
where
    T: Default + serde::de::DeserializeOwned,
{
    let try_backup = || -> Option<T> {
        let backup = path_with_suffix(path, ".bak");
        let data = read_with_retry(&backup).ok()?;
        match serde_json::from_slice::<T>(&data) {
            Ok(parsed) => {
                eprintln!("digup-shell: recovered {label} from {}", backup.display());
                Some(parsed)
            }
            Err(_) => None,
        }
    };

    match read_with_retry(path) {
        Ok(data) => match serde_json::from_slice(&data) {
            Ok(parsed) => parsed,
            Err(error) => {
                eprintln!("digup-shell: can't parse {}: {error}", path.display());
                let corrupt = path_with_suffix(path, ".corrupt");
                let _ = std::fs::copy(path, &corrupt);
                try_backup().unwrap_or_default()
            }
        },
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => try_backup().unwrap_or_default(),
        Err(error) => {
            eprintln!("digup-shell: can't read {}: {error}", path.display());
            try_backup().unwrap_or_default()
        }
    }
}

impl Settings {
    /// Explicit device override to pass in `DIGUP_DEVICE` ("npu", "intel-gpu", "gpu", or "cpu"), or None for
    /// automatic selection.
    pub fn effective_device(&self) -> Option<&str> {
        let pref = self.device_preference.trim();
        if pref.eq_ignore_ascii_case("npu") {
            Some("npu")
        } else if pref.eq_ignore_ascii_case("intel-gpu")
            || pref.eq_ignore_ascii_case("intel_gpu")
            || pref.eq_ignore_ascii_case("igpu")
            || pref.eq_ignore_ascii_case("openvino-gpu")
            || pref.eq_ignore_ascii_case("ov-gpu")
        {
            Some("intel-gpu")
        } else if pref.eq_ignore_ascii_case("gpu") {
            Some("gpu")
        } else if pref.eq_ignore_ascii_case("cpu") {
            Some("cpu")
        } else if pref.eq_ignore_ascii_case("auto") {
            None
        } else if self.processor_only {
            Some("cpu")
        } else {
            None
        }
    }

    /// The file's settings, or the defaults when there's none (retrying transient locks and falling back to `.bak`).
    pub fn load(path: &Path) -> Settings {
        load_json_resilient(path, "settings")
    }

    /// Written whole to a unique temporary file and fsynced first, so a crash never leaves half of it.
    pub fn save(&self, path: &Path) -> std::io::Result<()> {
        let bytes = serde_json::to_vec_pretty(self)
            .map_err(|error| std::io::Error::new(std::io::ErrorKind::InvalidData, error))?;
        save_atomic_with_backup(path, &bytes)
    }
}

#[cfg(test)]
mod tests {
    use super::{normalize_skip_types, path_with_suffix, Settings, WindowPlace};

    #[test]
    fn effective_device_honors_preference_and_legacy_processor_only() {
        let mut settings = Settings::default();
        assert_eq!(settings.effective_device(), None);

        settings.processor_only = true;
        assert_eq!(settings.effective_device(), Some("cpu"));

        settings.device_preference = "auto".into();
        assert_eq!(settings.effective_device(), None);

        settings.device_preference = "npu".into();
        assert_eq!(settings.effective_device(), Some("npu"));

        settings.device_preference = "intel-gpu".into();
        assert_eq!(settings.effective_device(), Some("intel-gpu"));

        settings.device_preference = "igpu".into();
        assert_eq!(settings.effective_device(), Some("intel-gpu"));

        settings.processor_only = false;
        settings.device_preference = "gpu".into();
        assert_eq!(settings.effective_device(), Some("gpu"));

        settings.device_preference = "auto".into();
        assert_eq!(settings.effective_device(), None);

        settings.device_preference = "NPU".into();
        assert_eq!(settings.effective_device(), Some("npu"));

        settings.device_preference = "  Intel-GPU ".into();
        assert_eq!(settings.effective_device(), Some("intel-gpu"));

        settings.processor_only = true;
        settings.device_preference = "Auto".into();
        assert_eq!(settings.effective_device(), None);

        settings.processor_only = false;
        settings.device_preference = "CPU".into();
        assert_eq!(settings.effective_device(), Some("cpu"));
    }

    #[test]
    fn deserializes_legacy_settings_and_window_preview_prefs() {
        let raw = r#"{"processorOnly": true, "setUp": true}"#;
        let parsed: Settings = serde_json::from_str(raw).unwrap();
        assert!(parsed.processor_only);
        assert!(parsed.device_preference.is_empty());
        assert!(!parsed.copilot_key);
        assert_eq!(parsed.effective_device(), Some("cpu"));

        let with_copilot: Settings = serde_json::from_str(r#"{"copilotKey": true}"#).unwrap();
        assert!(with_copilot.copilot_key);

        let with_place: Settings = serde_json::from_str(
            r#"{"window":{"width":1040,"height":700,"maximized":false,"showsPreview":true,"previewWidth":380}}"#,
        )
        .unwrap();
        let place: WindowPlace = with_place.window.unwrap();
        assert_eq!(place.shows_preview, Some(true));
        assert_eq!(place.preview_width, Some(380.0));
    }

    #[test]
    fn normalize_skip_types_deduplicates_non_consecutive_entries_in_order() {
        assert_eq!(
            normalize_skip_types("png, .JPG, txt, png, .jpg, ,  HEIC "),
            vec!["png", "jpg", "txt", "heic"]
        );
        assert!(normalize_skip_types(" , .  ").is_empty());
    }

    #[test]
    fn save_and_load_round_trip_backup_and_corrupt_recovery() {
        let dir = std::env::temp_dir().join(format!("digup-settings-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let path = dir.join("settings.json");

        assert!(Settings::load(&path).folders.is_empty());

        let mut settings = Settings::default();
        settings.folders = vec!["/docs".into()];
        settings.device_preference = "npu".into();
        settings.set_up = true;
        settings.save(&path).unwrap();

        let loaded = Settings::load(&path);
        assert_eq!(loaded.folders, vec!["/docs"]);
        assert_eq!(loaded.device_preference, "npu");
        assert!(loaded.set_up);

        // Second save writes a `.bak` of the previous valid settings and overwrites cleanly.
        settings.device_preference = "cpu".into();
        settings.save(&path).unwrap();
        assert_eq!(Settings::load(&path).device_preference, "cpu");
        assert!(path_with_suffix(&path, ".bak").is_file());

        // Corrupt JSON is backed up to `.corrupt` and falls back to `.bak`.
        std::fs::write(&path, b"{not valid json").unwrap();
        let recovered = Settings::load(&path);
        assert!(path_with_suffix(&path, ".corrupt").is_file());
        assert!(recovered.set_up);
        assert_eq!(recovered.folders, vec!["/docs"]);
        assert_eq!(recovered.device_preference, "npu");

        // Without `.bak`, corrupt JSON falls back cleanly to defaults.
        let _ = std::fs::remove_file(path_with_suffix(&path, ".bak"));
        assert!(!Settings::load(&path).set_up);

        let _ = std::fs::remove_dir_all(&dir);
    }
}
