//! The panel's shortcut. Windows, macOS and X11 desktops let an app grab a key combination for itself (Tauri's global
//! shortcut). Wayland doesn't let any app do that, so DigUp puts its shortcut where the desktop keeps them, where the
//! person can change or remove it: on GNOME (Wayland or X11) a custom shortcut in its keyboard settings that runs
//! `DigUp --toggle`, which asks the DigUp already running to show or hide the panel; on KDE an action in its global
//! shortcuts (KGlobalAccel), which signals DigUp while it runs. On other Wayland desktops the person adds a shortcut that
//! runs the command.

use std::path::PathBuf;

/// How the shortcut reaches DigUp on this desktop.
#[derive(Clone, Copy, PartialEq, Eq)]
#[cfg_attr(not(target_os = "linux"), allow(dead_code))] // Windows and macOS always grab it
pub enum Method {
    /// DigUp grabs the keys itself.
    Grab,
    /// A custom shortcut in GNOME's keyboard settings runs `--toggle`.
    Gnome,
    /// KDE's global shortcuts signal DigUp.
    Kde,
    /// The desktop lets no app set a shortcut: the person adds one that runs `--toggle`.
    ByHand,
}

impl Method {
    pub fn name(self) -> &'static str {
        match self {
            Method::Grab => "grab",
            Method::Gnome => "gnome",
            Method::Kde => "kde",
            Method::ByHand => "by_hand",
        }
    }
}

pub fn method() -> Method {
    #[cfg(target_os = "linux")]
    {
        if gnome::available() {
            return Method::Gnome;
        }
        if kde::available() {
            return Method::Kde;
        }
        let wayland = std::env::var_os("WAYLAND_DISPLAY").is_some_and(|display| !display.is_empty())
            || std::env::var("XDG_SESSION_TYPE").is_ok_and(|session| session == "wayland");
        if wayland {
            return Method::ByHand;
        }
    }
    Method::Grab
}

/// Resolves the executable path for `--toggle` desktop shortcuts: `$APPIMAGE` first, then `$APPDIR/AppRun` for
/// unpacked AppImages, then `current_exe()`, falling back to `"digup"`.
fn resolve_toggle_program(
    appimage: Option<&std::ffi::OsStr>,
    appdir: Option<&std::ffi::OsStr>,
    current_exe: Option<PathBuf>,
) -> PathBuf {
    if let Some(appimage) = appimage.filter(|v| !v.is_empty()) {
        return PathBuf::from(appimage);
    }
    if let Some(appdir) = appdir.filter(|v| !v.is_empty()) {
        let apprun = PathBuf::from(appdir).join("AppRun");
        if apprun.is_file() {
            return apprun;
        }
    }
    current_exe.unwrap_or_else(|| PathBuf::from("digup"))
}

/// What a desktop shortcut runs: this program (the AppImage itself, or `$APPDIR/AppRun` when unpacked) with `--toggle`.
pub fn toggle_command() -> String {
    let program = resolve_toggle_program(
        std::env::var_os("APPIMAGE").as_deref(),
        std::env::var_os("APPDIR").as_deref(),
        std::env::current_exe().ok(),
    );
    format!("{} --toggle", quoted(&program.display().to_string()))
}

/// A word as a shell reads it (GNOME splits a shortcut's command the same way).
fn quoted(word: &str) -> String {
    if !word.is_empty() && word.chars().all(|c| c.is_ascii_alphanumeric() || "/._-+:@%,=".contains(c)) {
        return word.to_string();
    }
    format!("'{}'", word.replace('\'', r"'\''"))
}

/// `--toggle` while DigUp runs: the toggle goes to it over D-Bus, as a second launch's single-instance plugin would
/// send it, but before this process starts GTK (the panel shows ~35 ms sooner). False when no DigUp answers.
#[cfg(target_os = "linux")]
pub fn hand_over() -> bool {
    // tauri-plugin-single-instance 2.5's object: the app's identifier + ".SingleInstance", and that as a path.
    const NAME: &str = "com.abdurrahim.DigUp.SingleInstance";
    const PATH: &str = "/com/abdurrahim/DigUp/SingleInstance";
    let Ok(builder) = zbus::blocking::connection::Builder::session() else { return false };
    let Ok(connection) = builder
        .method_timeout(std::time::Duration::from_millis(500))
        .build()
    else {
        return false;
    };
    let mut args: Vec<String> = std::env::args_os()
        .map(|arg| arg.to_string_lossy().into_owned())
        .collect();
    if let Some(token) = std::env::var_os("XDG_ACTIVATION_TOKEN")
        .or_else(|| std::env::var_os("DESKTOP_STARTUP_ID"))
        .map(|v| v.to_string_lossy().into_owned())
        .filter(|v| !v.is_empty())
    {
        args.push(format!("--activation-token={token}"));
    }
    let folder = std::env::current_dir().map(|folder| folder.display().to_string()).unwrap_or_default();
    connection
        .call_method(Some(NAME), PATH, Some("org.SingleInstance.DBus"), "ExecuteCallback", &(args, folder))
        .is_ok()
}

/// GNOME's custom shortcuts (Settings → Keyboard → View and Customize Shortcuts → Custom Shortcuts), which its
/// settings daemon runs on X11 and Wayland alike. DigUp keeps one entry of its own there.
#[cfg(target_os = "linux")]
pub mod gnome {
    use gio::prelude::*;

    const MEDIA_KEYS: &str = "org.gnome.settings-daemon.plugins.media-keys";
    const CUSTOM: &str = "org.gnome.settings-daemon.plugins.media-keys.custom-keybinding";
    const OURS: &str = "/org/gnome/settings-daemon/plugins/media-keys/custom-keybindings/digup/";

    /// A GNOME session with its settings daemon's shortcut settings.
    pub fn available() -> bool {
        let gnome = std::env::var("XDG_CURRENT_DESKTOP")
            .is_ok_and(|desktops| desktops.split(':').any(|desktop| desktop.eq_ignore_ascii_case("GNOME")));
        gnome
            && gio::SettingsSchemaSource::default()
                .is_some_and(|source| source.lookup(MEDIA_KEYS, true).is_some() && source.lookup(CUSTOM, true).is_some())
    }

    fn listed(list: &gio::Settings) -> bool {
        list.strv("custom-keybindings").iter().any(|path| path.as_str() == OURS)
    }

    pub(super) fn normalize_binding(raw: &str) -> Option<String> {
        let trimmed = raw.trim();
        (!trimmed.is_empty() && !trimmed.eq_ignore_ascii_case("disabled")).then(|| trimmed.to_string())
    }

    /// DigUp's shortcut as GNOME has it now ("<Control><Shift>space"), if it's there.
    pub fn binding() -> Option<String> {
        if !listed(&gio::Settings::new(MEDIA_KEYS)) {
            return None;
        }
        let raw = gio::Settings::with_path(CUSTOM, OURS).string("binding");
        normalize_binding(&raw)
    }

    /// Adds DigUp's shortcut (`accelerator` in Tauri's form) running `command`. When it's there already, only the
    /// command is brought up to date: a key the person chose in GNOME's settings stays.
    pub fn bind(accelerator: &str, command: &str) -> Result<(), String> {
        let list = gio::Settings::new(MEDIA_KEYS);
        let ours = gio::Settings::with_path(CUSTOM, OURS);
        let set = |key: &str, value: &str| ours.set_string(key, value).map_err(|error| error.to_string());
        let new = !listed(&list);
        if new {
            set("binding", &to_gnome(accelerator)?)?;
        }
        set("name", "DigUp")?;
        set("command", command)?;
        if new {
            // Listed last, so GNOME never reads half an entry.
            let mut paths: Vec<String> = list.strv("custom-keybindings").iter().map(|path| path.to_string()).collect();
            paths.push(OURS.to_string());
            list.set_strv("custom-keybindings", paths.iter().map(String::as_str).collect::<Vec<_>>())
                .map_err(|error| error.to_string())?;
        }
        gio::Settings::sync();
        Ok(())
    }

    /// Brings the command of DigUp's shortcut up to date when it's there (DigUp moved: a new AppImage, a new install).
    pub fn refresh(command: &str) {
        if listed(&gio::Settings::new(MEDIA_KEYS)) {
            let ours = gio::Settings::with_path(CUSTOM, OURS);
            if ours.string("command") != command && ours.set_string("command", command).is_ok() {
                gio::Settings::sync();
            }
        }
    }

    /// Tauri's form of a shortcut ("CommandOrControl+Shift+Space") in GNOME's ("<Control><Shift>space").
    pub fn to_gnome(accelerator: &str) -> Result<String, String> {
        let parts: Vec<&str> = accelerator.split('+').map(str::trim).collect();
        let (key, modifiers) = parts.split_last().ok_or("no key")?;
        let mut text = String::new();
        for modifier in modifiers {
            text.push_str(match modifier.to_ascii_lowercase().as_str() {
                "commandorcontrol" | "cmdorctrl" | "control" | "ctrl" => "<Control>",
                "shift" => "<Shift>",
                "alt" | "option" => "<Alt>",
                "super" | "meta" | "command" | "cmd" => "<Super>",
                _ => return Err(format!("{accelerator}: {modifier} isn't a key GNOME knows")),
            });
        }
        let lower = key.to_ascii_lowercase();
        let named = match lower.as_str() {
            "space" => Some("space"),
            "enter" | "return" => Some("Return"),
            "tab" => Some("Tab"),
            "backspace" => Some("BackSpace"),
            "delete" => Some("Delete"),
            "insert" => Some("Insert"),
            "home" => Some("Home"),
            "end" => Some("End"),
            "pageup" | "page_up" => Some("Page_Up"),
            "pagedown" | "page_down" => Some("Page_Down"),
            "up" | "arrowup" => Some("Up"),
            "down" | "arrowdown" => Some("Down"),
            "left" | "arrowleft" => Some("Left"),
            "right" | "arrowright" => Some("Right"),
            "escape" | "esc" => Some("Escape"),
            "backquote" | "grave" => Some("grave"),
            "minus" => Some("minus"),
            "equal" => Some("equal"),
            "comma" => Some("comma"),
            "period" => Some("period"),
            "slash" => Some("slash"),
            "semicolon" => Some("semicolon"),
            "quote" | "apostrophe" => Some("apostrophe"),
            "bracketleft" => Some("bracketleft"),
            "bracketright" => Some("bracketright"),
            "backslash" => Some("backslash"),
            _ => None,
        };
        let function = lower.strip_prefix('f').and_then(|number| number.parse::<u8>().ok()).filter(|n| (1..=24).contains(n));
        let plain = lower.chars().count() == 1 && lower.chars().all(|c| c.is_ascii_alphanumeric());
        match (named, function) {
            (Some(name), _) => text.push_str(name),
            (None, Some(number)) => text.push_str(&format!("F{number}")),
            _ if plain => text.push_str(&lower),
            _ => return Err(format!("{accelerator}: {key} isn't a key GNOME knows")),
        }
        Ok(text)
    }

    /// GNOME's form in the words of the panel and setup: "<Control><Shift>space" → "Ctrl+Shift+Space".
    pub fn shown(binding: &str) -> String {
        let Some(binding) = normalize_binding(binding) else {
            return String::new();
        };
        let mut parts = Vec::new();
        let mut rest = binding.as_str();
        while let Some((tag, after)) = rest.strip_prefix('<').and_then(|inner| inner.split_once('>')) {
            rest = after;
            let tag = tag.trim();
            if tag.is_empty() {
                continue;
            }
            parts.push(match tag.to_ascii_lowercase().as_str() {
                "control" | "primary" | "ctrl" => "Ctrl".to_string(),
                "shift" => "Shift".to_string(),
                "mod1" | "alt" => "Alt".to_string(),
                "mod4" | "super" | "meta" => "Super".to_string(),
                _ => {
                    let mut chars = tag.chars();
                    chars.next().map(|first| first.to_uppercase().chain(chars).collect()).unwrap_or_default()
                }
            });
        }
        let rest = rest.trim();
        let key_name = match rest.to_ascii_lowercase().as_str() {
            "" => String::new(),
            "space" => "Space".to_string(),
            "return" | "kp_enter" => "Enter".to_string(),
            "tab" | "iso_left_tab" => "Tab".to_string(),
            "backspace" => "Backspace".to_string(),
            "delete" => "Delete".to_string(),
            "insert" => "Insert".to_string(),
            "home" => "Home".to_string(),
            "end" => "End".to_string(),
            "page_up" | "prior" => "PageUp".to_string(),
            "page_down" | "next" => "PageDown".to_string(),
            "up" => "Up".to_string(),
            "down" => "Down".to_string(),
            "left" => "Left".to_string(),
            "right" => "Right".to_string(),
            "escape" => "Escape".to_string(),
            "grave" => "Backquote".to_string(),
            "minus" => "Minus".to_string(),
            "equal" => "Equal".to_string(),
            "comma" => "Comma".to_string(),
            "period" => "Period".to_string(),
            "slash" => "Slash".to_string(),
            "semicolon" => "Semicolon".to_string(),
            "apostrophe" => "Quote".to_string(),
            "bracketleft" => "BracketLeft".to_string(),
            "bracketright" => "BracketRight".to_string(),
            "backslash" => "Backslash".to_string(),
            _ => {
                let mut key = rest.chars();
                key.next().map(|first| first.to_uppercase().chain(key).collect()).unwrap_or_default()
            }
        };
        if !key_name.is_empty() {
            parts.push(key_name);
        }
        parts.join("+")
    }
}

/// KDE's global shortcuts (System Settings → Shortcuts), which KDE's own apps register through KGlobalAccel: DigUp's
/// component there has one action, the panel, with DigUp's shortcut as its default. A key the person sets there stays.
#[cfg(target_os = "linux")]
pub mod kde {
    use std::sync::atomic::{AtomicU64, Ordering};
    use std::sync::{Mutex, OnceLock};
    use std::thread::JoinHandle;
    use std::time::Duration;
    use zbus::blocking::{Connection, Proxy};
    use zbus::zvariant::OwnedObjectPath;

    const SERVICE: &str = "org.kde.kglobalaccel";
    const DBUS_TIMEOUT: Duration = Duration::from_secs(1);
    /// The component, the action, and their names as System Settings shows them (sent as a slice: `as` on D-Bus).
    const ACTION: [&str; 4] = ["com.abdurrahim.DigUp", "toggle-panel", "DigUp", "Show or Hide the Search Panel"];
    // KGlobalAccel's flags (kglobalacceld.h), and Qt's modifiers in a key code.
    const SET_PRESENT: u32 = 2;
    const IS_DEFAULT: u32 = 8;
    const SHIFT: i32 = 0x0200_0000;
    const CTRL: i32 = 0x0400_0000;
    const ALT: i32 = 0x0800_0000;
    const META: i32 = 0x1000_0000;
    const KEYPAD: i32 = 0x2000_0000;
    const GROUP_SWITCH: i32 = 0x4000_0000;
    const MODIFIER_MASK: i32 = SHIFT | CTRL | ALT | META | KEYPAD | GROUP_SWITCH;
    const F1: i32 = 0x0100_0030;

    static GENERATION: AtomicU64 = AtomicU64::new(0);
    static LISTENER_CONN: OnceLock<Mutex<Option<Connection>>> = OnceLock::new();
    static LISTENER_THREAD: OnceLock<Mutex<Option<JoinHandle<()>>>> = OnceLock::new();

    fn listener_conn() -> &'static Mutex<Option<Connection>> {
        LISTENER_CONN.get_or_init(|| Mutex::new(None))
    }

    fn listener_thread() -> &'static Mutex<Option<JoinHandle<()>>> {
        LISTENER_THREAD.get_or_init(|| Mutex::new(None))
    }

    fn is_current(generation: u64) -> bool {
        GENERATION.load(Ordering::SeqCst) == generation
    }

    fn session_connection() -> zbus::Result<Connection> {
        zbus::blocking::connection::Builder::session()?
            .method_timeout(DBUS_TIMEOUT)
            .build()
    }

    /// A KDE session with its shortcut service (already running or D-Bus activatable during early login).
    pub fn available() -> bool {
        let kde = std::env::var("XDG_CURRENT_DESKTOP")
            .is_ok_and(|desktops| desktops.split(':').any(|desktop| desktop.eq_ignore_ascii_case("KDE")));
        if !kde {
            return false;
        }
        let Ok(connection) = session_connection() else { return false };
        let has_owner = connection
            .call_method(
                Some("org.freedesktop.DBus"),
                "/org/freedesktop/DBus",
                Some("org.freedesktop.DBus"),
                "NameHasOwner",
                &(SERVICE,),
            )
            .is_ok_and(|reply| reply.body().deserialize::<bool>().unwrap_or(false));
        if has_owner {
            return true;
        }
        connection
            .call_method(
                Some("org.freedesktop.DBus"),
                "/org/freedesktop/DBus",
                Some("org.freedesktop.DBus"),
                "ListActivatableNames",
                &(),
            )
            .is_ok_and(|reply| {
                reply
                    .body()
                    .deserialize::<Vec<String>>()
                    .is_ok_and(|names| names.iter().any(|name| name == SERVICE))
            })
    }

    fn service(connection: &Connection) -> zbus::Result<Proxy<'static>> {
        Proxy::new(connection, SERVICE, "/kglobalaccel", "org.kde.KGlobalAccel")
    }

    /// Registers the panel's action with `accelerator` (Tauri's form) as its default, then runs `pressed` on a thread of
    /// its own each time the key is pressed while DigUp runs. Automatically re-registers if `kglobalacceld` restarts,
    /// and replaces or closes any previous listener cleanly via an `AtomicU64` generation guard.
    pub fn listen(accelerator: &str, pressed: impl Fn() + Send + 'static) -> Result<(), String> {
        let key = to_qt(accelerator)?;
        let my_gen = GENERATION.fetch_add(1, Ordering::SeqCst) + 1;
        // Close any previous listener connection and join its thread so two threads can never double-toggle.
        let prev_conn = listener_conn().lock().unwrap_or_else(|e| e.into_inner()).take();
        if let Some(prev) = prev_conn {
            let _ = prev.close();
        }
        let prev_thread = listener_thread().lock().unwrap_or_else(|e| e.into_inner()).take();
        if let Some(prev_thread) = prev_thread {
            if prev_thread.thread().id() != std::thread::current().id() {
                let _ = prev_thread.join();
            }
        }

        let (ready_tx, ready_rx) = std::sync::mpsc::channel();
        let handle = std::thread::Builder::new()
            .name("digup-kde-hotkey".into())
            .spawn(move || {
                let mut initial_ready = Some(ready_tx);
                while is_current(my_gen) {
                    let register = || -> zbus::Result<_> {
                        let connection = session_connection()?;
                        let accel = service(&connection)?;
                        // A key sequence is always four ints on D-Bus (unused ones 0): KDE reads four, and one short aborts it.
                        let keys = vec![(vec![key, 0, 0, 0],)];
                        accel.call_method("doRegister", &(ACTION.as_slice(),))?;
                        // Active, then the default, as KDE's own library does. Without NoAutoloading, a key the person chose
                        // stays and comes back instead of ours.
                        accel.call_method("setShortcutKeys", &(ACTION.as_slice(), &keys, SET_PRESENT))?;
                        accel.call_method("setShortcutKeys", &(ACTION.as_slice(), &keys, IS_DEFAULT))?;
                        let path: OwnedObjectPath = accel.call("getComponent", &(ACTION[0],))?;
                        let component = Proxy::new(&connection, SERVICE, path, "org.kde.kglobalaccel.Component")?;
                        let signals = component.receive_signal("globalShortcutPressed")?;
                        let dbus = Proxy::new(&connection, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus")?;
                        let owner_signals = dbus.receive_signal_with_args("NameOwnerChanged", &[(0, SERVICE)])?;
                        Ok((connection, signals, owner_signals))
                    };
                    let (connection, signals, owner_signals) = match register() {
                        Ok(registered) => registered,
                        Err(error) => {
                            if let Some(tx) = initial_ready.take() {
                                let _ = tx.send(Err(error.to_string()));
                                return;
                            }
                            for _ in 0..10 {
                                if !is_current(my_gen) {
                                    return;
                                }
                                std::thread::sleep(Duration::from_millis(100));
                            }
                            continue;
                        }
                    };
                    {
                        let mut slot = listener_conn().lock().unwrap_or_else(|e| e.into_inner());
                        if !is_current(my_gen) {
                            drop(slot);
                            let _ = connection.close();
                            return;
                        }
                        *slot = Some(connection.clone());
                    }
                    if let Some(tx) = initial_ready.take() {
                        let _ = tx.send(Ok(()));
                    }
                    // Watch for kglobalacceld restarts; closing the connection breaks out of `signals` so we re-register.
                    let watch_conn = connection.clone();
                    let _ = std::thread::Builder::new().name("digup-kde-watch".into()).spawn(move || {
                        for msg in owner_signals {
                            if !is_current(my_gen) {
                                break;
                            }
                            if let Ok((_name, old_owner, new_owner)) = msg.body().deserialize::<(String, String, String)>() {
                                if !new_owner.is_empty() && old_owner != new_owner {
                                    let _ = watch_conn.close();
                                    break;
                                }
                            }
                        }
                    });
                    for message in signals {
                        if !is_current(my_gen) {
                            break;
                        }
                        if let Ok((_, action, _)) = message.body().deserialize::<(String, String, i64)>() {
                            if action == ACTION[1] && is_current(my_gen) {
                                pressed();
                            }
                        }
                    }
                    let _ = connection.close();
                    if !is_current(my_gen) {
                        break;
                    }
                    for _ in 0..5 {
                        if !is_current(my_gen) {
                            return;
                        }
                        std::thread::sleep(Duration::from_millis(100));
                    }
                }
            })
            .map_err(|error| error.to_string())?;
        *listener_thread().lock().unwrap_or_else(|e| e.into_inner()) = Some(handle);
        ready_rx
            .recv_timeout(Duration::from_secs(5))
            .map_err(|_| "KDE's shortcut service didn't answer".to_string())?
    }

    pub(super) fn parse_current_key(keys: &[(Vec<i32>,)]) -> Option<String> {
        keys.first()
            .and_then(|(chords,)| chords.first())
            .copied()
            .filter(|&key| (key & !MODIFIER_MASK) != 0)
            .map(shown)
            .filter(|text| !text.is_empty())
    }

    /// DigUp's key as KDE has it now ("Ctrl+Shift+Space"), once registered.
    pub fn current() -> Option<String> {
        let connection = session_connection().ok()?;
        let keys: Vec<(Vec<i32>,)> = service(&connection).ok()?.call("shortcutKeys", &(ACTION.as_slice(),)).ok()?;
        parse_current_key(&keys)
    }

    /// DigUp quits: the key is free again until it runs, and the D-Bus listener shuts down cleanly.
    pub fn stop() {
        GENERATION.fetch_add(1, Ordering::SeqCst);
        let existing = listener_conn().lock().unwrap_or_else(|e| e.into_inner()).take();
        if let Some(conn) = existing {
            let _ = conn.close();
        }
        if let Ok(connection) = session_connection() {
            if let Ok(accel) = service(&connection) {
                let _ = accel.call_method("setInactive", &(ACTION.as_slice(),));
            }
        }
        let prev_thread = listener_thread().lock().unwrap_or_else(|e| e.into_inner()).take();
        if let Some(prev_thread) = prev_thread {
            if prev_thread.thread().id() != std::thread::current().id() {
                let _ = prev_thread.join();
            }
        }
    }

    /// Tauri's form of a shortcut ("CommandOrControl+Shift+Space") as Qt's key code.
    pub fn to_qt(accelerator: &str) -> Result<i32, String> {
        let parts: Vec<&str> = accelerator.split('+').map(str::trim).collect();
        let (key, modifiers) = parts.split_last().ok_or("no key")?;
        let mut code = 0;
        for modifier in modifiers {
            code |= match modifier.to_ascii_lowercase().as_str() {
                "commandorcontrol" | "cmdorctrl" | "control" | "ctrl" => CTRL,
                "shift" => SHIFT,
                "alt" | "option" => ALT,
                "super" | "meta" | "command" | "cmd" => META,
                _ => return Err(format!("{accelerator}: {modifier} isn't a key KDE knows")),
            };
        }
        let upper = key.to_ascii_uppercase();
        let function = upper.strip_prefix('F').and_then(|number| number.parse::<i32>().ok()).filter(|n| (1..=24).contains(n));
        code |= match (upper.as_str(), function) {
            ("SPACE", _) => 0x20,
            ("ESCAPE" | "ESC", _) => 0x0100_0000,
            ("TAB", _) => 0x0100_0001,
            ("BACKSPACE", _) => 0x0100_0003,
            ("ENTER" | "RETURN", _) => 0x0100_0004,
            ("INSERT", _) => 0x0100_0006,
            ("DELETE", _) => 0x0100_0007,
            ("HOME", _) => 0x0100_0010,
            ("END", _) => 0x0100_0011,
            ("LEFT" | "ARROWLEFT", _) => 0x0100_0012,
            ("UP" | "ARROWUP", _) => 0x0100_0013,
            ("RIGHT" | "ARROWRIGHT", _) => 0x0100_0014,
            ("DOWN" | "ARROWDOWN", _) => 0x0100_0015,
            ("PAGEUP" | "PAGE_UP", _) => 0x0100_0016,
            ("PAGEDOWN" | "PAGE_DOWN", _) => 0x0100_0017,
            ("BACKQUOTE" | "GRAVE", _) => 0x60,
            ("MINUS", _) => 0x2d,
            ("EQUAL", _) => 0x3d,
            ("COMMA", _) => 0x2c,
            ("PERIOD", _) => 0x2e,
            ("SLASH", _) => 0x2f,
            ("SEMICOLON", _) => 0x3b,
            ("QUOTE" | "APOSTROPHE", _) => 0x27,
            ("BRACKETLEFT", _) => 0x5b,
            ("BRACKETRIGHT", _) => 0x5d,
            ("BACKSLASH", _) => 0x5c,
            (_, Some(number)) => F1 + number - 1,
            (one, None) if one.len() == 1 && one.chars().all(|c| c.is_ascii_alphanumeric()) => one.as_bytes()[0] as i32,
            _ => return Err(format!("{accelerator}: {key} isn't a key KDE knows")),
        };
        Ok(code)
    }

    /// A Qt key code in the words of the panel and setup: "Ctrl+Shift+Space".
    pub fn shown(code: i32) -> String {
        let key = code & !MODIFIER_MASK;
        if key == 0 {
            return String::new();
        }
        let mut parts = Vec::new();
        for (flag, name) in [(META, "Meta"), (CTRL, "Ctrl"), (ALT, "Alt"), (SHIFT, "Shift")] {
            if code & flag != 0 {
                parts.push(name.to_string());
            }
        }
        parts.push(match key {
            0x20 => "Space".to_string(),
            0x0100_0000 => "Escape".to_string(),
            0x0100_0001 | 0x0100_0002 => "Tab".to_string(),
            0x0100_0003 => "Backspace".to_string(),
            0x0100_0004 | 0x0100_0005 => "Enter".to_string(),
            0x0100_0006 => "Insert".to_string(),
            0x0100_0007 => "Delete".to_string(),
            0x0100_0010 => "Home".to_string(),
            0x0100_0011 => "End".to_string(),
            0x0100_0012 => "Left".to_string(),
            0x0100_0013 => "Up".to_string(),
            0x0100_0014 => "Right".to_string(),
            0x0100_0015 => "Down".to_string(),
            0x0100_0016 => "PageUp".to_string(),
            0x0100_0017 => "PageDown".to_string(),
            _ if (F1..F1 + 35).contains(&key) => format!("F{}", key - F1 + 1),
            _ => char::from_u32(key as u32)
                .filter(|c| !c.is_control())
                .map(String::from)
                .unwrap_or_else(|| format!("{key:#x}")),
        });
        parts.join("+")
    }
}

/// Pure event-stream state machine for Windows 11's Copilot key (`Win + Shift + F23`), avoiding `GetAsyncKeyState`
/// timing races during fast hardware chords while recovering stuck modifiers across UAC / Lock screen.
#[cfg(any(windows, test))]
mod copilot_state {
    use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU8, Ordering};

    pub const VK_LWIN: u32 = 0x5B;
    pub const VK_RWIN: u32 = 0x5C;
    pub const VK_LSHIFT: u32 = 0xA0;
    pub const VK_RSHIFT: u32 = 0xA1;
    pub const VK_F23: u32 = 0x86;
    pub const VK_NONAME: u32 = 0xFC;

    const BIT_LWIN: u8 = 1 << 0;
    const BIT_RWIN: u8 = 1 << 1;
    const BIT_LSHIFT: u8 = 1 << 2;
    const BIT_RSHIFT: u8 = 1 << 3;
    const WIN_MASK: u8 = BIT_LWIN | BIT_RWIN;
    const SHIFT_MASK: u8 = BIT_LSHIFT | BIT_RSHIFT;
    const STALE_MODS_MS: u32 = 500;
    const STALE_SUPPRESSED_MS: u32 = 2_000;

    #[derive(Clone, Copy, Debug, PartialEq, Eq)]
    pub enum Action {
        Pass,
        Consume,
        TriggerAndConsume,
    }

    pub struct State {
        mods: AtomicU8,
        mods_at_ms: AtomicU32,
        suppressed: AtomicBool,
        consume_next_f23_up: AtomicBool,
        suppressed_at_ms: AtomicU32,
    }

    impl State {
        pub const fn new() -> Self {
            Self {
                mods: AtomicU8::new(0),
                mods_at_ms: AtomicU32::new(0),
                suppressed: AtomicBool::new(false),
                consume_next_f23_up: AtomicBool::new(false),
                suppressed_at_ms: AtomicU32::new(0),
            }
        }

        pub fn reset(&self) {
            self.mods.store(0, Ordering::SeqCst);
            self.mods_at_ms.store(0, Ordering::SeqCst);
            self.suppressed.store(false, Ordering::SeqCst);
            self.consume_next_f23_up.store(false, Ordering::SeqCst);
            self.suppressed_at_ms.store(0, Ordering::SeqCst);
        }

        #[cfg_attr(not(test), allow(dead_code))]
        pub fn on_key(&self, vk: u32, is_down: bool, time_ms: u32) -> Action {
            self.on_key_with_probe(vk, is_down, time_ms, |_| true)
        }

        /// Processes a low-level keyboard event. When tracked modifier bits are older than 500 ms (e.g. after `Win+L`
        /// lock screen or UAC dropped `LWin↑`/`LShift↑`), `is_physically_down` (`GetAsyncKeyState(vk) < 0` on Windows)
        /// verifies whether each tracked modifier is still actually held and clears stale bits.
        pub fn on_key_with_probe(
            &self,
            vk: u32,
            is_down: bool,
            time_ms: u32,
            is_physically_down: impl Fn(u32) -> bool,
        ) -> Action {
            if vk == VK_NONAME {
                return Action::Pass;
            }
            if let Some(bit) = match vk {
                VK_LWIN => Some(BIT_LWIN),
                VK_RWIN => Some(BIT_RWIN),
                VK_LSHIFT => Some(BIT_LSHIFT),
                VK_RSHIFT => Some(BIT_RSHIFT),
                _ => None,
            } {
                if is_down {
                    self.mods.fetch_or(bit, Ordering::SeqCst);
                } else {
                    let prev = self.mods.fetch_and(!bit, Ordering::SeqCst);
                    let now = prev & !bit;
                    if (now & WIN_MASK) == 0 || (now & SHIFT_MASK) == 0 {
                        // Clear active hold suppression so a quick subsequent Copilot press triggers cleanly, while
                        // keeping `consume_next_f23_up` armed briefly so a trailing `F23↑` is still consumed.
                        self.suppressed.store(false, Ordering::SeqCst);
                    }
                }
                self.mods_at_ms.store(time_ms, Ordering::SeqCst);
                return Action::Pass;
            }

            if vk != VK_F23 {
                return Action::Pass;
            }

            if is_down {
                let mut mods = self.mods.load(Ordering::SeqCst);
                if mods != 0 {
                    let age = time_ms.wrapping_sub(self.mods_at_ms.load(Ordering::SeqCst));
                    if age > STALE_MODS_MS {
                        for (bit, mod_vk) in [
                            (BIT_LWIN, VK_LWIN),
                            (BIT_RWIN, VK_RWIN),
                            (BIT_LSHIFT, VK_LSHIFT),
                            (BIT_RSHIFT, VK_RSHIFT),
                        ] {
                            if (mods & bit) != 0 && !is_physically_down(mod_vk) {
                                self.mods.fetch_and(!bit, Ordering::SeqCst);
                            }
                        }
                        mods = self.mods.load(Ordering::SeqCst);
                        if (mods & WIN_MASK) == 0 || (mods & SHIFT_MASK) == 0 {
                            self.suppressed.store(false, Ordering::SeqCst);
                        }
                    }
                }
                if (mods & WIN_MASK) != 0 && (mods & SHIFT_MASK) != 0 {
                    if self.suppressed.load(Ordering::SeqCst) {
                        let elapsed = time_ms.wrapping_sub(self.suppressed_at_ms.load(Ordering::SeqCst));
                        if elapsed < STALE_SUPPRESSED_MS {
                            self.suppressed_at_ms.store(time_ms, Ordering::SeqCst);
                            return Action::Consume;
                        }
                    }
                    self.suppressed_at_ms.store(time_ms, Ordering::SeqCst);
                    self.suppressed.store(true, Ordering::SeqCst);
                    self.consume_next_f23_up.store(true, Ordering::SeqCst);
                    return Action::TriggerAndConsume;
                }
                self.consume_next_f23_up.store(false, Ordering::SeqCst);
            } else {
                let was_suppressed = self.suppressed.swap(false, Ordering::SeqCst);
                let had_trailing = self.consume_next_f23_up.swap(false, Ordering::SeqCst);
                if was_suppressed
                    || (had_trailing
                        && time_ms.wrapping_sub(self.suppressed_at_ms.load(Ordering::SeqCst))
                            < STALE_SUPPRESSED_MS)
                {
                    return Action::Consume;
                }
            }
            Action::Pass
        }
    }
}

/// Windows 11 physical Copilot key interceptor (`Left Win + Left Shift + F23`).
///
/// Windows Explorer reserves `Win+Shift+F23` at login so `RegisterHotKey` fails, and Windows Settings' built-in
/// remapper only allows signed MSIX apps. When enabled by the user, this spawns a dedicated low-level keyboard hook
/// (`WH_KEYBOARD_LL`) thread that consumes `VK_F23` while Win+Shift are down, injects a harmless `VK_NONAME` (`0xFC`)
/// mask key synchronously on `F23↓` so releasing `LWin` <1 ms later cannot pop up the Start Menu, and dispatches
/// `toggle_panel` on a separate worker thread.
#[cfg(windows)]
pub mod copilot {
    use super::copilot_state::{self, Action, State};
    use std::sync::{mpsc, Mutex, OnceLock};
    use std::thread::JoinHandle;
    use windows_sys::Win32::Foundation::{LPARAM, LRESULT, WPARAM};
    use windows_sys::Win32::System::Threading::GetCurrentThreadId;
    use windows_sys::Win32::UI::Input::KeyboardAndMouse::{
        GetAsyncKeyState, SendInput, INPUT, INPUT_0, INPUT_KEYBOARD, KEYBDINPUT, KEYEVENTF_KEYUP,
    };
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        CallNextHookEx, GetMessageW, PeekMessageW, PostThreadMessageW, SetWindowsHookExW, UnhookWindowsHookEx,
        KBDLLHOOKSTRUCT, LLKHF_INJECTED, MSG, PM_NOREMOVE, WH_KEYBOARD_LL, WM_KEYDOWN, WM_KEYUP, WM_QUIT,
        WM_SYSKEYDOWN, WM_SYSKEYUP,
    };

    const VK_NONAME: u16 = copilot_state::VK_NONAME as u16;
    const MASK_EXTRA_INFO: usize = 0x4449_4755; // "DIGU"

    struct ActiveHook {
        thread_id: u32,
        hook_thread: JoinHandle<()>,
        dispatch_thread: JoinHandle<()>,
    }

    static ACTIVE: OnceLock<Mutex<Option<ActiveHook>>> = OnceLock::new();
    static TRIGGER_TX: OnceLock<Mutex<Option<mpsc::Sender<()>>>> = OnceLock::new();
    static STATE: State = State::new();

    fn active_lock() -> &'static Mutex<Option<ActiveHook>> {
        ACTIVE.get_or_init(|| Mutex::new(None))
    }

    fn trigger_lock() -> &'static Mutex<Option<mpsc::Sender<()>>> {
        TRIGGER_TX.get_or_init(|| Mutex::new(None))
    }

    pub fn start(on_trigger: impl Fn() + Send + Sync + 'static) -> Result<(), String> {
        let mut active = active_lock().lock().unwrap_or_else(|e| e.into_inner());
        if active.is_some() {
            return Ok(());
        }
        STATE.reset();

        // Dispatch the user callback off the hook thread so `hook_proc` returns promptly without risking Windows'
        // LowLevelHooksTimeout.
        let (tx, rx) = mpsc::channel::<()>();
        *trigger_lock().lock().unwrap_or_else(|e| e.into_inner()) = Some(tx);
        let dispatch_thread = std::thread::spawn(move || {
            while rx.recv().is_ok() {
                on_trigger();
            }
        });

        let (ready_tx, ready_rx) = mpsc::channel::<Result<u32, String>>();
        let hook_thread = std::thread::spawn(move || unsafe {
            let tid = GetCurrentThreadId();
            let mut msg: MSG = std::mem::zeroed();
            // Force Win32 message queue creation BEFORE SetWindowsHookExW and BEFORE signaling ready so that
            // PostThreadMessageW(tid, WM_QUIT, 0, 0) from stop() can never race ahead of queue creation.
            PeekMessageW(&mut msg, std::ptr::null_mut(), 0, 0, PM_NOREMOVE);
            let hook = SetWindowsHookExW(WH_KEYBOARD_LL, Some(hook_proc), std::ptr::null_mut(), 0);
            if hook.is_null() {
                let _ = ready_tx.send(Err("Windows wouldn't install the Copilot key listener.".into()));
                return;
            }
            let _ = ready_tx.send(Ok(tid));
            while GetMessageW(&mut msg, std::ptr::null_mut(), 0, 0) > 0 {}
            UnhookWindowsHookEx(hook);
            STATE.reset();
        });

        match ready_rx.recv() {
            Ok(Ok(thread_id)) => {
                *active = Some(ActiveHook { thread_id, hook_thread, dispatch_thread });
                Ok(())
            }
            Ok(Err(error)) => {
                *trigger_lock().lock().unwrap_or_else(|e| e.into_inner()) = None;
                let _ = hook_thread.join();
                let _ = dispatch_thread.join();
                Err(error)
            }
            Err(_) => {
                *trigger_lock().lock().unwrap_or_else(|e| e.into_inner()) = None;
                let _ = hook_thread.join();
                let _ = dispatch_thread.join();
                Err("The Copilot key listener stopped unexpectedly.".into())
            }
        }
    }

    pub fn stop() {
        // Hold `active_lock` across teardown so a concurrent `start()` cannot race on `TRIGGER_TX` or `STATE`.
        let mut active = active_lock().lock().unwrap_or_else(|e| e.into_inner());
        let existing = active.take();
        *trigger_lock().lock().unwrap_or_else(|e| e.into_inner()) = None;
        if let Some(hook) = existing {
            for _ in 0..20 {
                if unsafe { PostThreadMessageW(hook.thread_id, WM_QUIT, 0, 0) } != 0 {
                    break;
                }
                std::thread::sleep(std::time::Duration::from_millis(10));
            }
            let _ = hook.hook_thread.join();
            let _ = hook.dispatch_thread.join();
            STATE.reset();
        }
    }

    /// Injects an unassigned dummy key synchronously so releasing `LWin` after swallowing `F23` does not open the
    /// Start Menu even on hardware Copilot keys whose full chord completes in <1 ms.
    unsafe fn mask_win_key() {
        let inputs = [
            INPUT {
                r#type: INPUT_KEYBOARD,
                Anonymous: INPUT_0 {
                    ki: KEYBDINPUT {
                        wVk: VK_NONAME,
                        wScan: 0,
                        dwFlags: 0,
                        time: 0,
                        dwExtraInfo: MASK_EXTRA_INFO,
                    },
                },
            },
            INPUT {
                r#type: INPUT_KEYBOARD,
                Anonymous: INPUT_0 {
                    ki: KEYBDINPUT {
                        wVk: VK_NONAME,
                        wScan: 0,
                        dwFlags: KEYEVENTF_KEYUP,
                        time: 0,
                        dwExtraInfo: MASK_EXTRA_INFO,
                    },
                },
            },
        ];
        SendInput(inputs.len() as u32, inputs.as_ptr(), std::mem::size_of::<INPUT>() as i32);
    }

    unsafe extern "system" fn hook_proc(code: i32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
        if code >= 0 && lparam != 0 {
            let kb = &*(lparam as *const KBDLLHOOKSTRUCT);
            // Fast-pass our own injected `VK_NONAME` mask key (and any `VK_NONAME`) so synchronous `SendInput`
            // re-entry never touches hook state or loops.
            if kb.vkCode == copilot_state::VK_NONAME
                || ((kb.flags & LLKHF_INJECTED) != 0 && kb.dwExtraInfo == MASK_EXTRA_INFO)
            {
                return CallNextHookEx(std::ptr::null_mut(), code, wparam, lparam);
            }
            let is_down = match wparam as u32 {
                WM_KEYDOWN | WM_SYSKEYDOWN => Some(true),
                WM_KEYUP | WM_SYSKEYUP => Some(false),
                _ => None,
            };
            if let Some(is_down) = is_down {
                let action = STATE.on_key_with_probe(kb.vkCode, is_down, kb.time, |vk| {
                    GetAsyncKeyState(vk as i32) < 0
                });
                match action {
                    Action::Pass => {}
                    Action::Consume => return 1,
                    Action::TriggerAndConsume => {
                        mask_win_key();
                        if let Ok(guard) = trigger_lock().try_lock() {
                            if let Some(tx) = guard.as_ref() {
                                let _ = tx.send(());
                            }
                        }
                        return 1;
                    }
                }
            }
        }
        CallNextHookEx(std::ptr::null_mut(), code, wparam, lparam)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::OsStr;

    #[test]
    fn toggle_command_prefers_appimage_then_unpacked_apprun() {
        let dir = std::env::temp_dir().join(format!("digup-hotkey-apprun-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let apprun = dir.join("AppRun");
        std::fs::write(&apprun, "#!/bin/sh\n").unwrap();

        assert_eq!(
            resolve_toggle_program(Some(OsStr::new("/opt/DigUp.AppImage")), Some(dir.as_os_str()), Some(PathBuf::from("/usr/bin/digup"))),
            PathBuf::from("/opt/DigUp.AppImage")
        );
        assert_eq!(
            resolve_toggle_program(None, Some(dir.as_os_str()), Some(PathBuf::from("/tmp/inner/digup-shell"))),
            apprun
        );
        assert_eq!(
            resolve_toggle_program(Some(OsStr::new("")), Some(OsStr::new("")), Some(PathBuf::from("/usr/bin/digup-shell"))),
            PathBuf::from("/usr/bin/digup-shell")
        );
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn copilot_state_tracks_modifiers_and_recovers_from_missed_keyup() {
        use copilot_state::{Action, State, VK_F23, VK_LSHIFT, VK_LWIN, VK_NONAME};
        let s = State::new();
        // Normal hardware Copilot sequence: LWin↓, LShift↓, F23↓, F23↑, LShift↑, LWin↑.
        assert_eq!(s.on_key(VK_LWIN, true, 100), Action::Pass);
        assert_eq!(s.on_key(VK_LSHIFT, true, 101), Action::Pass);
        assert_eq!(s.on_key(VK_F23, true, 102), Action::TriggerAndConsume);
        // Key repeat while held must be consumed without re-triggering.
        assert_eq!(s.on_key(VK_F23, true, 400), Action::Consume);
        assert_eq!(s.on_key(VK_NONAME, true, 405), Action::Pass);
        assert_eq!(s.on_key(VK_F23, false, 420), Action::Consume);
        assert_eq!(s.on_key(VK_LSHIFT, false, 421), Action::Pass);
        assert_eq!(s.on_key(VK_LWIN, false, 422), Action::Pass);

        // Bare F23 without modifiers passes through.
        assert_eq!(s.on_key(VK_F23, true, 500), Action::Pass);

        // Missed F23↑ cleared when Win/Shift release.
        assert_eq!(s.on_key(VK_LWIN, true, 600), Action::Pass);
        assert_eq!(s.on_key(VK_LSHIFT, true, 601), Action::Pass);
        assert_eq!(s.on_key(VK_F23, true, 602), Action::TriggerAndConsume);
        assert_eq!(s.on_key(VK_LSHIFT, false, 650), Action::Pass);
        assert_eq!(s.on_key(VK_LWIN, false, 651), Action::Pass);
        // Next Copilot press must trigger cleanly even though previous F23↑ was lost.
        assert_eq!(s.on_key(VK_LWIN, true, 700), Action::Pass);
        assert_eq!(s.on_key(VK_LSHIFT, true, 701), Action::Pass);
        assert_eq!(s.on_key(VK_F23, true, 702), Action::TriggerAndConsume);

        // Missed F23↑ AND missed modifier releases recover after stale timestamp gap.
        assert_eq!(s.on_key(VK_F23, true, 3000), Action::TriggerAndConsume);

        // Reset clears tracked modifiers and suppression completely.
        s.reset();
        assert_eq!(s.on_key(VK_F23, true, 3100), Action::Pass);
        assert_eq!(s.on_key(VK_F23, false, 3110), Action::Pass);
    }

    #[test]
    fn copilot_state_recovers_stuck_modifiers_via_async_key_probe() {
        use copilot_state::{Action, State, VK_F23, VK_LSHIFT, VK_LWIN};
        let s = State::new();
        // Simulate Win+L / UAC dropping LWin↑ and LShift↑.
        assert_eq!(s.on_key_with_probe(VK_LWIN, true, 1_000, |_| true), Action::Pass);
        assert_eq!(s.on_key_with_probe(VK_LSHIFT, true, 1_001, |_| true), Action::Pass);
        // Within 500 ms, hardware chord trusts event stream without probing (even if probe returns false).
        assert_eq!(s.on_key_with_probe(VK_F23, true, 1_100, |_| false), Action::TriggerAndConsume);
        assert_eq!(s.on_key_with_probe(VK_F23, false, 1_101, |_| false), Action::Consume);
        // After >500 ms with modifiers physically released (probe returns false), stale bits clear and bare F23 passes.
        assert_eq!(s.on_key_with_probe(VK_F23, true, 1_700, |_| false), Action::Pass);

        // If user genuinely keeps LWin+LShift held for >500 ms (probe returns true), F23 still triggers.
        assert_eq!(s.on_key_with_probe(VK_LWIN, true, 2_000, |_| true), Action::Pass);
        assert_eq!(s.on_key_with_probe(VK_LSHIFT, true, 2_001, |_| true), Action::Pass);
        assert_eq!(s.on_key_with_probe(VK_F23, true, 2_700, |_| true), Action::TriggerAndConsume);
    }

    #[test]
    fn copilot_state_consumes_one_trailing_f23_up_after_modifiers_release_first() {
        use copilot_state::{Action, State, VK_F23, VK_LSHIFT, VK_LWIN};
        let s = State::new();
        // Modifiers release before F23↑: the single matching trailing F23↑ must still be consumed.
        assert_eq!(s.on_key(VK_LWIN, true, 100), Action::Pass);
        assert_eq!(s.on_key(VK_LSHIFT, true, 101), Action::Pass);
        assert_eq!(s.on_key(VK_F23, true, 102), Action::TriggerAndConsume);
        assert_eq!(s.on_key(VK_LSHIFT, false, 110), Action::Pass);
        assert_eq!(s.on_key(VK_LWIN, false, 111), Action::Pass);
        assert_eq!(s.on_key(VK_F23, false, 120), Action::Consume);
        // A second stray F23↑ passes through.
        assert_eq!(s.on_key(VK_F23, false, 130), Action::Pass);

        // If F23↑ is lost and the user later presses a bare F23, bare F23↓ clears the armed flag so its F23↑ passes.
        assert_eq!(s.on_key(VK_LWIN, true, 200), Action::Pass);
        assert_eq!(s.on_key(VK_LSHIFT, true, 201), Action::Pass);
        assert_eq!(s.on_key(VK_F23, true, 202), Action::TriggerAndConsume);
        assert_eq!(s.on_key(VK_LSHIFT, false, 210), Action::Pass);
        assert_eq!(s.on_key(VK_LWIN, false, 211), Action::Pass);
        assert_eq!(s.on_key(VK_F23, true, 250), Action::Pass);
        assert_eq!(s.on_key(VK_F23, false, 260), Action::Pass);

        // If modifiers stay held past STALE_SUPPRESSED_MS (2000ms), F23↑ is still consumed while chord is held.
        assert_eq!(s.on_key(VK_LWIN, true, 1_000), Action::Pass);
        assert_eq!(s.on_key(VK_LSHIFT, true, 1_001), Action::Pass);
        assert_eq!(s.on_key(VK_F23, true, 1_002), Action::TriggerAndConsume);
        assert_eq!(s.on_key(VK_F23, false, 4_000), Action::Consume);

        // A stale trailing F23↑ after modifiers released >= 2000ms earlier passes through.
        assert_eq!(s.on_key(VK_LWIN, true, 5_000), Action::Pass);
        assert_eq!(s.on_key(VK_LSHIFT, true, 5_001), Action::Pass);
        assert_eq!(s.on_key(VK_F23, true, 5_002), Action::TriggerAndConsume);
        assert_eq!(s.on_key(VK_LSHIFT, false, 5_010), Action::Pass);
        assert_eq!(s.on_key(VK_LWIN, false, 5_011), Action::Pass);
        assert_eq!(s.on_key(VK_F23, false, 7_500), Action::Pass);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn gnome_shown_handles_malformed_empty_tags_and_lowercase_modifiers() {
        assert_eq!(gnome::shown("<>space"), "Space");
        assert_eq!(gnome::shown("<>"), "");
        assert_eq!(gnome::shown("<><control><shift>space"), "Ctrl+Shift+Space");
        assert_eq!(gnome::shown("<super><alt>return"), "Super+Alt+Enter");
        assert_eq!(gnome::shown("<primary><mod1>page_up"), "Ctrl+Alt+PageUp");
        assert_eq!(gnome::shown("<mod4>k"), "Super+K");
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn gnome_and_kde_map_all_shortcut_keys_and_filter_unbound() {
        // GNOME "disabled" and empty bindings must normalize to None.
        assert_eq!(gnome::normalize_binding(""), None);
        assert_eq!(gnome::normalize_binding("disabled"), None);
        assert_eq!(gnome::normalize_binding("Disabled"), None);
        assert_eq!(gnome::shown("disabled"), "");
        assert_eq!(gnome::normalize_binding("<Control><Shift>space"), Some("<Control><Shift>space".into()));

        // KDE unbound [([0, 0, 0, 0],)] must return None, never Some("\0").
        assert_eq!(kde::parse_current_key(&[(vec![0, 0, 0, 0],)]), None);
        assert_eq!(kde::shown(0), "");
        // KeypadModifier (0x2000_0000) and GroupSwitchModifier (0x4000_0000) must be masked off.
        assert_eq!(kde::shown(0x0400_0000 | 0x2000_0000 | 0x0100_0012), "Ctrl+Left");
        assert_eq!(kde::shown(0x0200_0000 | 0x0100_0002), "Shift+Tab");

        // All 18 previously missing keys from shell/ui/shortcut.js must succeed in both GNOME and KDE.
        let keys = [
            ("Up", "<Control>Up", "Ctrl+Up"),
            ("Down", "<Control>Down", "Ctrl+Down"),
            ("Left", "<Control>Left", "Ctrl+Left"),
            ("Right", "<Control>Right", "Ctrl+Right"),
            ("Backspace", "<Control>BackSpace", "Ctrl+Backspace"),
            ("Delete", "<Control>Delete", "Ctrl+Delete"),
            ("Home", "<Control>Home", "Ctrl+Home"),
            ("End", "<Control>End", "Ctrl+End"),
            ("PageUp", "<Control>Page_Up", "Ctrl+PageUp"),
            ("PageDown", "<Control>Page_Down", "Ctrl+PageDown"),
            ("Insert", "<Control>Insert", "Ctrl+Insert"),
            ("Minus", "<Control>minus", "Ctrl+Minus"),
            ("Equal", "<Control>equal", "Ctrl+Equal"),
            ("Semicolon", "<Control>semicolon", "Ctrl+Semicolon"),
            ("Quote", "<Control>apostrophe", "Ctrl+Quote"),
            ("BracketLeft", "<Control>bracketleft", "Ctrl+BracketLeft"),
            ("BracketRight", "<Control>bracketright", "Ctrl+BracketRight"),
            ("Backslash", "<Control>backslash", "Ctrl+Backslash"),
        ];
        for (key, expected_gnome, expected_shown) in keys {
            let accel = format!("Ctrl+{key}");
            let gnome_binding = gnome::to_gnome(&accel).unwrap_or_else(|e| panic!("gnome failed for {accel}: {e}"));
            assert_eq!(gnome_binding, expected_gnome, "gnome mapping for {accel}");
            assert_eq!(gnome::shown(&gnome_binding), expected_shown, "gnome shown for {accel}");
            let qt = kde::to_qt(&accel).unwrap_or_else(|e| panic!("kde failed for {accel}: {e}"));
            assert_ne!(qt, 0);
            assert!(!kde::shown(qt).contains("0x"), "kde::shown returned hex for {accel}: {}", kde::shown(qt));
        }
    }
}
