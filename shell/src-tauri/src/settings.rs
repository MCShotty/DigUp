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
    /// OpenVINO), "gpu", or "cpu". Supersedes `processor_only` when set.
    pub device_preference: String,
    /// Windows: also toggle the search panel when pressing the dedicated hardware Copilot key (Win+Shift+F23).
    pub copilot_key: bool,
    /// When DigUp last checked for updates (seconds since 1970).
    pub update_checked: u64,
}

/// The window's size inside its frame (logical pixels), where it was (physical; Wayland doesn't tell), and whether it
/// filled the screen.
#[derive(Clone, Debug, Default, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct WindowPlace {
    pub width: f64,
    pub height: f64,
    pub x: Option<i32>,
    pub y: Option<i32>,
    pub maximized: bool,
}

impl Settings {
    /// Explicit device override to pass in `DIGUP_DEVICE` ("npu", "gpu", or "cpu"), or None for automatic selection.
    pub fn effective_device(&self) -> Option<&str> {
        match self.device_preference.as_str() {
            "npu" | "gpu" | "cpu" => Some(self.device_preference.as_str()),
            _ if self.processor_only => Some("cpu"),
            _ => None,
        }
    }

    /// The file's settings, or the defaults when there's none (or it can't be read).
    pub fn load(path: &Path) -> Settings {
        match std::fs::read(path) {
            Ok(data) => match serde_json::from_slice(&data) {
                Ok(settings) => settings,
                Err(error) => {
                    eprintln!("digup-shell: can't parse {}: {error}", path.display());
                    Settings::default()
                }
            },
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Settings::default(),
            Err(error) => {
                eprintln!("digup-shell: can't read {}: {error}", path.display());
                Settings::default()
            }
        }
    }

    /// Written whole to a temporary file first, so a crash never leaves half of it.
    pub fn save(&self, path: &Path) -> std::io::Result<()> {
        if let Some(folder) = path.parent() {
            std::fs::create_dir_all(folder)?;
        }
        let temporary = path.with_extension("json.new");
        let bytes = serde_json::to_vec_pretty(self)
            .map_err(|error| std::io::Error::new(std::io::ErrorKind::InvalidData, error))?;
        std::fs::write(&temporary, bytes)?;
        let mut last_error = None;
        for attempt in 0..6u32 {
            match std::fs::rename(&temporary, path) {
                Ok(()) => return Ok(()),
                Err(error) => {
                    let retryable = error.kind() == std::io::ErrorKind::PermissionDenied
                        || matches!(error.raw_os_error(), Some(5 | 32));
                    last_error = Some(error);
                    if !retryable || attempt == 5 {
                        break;
                    }
                    std::thread::sleep(std::time::Duration::from_millis(10u64 << attempt));
                }
            }
        }
        let _ = std::fs::remove_file(&temporary);
        Err(last_error.unwrap_or_else(|| std::io::Error::new(std::io::ErrorKind::Other, "rename failed")))
    }
}

#[cfg(test)]
mod tests {
    use super::Settings;

    #[test]
    fn effective_device_honors_preference_and_legacy_processor_only() {
        let mut settings = Settings::default();
        assert_eq!(settings.effective_device(), None);

        settings.processor_only = true;
        assert_eq!(settings.effective_device(), Some("cpu"));

        settings.device_preference = "npu".into();
        assert_eq!(settings.effective_device(), Some("npu"));

        settings.processor_only = false;
        settings.device_preference = "gpu".into();
        assert_eq!(settings.effective_device(), Some("gpu"));

        settings.device_preference = "auto".into();
        assert_eq!(settings.effective_device(), None);
    }

    #[test]
    fn deserializes_legacy_settings_without_device_preference() {
        let raw = r#"{"processorOnly": true, "setUp": true}"#;
        let parsed: Settings = serde_json::from_str(raw).unwrap();
        assert!(parsed.processor_only);
        assert!(parsed.device_preference.is_empty());
        assert!(!parsed.copilot_key);
        assert_eq!(parsed.effective_device(), Some("cpu"));

        let with_copilot: Settings = serde_json::from_str(r#"{"copilotKey": true}"#).unwrap();
        assert!(with_copilot.copilot_key);
    }

    #[test]
    fn save_and_load_round_trip_and_handle_corrupt_file() {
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
        assert!(!path.with_extension("json.new").exists());

        // Overwrite existing file cleanly.
        settings.device_preference = "cpu".into();
        settings.save(&path).unwrap();
        assert_eq!(Settings::load(&path).device_preference, "cpu");

        // Corrupt JSON falls back safely to defaults.
        std::fs::write(&path, b"{not valid json").unwrap();
        assert!(!Settings::load(&path).set_up);

        let _ = std::fs::remove_dir_all(&dir);
    }
}
