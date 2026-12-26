//! What the shell is told at launch. The folders and the hotkey come from the command line until onboarding and the
//! settings window exist.

use std::path::PathBuf;

/// The panel's hotkey unless told otherwise: ⇧⌘Space on a Mac (the Mac app's), Ctrl+Shift+Space elsewhere.
pub const DEFAULT_HOTKEY: &str = "CommandOrControl+Shift+Space";

pub struct Options {
    /// DigUp's helper, `digup` (default: beside this program, where the installers put it).
    pub helper: PathBuf,
    /// The index folder. None: the helper's own default (%LOCALAPPDATA%\DigUp\index on Windows,
    /// ~/.local/share/digup/index on Linux).
    pub index: Option<PathBuf>,
    /// Where the model files are (DIGUP_MODELS for the helpers); None: the helper looks where it always does.
    pub models: Option<PathBuf>,
    /// The folders to search and keep indexed, instead of the settings' (dev runs; setup is then skipped).
    pub roots: Vec<PathBuf>,
    /// Code search's folders, instead of the settings' (dev runs).
    pub code_roots: Vec<PathBuf>,
    /// The hotkey, instead of the settings'.
    pub hotkey: Option<String>,
    /// The settings file, instead of the one in the app's config folder (a fresh first launch in tests).
    pub settings: Option<PathBuf>,
    /// The folders setup offers, instead of the usual ones (Documents, Pictures…): dev runs never offer real folders.
    pub offered: Option<Vec<PathBuf>>,
    /// The folders with code that Settings offers, instead of the ones found in the home folder (dev runs offer none
    /// without it).
    pub offered_code: Option<Vec<PathBuf>>,
    /// Debug runs: setup clicks through by itself (all offered folders, the default hotkey).
    pub debug_setup: bool,
    /// Debug runs: the panel types this query in when it loads and reports what it showed (`debug_report`), hidden
    /// unless `debug_show`: a panel on screen takes the keyboard.
    pub debug_query: Option<String>,
    /// Debug runs: quit once the report is in.
    pub debug_quit: bool,
    /// Debug runs: show the panel at launch and keep it up when it loses focus.
    pub debug_show: bool,
    /// Debug runs: the window opens (hidden unless `debug_show`) with this query typed in ("" for its home) and reports
    /// what it showed.
    pub debug_window: Option<String>,
    /// Debug runs with `debug_window`: the window then opens Settings as its button does, and Settings reports instead.
    pub debug_settings: bool,
    /// Debug runs with `debug_window`: after its report the window copies its selected result, as Ctrl+C does.
    pub debug_copy: bool,
    /// A desktop shortcut's command (hotkey.rs): show or hide the panel of the DigUp already running, or start DigUp
    /// with the panel up.
    pub toggle: bool,
    /// Started at login (the autostart entry says so): DigUp waits in the tray. Opened by hand, it shows its window.
    pub at_login: bool,
    /// Debug runs: check for updates at once (in a dev run too), once.
    pub debug_update_check: bool,
    /// Debug runs with `debug_update_check`: install the update found without asking.
    pub debug_update_install: bool,
}

fn split_nonempty_paths(raw: &str) -> Vec<PathBuf> {
    std::env::split_paths(raw)
        .filter(|path| !path.as_os_str().is_empty())
        .collect()
}

/// Returns true for OS/desktop-injected launch flags that should be ignored rather than causing an immediate exit.
fn is_ignored_os_flag(arg: &str) -> bool {
    arg.starts_with("-psn_")
        || arg == "--gapplication-service"
        || arg.starts_with("--gtk-")
        || arg.starts_with("--gdk-")
        || arg.starts_with("--wayland-display")
        || arg.starts_with("--display=")
        || arg.starts_with("--squirrel-")
        || arg == "--updated"
}

impl Options {
    pub fn from_args() -> Result<Options, String> {
        let args = std::env::args_os()
            .skip(1)
            .map(|arg| arg.to_string_lossy().into_owned());
        Self::parse_args(args)
    }

    fn parse_args<I: IntoIterator<Item = String>>(iter: I) -> Result<Options, String> {
        let mut options = Options {
            helper: default_helper(),
            index: None,
            models: None,
            roots: Vec::new(),
            code_roots: Vec::new(),
            hotkey: None,
            settings: None,
            offered: None,
            offered_code: None,
            debug_setup: false,
            debug_query: None,
            debug_quit: false,
            debug_show: false,
            debug_window: None,
            debug_settings: false,
            debug_copy: false,
            toggle: false,
            at_login: false,
            debug_update_check: false,
            debug_update_install: false,
        };
        let mut args = iter.into_iter();
        while let Some(arg) = args.next() {
            let mut value = || args.next().ok_or_else(|| format!("{arg} needs a value"));
            match arg.as_str() {
                "--helper" => options.helper = value()?.into(),
                "--index" => options.index = Some(value()?.into()),
                "--models" => options.models = Some(value()?.into()),
                // Separated as PATH is: ":" here, ";" on Windows.
                "--roots" => options.roots = split_nonempty_paths(&value()?),
                "--code-roots" => options.code_roots = split_nonempty_paths(&value()?),
                "--hotkey" => options.hotkey = Some(value()?),
                "--settings" => options.settings = Some(value()?.into()),
                "--offer" => options.offered = Some(split_nonempty_paths(&value()?)),
                "--offer-code" => options.offered_code = Some(split_nonempty_paths(&value()?)),
                "--debug-setup" => options.debug_setup = true,
                "--debug-query" => options.debug_query = Some(value()?),
                "--debug-quit" => options.debug_quit = true,
                "--debug-show" => options.debug_show = true,
                "--debug-window" => options.debug_window = Some(value()?),
                "--debug-settings" => options.debug_settings = true,
                "--debug-copy" => options.debug_copy = true,
                "--toggle" => options.toggle = true,
                "--at-login" => options.at_login = true,
                "--debug-update-check" => options.debug_update_check = true,
                "--debug-update-install" => options.debug_update_install = true,
                "--display" | "-display" => {
                    let _ = args.next();
                }
                other if is_ignored_os_flag(other) => {}
                _ => return Err(format!("unknown argument {arg}")),
            }
        }
        // On a Mac the shell is only tried out: the helper's default index there is the Mac app's.
        if cfg!(target_os = "macos") && options.index.is_none() {
            return Err("pass --index: on a Mac the default index belongs to the DigUp app".into());
        }
        Ok(options)
    }
}

impl Options {
    /// The index folder the helpers use: the one given, else the helper's default (which the watcher must pass over).
    pub fn index_folder(&self) -> Option<PathBuf> {
        if self.index.is_some() {
            return self.index.clone();
        }
        if cfg!(windows) {
            return std::env::var_os("LOCALAPPDATA").map(|local| PathBuf::from(local).join("DigUp").join("index"));
        }
        let data = std::env::var_os("XDG_DATA_HOME").filter(|value| !value.is_empty()).map(PathBuf::from)
            .or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".local/share")));
        data.map(|data| data.join("digup").join("index"))
    }
}

/// The helper in the `helper` folder beside this program (Windows: "DigUp.exe" and "digup.exe" can't share a folder),
/// or where the Linux packages put it (lib/DigUp/helper beside their bin folder), else beside this program.
fn default_helper() -> PathBuf {
    let name = if cfg!(windows) { "digup.exe" } else { "digup" };
    let Some(folder) = std::env::current_exe().ok().and_then(|exe| exe.parent().map(PathBuf::from)) else {
        return PathBuf::from(name);
    };
    [folder.join("helper").join(name), folder.join("../lib/DigUp/helper").join(name)]
        .into_iter()
        .find(|helper| helper.is_file())
        .unwrap_or_else(|| folder.join(name))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parse(args: &[&str]) -> Result<Options, String> {
        let mut list: Vec<String> = args.iter().map(|s| (*s).to_string()).collect();
        if cfg!(target_os = "macos") && !list.iter().any(|a| a == "--index") {
            list.extend(["--index".into(), "/tmp/digup-test-index".into()]);
        }
        Options::parse_args(list)
    }

    #[test]
    fn empty_split_paths_do_not_produce_empty_roots() {
        let opts = parse(&["--roots", "", "--code-roots", "", "--offer", "", "--offer-code", ""]).unwrap();
        assert!(opts.roots.is_empty());
        assert!(opts.code_roots.is_empty());
        assert_eq!(opts.offered, Some(Vec::new()));
        assert_eq!(opts.offered_code, Some(Vec::new()));
    }

    #[test]
    fn ignores_os_injected_flags_and_rejects_unknown_flags() {
        let opts = parse(&[
            "-psn_0_123456",
            "--gapplication-service",
            "--gtk-debug=misc",
            "--display",
            ":0",
            "--wayland-display=wayland-0",
            "--at-login",
        ])
        .unwrap();
        assert!(opts.at_login);

        assert!(parse(&["--definitely-not-a-flag"]).is_err());
        assert!(parse(&["--hotkey"]).is_err());
    }

    #[test]
    fn parses_multiple_roots_and_ignores_trailing_separator() {
        let sep = if cfg!(windows) { ";" } else { ":" };
        let joined = format!("/a{sep}{sep}/b{sep}");
        let opts = parse(&["--roots", &joined, "--toggle"]).unwrap();
        assert_eq!(opts.roots, vec![PathBuf::from("/a"), PathBuf::from("/b")]);
        assert!(opts.toggle);
    }
}
