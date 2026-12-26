//! Curated Windows 10/11 Settings (`ms-settings:`) pages and built-in system utilities for instant search.
//!
//! All matching happens in memory in <1 ms (no embedding model or disk I/O needed), returning results in the same
//! JSON shape as `digup search-service` so both the quick search panel and main window display and launch them cleanly.

use serde_json::{json, Value};

#[derive(Clone, Copy, Debug)]
pub struct SettingEntry {
    pub title: &'static str,
    pub category: &'static str,
    pub uri: &'static str,
    pub keywords: &'static str,
}

pub const SETTINGS: &[SettingEntry] = &[
    // System
    SettingEntry { title: "Windows Settings", category: "System", uri: "ms-settings:", keywords: "settings control panel preferences configuration home" },
    SettingEntry { title: "Display", category: "System", uri: "ms-settings:display", keywords: "monitor screen resolution scale brightness refresh rate hdr multiple displays orientation" },
    SettingEntry { title: "Night light", category: "System → Display", uri: "ms-settings:nightlight", keywords: "blue light warm screen color temperature eye strain evening" },
    SettingEntry { title: "Graphics", category: "System → Display", uri: "ms-settings:display-advancedgraphics", keywords: "gpu graphics card hardware acceleration high performance power saving" },
    SettingEntry { title: "Sound", category: "System", uri: "ms-settings:sound", keywords: "audio volume speaker headphones microphone input output playback recording" },
    SettingEntry { title: "Volume mixer", category: "System → Sound", uri: "ms-settings:apps-volume", keywords: "app volume sound mixer audio levels output device" },
    SettingEntry { title: "Notifications", category: "System", uri: "ms-settings:notifications", keywords: "alerts banners toast do not disturb action center" },
    SettingEntry { title: "Focus", category: "System", uri: "ms-settings:quiethours", keywords: "focus assist do not disturb quiet hours timer" },
    SettingEntry { title: "Power & battery", category: "System", uri: "ms-settings:powersleep", keywords: "sleep screen timeout hibernate energy saver power mode battery" },
    SettingEntry { title: "Battery usage", category: "System → Power & battery", uri: "ms-settings:batterysaver-usagedetails", keywords: "battery life drain charge health energy" },
    SettingEntry { title: "Storage", category: "System", uri: "ms-settings:storagesense", keywords: "disk space cleanup temporary files drive free space storage sense" },
    SettingEntry { title: "Disks & volumes", category: "System → Storage", uri: "ms-settings:disksandvolumes", keywords: "partition ssd hdd drive format volume" },
    SettingEntry { title: "Nearby sharing", category: "System", uri: "ms-settings:crossdevice", keywords: "share files bluetooth wifi nearby devices" },
    SettingEntry { title: "Multitasking", category: "System", uri: "ms-settings:multitasking", keywords: "snap windows alt tab virtual desktops title bar shake" },
    SettingEntry { title: "Activation", category: "System", uri: "ms-settings:activation", keywords: "windows license product key activate edition" },
    SettingEntry { title: "Troubleshoot", category: "System", uri: "ms-settings:troubleshoot", keywords: "fix problems diagnostics troubleshooter repair" },
    SettingEntry { title: "Recovery", category: "System", uri: "ms-settings:recovery", keywords: "reset this pc advanced startup reinstall go back restore" },
    SettingEntry { title: "Projecting to this PC", category: "System", uri: "ms-settings:project", keywords: "miracast wireless display cast second screen" },
    SettingEntry { title: "Remote Desktop", category: "System", uri: "ms-settings:remotedesktop", keywords: "rdp remote connection access" },
    SettingEntry { title: "Clipboard", category: "System", uri: "ms-settings:clipboard", keywords: "clipboard history copy paste sync win v" },
    SettingEntry { title: "About", category: "System", uri: "ms-settings:about", keywords: "pc name specs ram cpu processor windows version build rename computer system info" },

    // Bluetooth & devices
    SettingEntry { title: "Bluetooth & devices", category: "Bluetooth & devices", uri: "ms-settings:bluetooth", keywords: "pair headphones earbuds speaker keyboard mouse wireless bluetooth" },
    SettingEntry { title: "Printers & scanners", category: "Bluetooth & devices", uri: "ms-settings:printers", keywords: "print scanner queue add printer fax" },
    SettingEntry { title: "Phone Link", category: "Bluetooth & devices", uri: "ms-settings:mobile-devices", keywords: "android iphone mobile phone messages photos" },
    SettingEntry { title: "Cameras", category: "Bluetooth & devices", uri: "ms-settings:camera", keywords: "webcam video studio effects" },
    SettingEntry { title: "Mouse", category: "Bluetooth & devices", uri: "ms-settings:mousetouchpad", keywords: "cursor pointer speed scroll wheel primary button" },
    SettingEntry { title: "Touchpad", category: "Bluetooth & devices", uri: "ms-settings:devices-touchpad", keywords: "trackpad gestures tap scroll sensitivity" },
    SettingEntry { title: "Pen & Windows Ink", category: "Bluetooth & devices", uri: "ms-settings:pen", keywords: "stylus surface pen handwriting ink" },
    SettingEntry { title: "AutoPlay", category: "Bluetooth & devices", uri: "ms-settings:autoplay", keywords: "usb removable drive memory card insert" },
    SettingEntry { title: "USB", category: "Bluetooth & devices", uri: "ms-settings:usb", keywords: "usb4 hubs devices notifications" },

    // Network & internet
    SettingEntry { title: "Network & internet", category: "Network & internet", uri: "ms-settings:network-status", keywords: "internet connection online offline status network" },
    SettingEntry { title: "Wi-Fi", category: "Network & internet", uri: "ms-settings:network-wifi", keywords: "wifi wireless wlan hotspot ssid password network" },
    SettingEntry { title: "Ethernet", category: "Network & internet", uri: "ms-settings:network-ethernet", keywords: "lan wired cable ip address dns" },
    SettingEntry { title: "VPN", category: "Network & internet", uri: "ms-settings:network-vpn", keywords: "virtual private network tunnel wireguard openvpn" },
    SettingEntry { title: "Mobile hotspot", category: "Network & internet", uri: "ms-settings:network-mobilehotspot", keywords: "tethering share internet wifi hotspot" },
    SettingEntry { title: "Airplane mode", category: "Network & internet", uri: "ms-settings:network-airplanemode", keywords: "flight mode wireless off radio" },
    SettingEntry { title: "Proxy", category: "Network & internet", uri: "ms-settings:network-proxy", keywords: "http proxy pac server manual proxy" },
    SettingEntry { title: "Advanced network settings", category: "Network & internet", uri: "ms-settings:network-advancedsettings", keywords: "network adapters data usage reset network sharing" },

    // Personalization
    SettingEntry { title: "Personalization", category: "Personalization", uri: "ms-settings:personalization", keywords: "appearance customize look feel style" },
    SettingEntry { title: "Background", category: "Personalization", uri: "ms-settings:personalization-background", keywords: "wallpaper desktop picture slideshow spotlight" },
    SettingEntry { title: "Colors", category: "Personalization", uri: "ms-settings:colors", keywords: "dark mode light mode theme accent color transparency" },
    SettingEntry { title: "Themes", category: "Personalization", uri: "ms-settings:themes", keywords: "theme sounds cursor icons desktop theme" },
    SettingEntry { title: "Lock screen", category: "Personalization", uri: "ms-settings:lockscreen", keywords: "lockscreen screensaver spotlight sign in background" },
    SettingEntry { title: "Text input", category: "Personalization", uri: "ms-settings:personalization-textinput", keywords: "copilot key touch keyboard emoji voice typing ime" },
    SettingEntry { title: "Start", category: "Personalization", uri: "ms-settings:personalization-start", keywords: "start menu pins recommendations folders" },
    SettingEntry { title: "Taskbar", category: "Personalization", uri: "ms-settings:taskbar", keywords: "taskbar alignment auto hide system tray widgets search box" },
    SettingEntry { title: "Fonts", category: "Personalization", uri: "ms-settings:fonts", keywords: "typeface install font ttf otf" },
    SettingEntry { title: "Dynamic Lighting", category: "Personalization", uri: "ms-settings:personalization-lighting", keywords: "rgb keyboard mouse leds lighting" },

    // Apps
    SettingEntry { title: "Installed apps", category: "Apps", uri: "ms-settings:appsfeatures", keywords: "uninstall remove programs software apps and features modify repair" },
    SettingEntry { title: "Default apps", category: "Apps", uri: "ms-settings:defaultapps", keywords: "file associations default browser pdf viewer open with" },
    SettingEntry { title: "Startup apps", category: "Apps", uri: "ms-settings:startupapps", keywords: "login boot autostart launch on startup" },
    SettingEntry { title: "Optional features", category: "Apps", uri: "ms-settings:optionalfeatures", keywords: "openssh wsl windows features install feature" },
    SettingEntry { title: "Offline maps", category: "Apps", uri: "ms-settings:maps", keywords: "download maps gps offline" },
    SettingEntry { title: "Video playback", category: "Apps", uri: "ms-settings:videoplayback", keywords: "hdr streaming video battery" },

    // Accounts
    SettingEntry { title: "Accounts", category: "Accounts", uri: "ms-settings:yourinfo", keywords: "user profile microsoft account avatar local account" },
    SettingEntry { title: "Sign-in options", category: "Accounts", uri: "ms-settings:signinoptions", keywords: "password pin windows hello fingerprint face recognition passkey lock" },
    SettingEntry { title: "Email & accounts", category: "Accounts", uri: "ms-settings:emailandaccounts", keywords: "mail calendar microsoft account" },
    SettingEntry { title: "Access work or school", category: "Accounts", uri: "ms-settings:workplace", keywords: "azure ad entra domain mdm company" },
    SettingEntry { title: "Other users", category: "Accounts", uri: "ms-settings:otherusers", keywords: "add user family account guest" },
    SettingEntry { title: "Windows backup", category: "Accounts", uri: "ms-settings:backup", keywords: "onedrive sync settings restore backup" },

    // Time & language
    SettingEntry { title: "Date & time", category: "Time & language", uri: "ms-settings:dateandtime", keywords: "clock timezone time zone sync ntp 24 hour" },
    SettingEntry { title: "Language & region", category: "Time & language", uri: "ms-settings:regionlanguage", keywords: "keyboard layout locale country display language input method" },
    SettingEntry { title: "Typing", category: "Time & language", uri: "ms-settings:typing", keywords: "autocorrect spellcheck keyboard hardware text suggestions copilot key" },
    SettingEntry { title: "Speech", category: "Time & language", uri: "ms-settings:speech", keywords: "voice recognition text to speech dictation" },

    // Gaming
    SettingEntry { title: "Game Bar", category: "Gaming", uri: "ms-settings:gaming-gamebar", keywords: "xbox game bar controller overlay win g" },
    SettingEntry { title: "Captures", category: "Gaming", uri: "ms-settings:gaming-gamedvr", keywords: "screen record gameplay clips screenshots dvr" },
    SettingEntry { title: "Game Mode", category: "Gaming", uri: "ms-settings:gaming-gamemode", keywords: "gaming performance fps optimize" },

    // Accessibility
    SettingEntry { title: "Accessibility", category: "Accessibility", uri: "ms-settings:easeofaccess", keywords: "ease of access vision hearing interaction" },
    SettingEntry { title: "Text size", category: "Accessibility", uri: "ms-settings:easeofaccess-display", keywords: "bigger font larger text zoom scaling" },
    SettingEntry { title: "Visual effects", category: "Accessibility", uri: "ms-settings:easeofaccess-visualeffects", keywords: "animations transparency scrollbars" },
    SettingEntry { title: "Mouse pointer and touch", category: "Accessibility", uri: "ms-settings:easeofaccess-mousepointer", keywords: "cursor size color inverted" },
    SettingEntry { title: "Color filters", category: "Accessibility", uri: "ms-settings:easeofaccess-colorfilter", keywords: "grayscale colorblind invert colors" },
    SettingEntry { title: "Contrast themes", category: "Accessibility", uri: "ms-settings:easeofaccess-highcontrast", keywords: "high contrast accessibility theme" },
    SettingEntry { title: "Magnifier", category: "Accessibility", uri: "ms-settings:easeofaccess-magnifier", keywords: "zoom screen lens" },
    SettingEntry { title: "Narrator", category: "Accessibility", uri: "ms-settings:easeofaccess-narrator", keywords: "screen reader voice read aloud" },
    SettingEntry { title: "Captions", category: "Accessibility", uri: "ms-settings:easeofaccess-closedcaptioning", keywords: "live captions subtitles" },
    SettingEntry { title: "Keyboard (Accessibility)", category: "Accessibility", uri: "ms-settings:easeofaccess-keyboard", keywords: "sticky keys filter keys toggle keys on-screen keyboard print screen" },

    // Privacy & security
    SettingEntry { title: "Privacy & security", category: "Privacy & security", uri: "ms-settings:privacy", keywords: "permissions security privacy" },
    SettingEntry { title: "Windows Security", category: "Privacy & security", uri: "ms-settings:windowsdefender", keywords: "defender antivirus virus threat protection firewall security" },
    SettingEntry { title: "Device encryption", category: "Privacy & security", uri: "ms-settings:deviceencryption", keywords: "bitlocker encryption recovery key" },
    SettingEntry { title: "Find my device", category: "Privacy & security", uri: "ms-settings:findmydevice", keywords: "lost laptop locate track" },
    SettingEntry { title: "For developers", category: "Privacy & security", uri: "ms-settings:developers", keywords: "developer mode sudo end task powershell file explorer extensions" },
    SettingEntry { title: "Location", category: "Privacy & security", uri: "ms-settings:privacy-location", keywords: "gps geolocation permissions" },
    SettingEntry { title: "Camera permissions", category: "Privacy & security", uri: "ms-settings:privacy-webcam", keywords: "webcam access privacy camera" },
    SettingEntry { title: "Microphone permissions", category: "Privacy & security", uri: "ms-settings:privacy-microphone", keywords: "mic audio access privacy" },

    // Windows Update
    SettingEntry { title: "Windows Update", category: "Windows Update", uri: "ms-settings:windowsupdate", keywords: "check for updates patch upgrade driver update restart" },
    SettingEntry { title: "Update history", category: "Windows Update", uri: "ms-settings:windowsupdate-history", keywords: "installed updates uninstall update kb" },
    SettingEntry { title: "Advanced update options", category: "Windows Update", uri: "ms-settings:windowsupdate-options", keywords: "optional updates active hours pause updates" },
    SettingEntry { title: "Windows Insider Program", category: "Windows Update", uri: "ms-settings:windowsinsider", keywords: "beta dev canary preview builds" },

    // Classic Windows System Tools
    SettingEntry { title: "Task Manager", category: "Windows Tools", uri: "taskmgr.exe", keywords: "processes cpu memory gpu npu performance kill end task startup" },
    SettingEntry { title: "Control Panel", category: "Windows Tools", uri: "control.exe", keywords: "classic settings control panel applet" },
    SettingEntry { title: "Device Manager", category: "Windows Tools", uri: "devmgmt.msc", keywords: "drivers hardware devices npu gpu usb audio update driver" },
    SettingEntry { title: "Disk Management", category: "Windows Tools", uri: "diskmgmt.msc", keywords: "partitions format drive letter volumes disk" },
    SettingEntry { title: "Registry Editor", category: "Windows Tools", uri: "regedit.exe", keywords: "registry regedit hklm hkcu keys" },
    SettingEntry { title: "Services", category: "Windows Tools", uri: "services.msc", keywords: "windows services daemon background service restart" },
    SettingEntry { title: "System Properties & Environment Variables", category: "Windows Tools", uri: "sysdm.cpl", keywords: "environment variables path env advanced system settings computer name" },
    SettingEntry { title: "Network Connections", category: "Windows Tools", uri: "ncpa.cpl", keywords: "network adapters ethernet wifi ipv4 dns interface" },
    SettingEntry { title: "Resource Monitor", category: "Windows Tools", uri: "resmon.exe", keywords: "disk network cpu memory handles monitor" },
    SettingEntry { title: "Event Viewer", category: "Windows Tools", uri: "eventvwr.msc", keywords: "logs crash system events errors diagnostics" },
    SettingEntry { title: "Programs and Features", category: "Windows Tools", uri: "appwiz.cpl", keywords: "uninstall classic add remove programs turn windows features" },
    SettingEntry { title: "Power Options (Classic)", category: "Windows Tools", uri: "powercfg.cpl", keywords: "power plan balanced high performance lid close" },
    SettingEntry { title: "Sound Control Panel", category: "Windows Tools", uri: "mmsys.cpl", keywords: "playback recording audio devices properties classic sound" },
];

/// Scores a single settings entry against `query`. Returns `None` if it doesn't match all query tokens, or
/// `Some(score)` in `(0.0, 1.0]` where higher is a stronger match.
pub fn score_entry(entry: &SettingEntry, query: &str) -> Option<f64> {
    let q = query.trim().to_lowercase();
    let q_chars = q.chars().count();
    if q_chars < 2 {
        return None;
    }
    let title = entry.title.to_lowercase();
    let category = entry.category.to_lowercase();
    let keywords = entry.keywords.to_lowercase();

    if title == q {
        return Some(1.0);
    }
    if title.starts_with(&q) {
        return Some(0.95);
    }
    let title_words: Vec<&str> = title.split(|c: char| !c.is_alphanumeric()).filter(|w| !w.is_empty()).collect();
    // Exact or prefix match of any word in the title (e.g. "update" → "Windows Update", "light" → "Night light").
    if title_words.iter().any(|word| *word == q) {
        return Some(0.90);
    }
    if title_words.iter().any(|word| word.starts_with(&q)) {
        return Some(0.84);
    }
    if q_chars >= 3 && title.contains(&q) {
        return Some(0.78);
    }

    // Multi-word or synonym match across title + category + keywords: every token must match somewhere.
    let tokens: Vec<&str> = q.split(|c: char| !c.is_alphanumeric()).filter(|t| !t.is_empty()).collect();
    if tokens.is_empty() {
        return None;
    }
    let kw_words: Vec<&str> = keywords.split(|c: char| !c.is_alphanumeric()).filter(|w| !w.is_empty()).collect();
    let cat_words: Vec<&str> = category.split(|c: char| !c.is_alphanumeric()).filter(|w| !w.is_empty()).collect();

    let mut total = 0.0;
    let mut matched_title = 0usize;
    for token in &tokens {
        let t_chars = token.chars().count();
        if title_words.iter().any(|w| w == token) {
            total += 0.88;
            matched_title += 1;
        } else if t_chars >= 2 && title_words.iter().any(|w| w.starts_with(token)) {
            total += 0.80;
            matched_title += 1;
        } else if kw_words.iter().any(|w| w == token) {
            total += 0.78;
        } else if t_chars >= 2 && kw_words.iter().any(|w| w.starts_with(token)) {
            total += 0.64;
        } else if t_chars >= 2 && cat_words.iter().any(|w| w.starts_with(token)) {
            total += 0.56;
        } else {
            return None;
        }
    }

    let mut score = total / tokens.len() as f64;
    if matched_title == tokens.len() {
        score = (score + 0.06).min(0.94);
    }
    // Exact phrase inside keywords (e.g. "dark mode", "dark-mode", "blue light", "environment variables").
    if tokens.len() >= 2 && keywords.contains(&tokens.join(" ")) {
        score = score.max(0.82);
    }
    Some(score)
}

/// Returns matching Windows Settings & System Tools as search hit JSON objects, strongest first.
pub fn search(query: &str, limit: usize) -> Vec<Value> {
    if limit == 0 {
        return Vec::new();
    }
    let mut matches: Vec<(f64, &SettingEntry)> = SETTINGS
        .iter()
        .filter_map(|entry| score_entry(entry, query).map(|score| (score, entry)))
        .collect();
    matches.sort_by(|a, b| {
        b.0.partial_cmp(&a.0)
            .unwrap_or(std::cmp::Ordering::Equal)
            .then_with(|| a.1.title.len().cmp(&b.1.title.len()))
            .then_with(|| a.1.title.cmp(b.1.title))
    });
    matches.truncate(limit);
    matches
        .into_iter()
        .enumerate()
        .map(|(index, (score, entry))| {
            json!({
                "path": entry.uri,
                "kind": "setting",
                "segment": "setting",
                "title": entry.title,
                "subtitle": entry.category,
                "excerpt": format!("{} · Windows Settings", entry.category),
                "score": score,
                "z": 1.0,
                "keyword_rank": index + 1,
                "modified": 0,
                "size": 0,
                "info": {
                    "category": entry.category,
                    "uri": entry.uri,
                }
            })
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashSet;

    #[test]
    fn catalog_uris_are_unique_and_non_empty() {
        let mut seen = HashSet::new();
        for entry in SETTINGS {
            assert!(!entry.title.is_empty());
            assert!(!entry.uri.is_empty());
            assert!(
                entry.uri.starts_with("ms-settings:")
                    || entry.uri.ends_with(".exe")
                    || entry.uri.ends_with(".msc")
                    || entry.uri.ends_with(".cpl"),
                "unexpected URI: {}",
                entry.uri
            );
            assert!(seen.insert(entry.uri), "duplicate URI: {}", entry.uri);
        }
    }

    #[test]
    fn matches_titles_and_synonyms() {
        let display = search("display", 5);
        assert_eq!(display[0]["title"], "Display");
        assert_eq!(display[0]["path"], "ms-settings:display");
        assert_eq!(display[0]["excerpt"], "System · Windows Settings");

        let dark = search("dark mode", 5);
        assert_eq!(dark[0]["title"], "Colors");
        assert_eq!(dark[0]["path"], "ms-settings:colors");

        let dark_hyphen = search("dark-mode", 5);
        assert_eq!(dark_hyphen[0]["path"], "ms-settings:colors");
        assert!(dark_hyphen[0]["score"].as_f64().unwrap() >= 0.82);

        let wifi = search("wifi", 5);
        assert_eq!(wifi[0]["title"], "Wi-Fi");
        assert!(wifi[0]["score"].as_f64().unwrap() >= 0.78);
        assert_eq!(wifi[0]["excerpt"], "Network & internet · Windows Settings");

        let uninstall = search("uninstall", 5);
        assert!(uninstall.iter().any(|h| h["path"] == "ms-settings:appsfeatures"));
        assert!(uninstall[0]["score"].as_f64().unwrap() >= 0.78);

        let taskmgr = search("task manager", 5);
        assert_eq!(taskmgr[0]["path"], "taskmgr.exe");

        assert!(search("a", 5).is_empty(), "1-char queries should not flood results");
    }

    #[test]
    fn exact_single_keyword_synonyms_clear_strong_threshold_and_clean_excerpts() {
        for (query, expected_uri) in [
            ("wallpaper", "ms-settings:personalization-background"),
            ("firewall", "ms-settings:windowsdefender"),
            ("brightness", "ms-settings:display"),
            ("volume", "ms-settings:sound"),
            ("bitlocker", "ms-settings:deviceencryption"),
            ("rdp", "ms-settings:remotedesktop"),
            ("timezone", "ms-settings:dateandtime"),
            ("audio", "ms-settings:sound"),
        ] {
            let hits = search(query, 5);
            let hit = hits
                .iter()
                .find(|h| h["path"] == expected_uri)
                .unwrap_or_else(|| panic!("expected {expected_uri} for query '{query}'"));
            let score = hit["score"].as_f64().unwrap();
            assert!(score >= 0.78, "query '{query}' scored {score}, expected >= 0.78");
            let excerpt = hit["excerpt"].as_str().unwrap();
            assert!(
                excerpt.ends_with(" · Windows Settings"),
                "expected clean excerpt for '{query}', got '{excerpt}'"
            );
            assert!(
                !excerpt.contains("—"),
                "excerpt must not expose raw internal keyword list: '{excerpt}'"
            );
        }
    }

    #[test]
    fn avoids_short_substring_and_single_char_token_flooding() {
        // "in" must not match "Windows Settings" via substring contains inside "windows".
        let windows_settings = SETTINGS.iter().find(|e| e.uri == "ms-settings:").unwrap();
        assert_eq!(score_entry(windows_settings, "in"), None);
        // "a b" must not match arbitrary multi-word titles via 1-char prefixes.
        assert_eq!(score_entry(windows_settings, "w s"), None);
    }
}
