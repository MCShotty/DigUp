//! Opening a result at its page (a PDF) or moment (audio, video) in the app that opens its kind (the Mac app's Opener):
//! the system's default app for the file, told where in the way it takes it. Any other app just opens the file.

use std::path::{Path, PathBuf};

/// Normalizes forward slashes to backslashes for Windows paths (`D:/docs/report.pdf` → `D:\docs\report.pdf`).
#[cfg(any(windows, test))]
fn normalize_windows_path(path: &str) -> String {
    path.replace('/', "\\")
}

/// Opens `path` at `page` (from 1) or at `seconds` in its default app, when that app can be told where; false when it
/// can't (the caller opens it plainly).
pub fn open_at(path: &str, page: Option<u32>, seconds: Option<f64>) -> bool {
    #[cfg(windows)]
    let normalized = normalize_windows_path(path);
    #[cfg(windows)]
    let path = normalized.as_str();

    let Some(program) = default_app(path) else { return false };
    let Some(args) = arguments(&program, path, page, seconds) else { return false };
    match crate::launch::start(&program, &args) {
        Ok(()) => true,
        Err(error) => {
            eprintln!("digup-shell: {} didn't start: {error}", program.display());
            false
        }
    }
}

/// What `program` is given to show `path` at the page or the moment, if it's an app known to take one.
fn arguments(program: &Path, path: &str, page: Option<u32>, seconds: Option<f64>) -> Option<Vec<String>> {
    let name = program.file_stem()?.to_string_lossy().to_lowercase();
    if let Some(page) = page {
        if page == 0 {
            return None;
        }
        return match name.as_str() {
            // Evince and its forks (Atril, Xreader, GNOME's Papers); `--page-label` would take the PDF's own labels.
            "evince" | "atril" | "xreader" | "papers" => Some(vec![format!("--page-index={page}"), "--".into(), path.into()]),
            "okular" => Some(vec!["-p".into(), page.to_string(), "--".into(), path.into()]),
            "sumatrapdf" => Some(vec!["-page".into(), page.to_string(), path.into()]),
            "acrobat" | "acrord32" => Some(vec!["/A".into(), format!("page={page}"), path.into()]),
            // Browsers show PDFs, and go to `#page=N`: Edge is Windows' usual PDF app.
            "msedge" | "chrome" | "google-chrome" | "google-chrome-stable" | "chromium" | "chromium-browser" | "brave"
            | "brave-browser" | "firefox" => {
                let mut url = tauri::Url::from_file_path(path).ok()?;
                url.set_fragment(Some(&format!("page={page}")));
                Some(vec![url.to_string()])
            }
            _ => None,
        };
    }
    let seconds = seconds?;
    if !seconds.is_finite() || seconds < 0.0 {
        return None;
    }
    match name.as_str() {
        "vlc" => Some(vec![format!("--start-time={seconds:.1}"), "--".into(), path.into()]),
        "mpv" => Some(vec![format!("--start={seconds:.1}"), "--".into(), path.into()]),
        "mpc-hc" | "mpc-hc64" | "mpc-be" | "mpc-be64" => {
            let ms = (seconds * 1000.0).round().clamp(0.0, u64::MAX as f64) as u64;
            Some(vec![path.into(), "/start".into(), ms.to_string()])
        }
        _ => None,
    }
}

/// Tokenizes a desktop entry `Exec` / shell command line respecting single quotes, double quotes, and backslash escapes.
#[cfg(any(target_os = "linux", test))]
fn tokenize_commandline(commandline: &str) -> Vec<String> {
    let mut tokens = Vec::new();
    let mut current = String::new();
    let mut in_token = false;
    let mut quote: Option<char> = None;
    let mut chars = commandline.chars();
    while let Some(ch) = chars.next() {
        match quote {
            Some('\'') => {
                if ch == '\'' {
                    quote = None;
                } else {
                    current.push(ch);
                }
            }
            Some('"') => {
                if ch == '"' {
                    quote = None;
                } else if ch == '\\' {
                    if let Some(next) = chars.next() {
                        if matches!(next, '"' | '\\' | '$' | '`') {
                            current.push(next);
                        } else {
                            current.push('\\');
                            current.push(next);
                        }
                    } else {
                        current.push('\\');
                    }
                } else {
                    current.push(ch);
                }
            }
            None => {
                if ch.is_whitespace() {
                    if in_token {
                        tokens.push(std::mem::take(&mut current));
                        in_token = false;
                    }
                } else if ch == '\'' || ch == '"' {
                    quote = Some(ch);
                    in_token = true;
                } else if ch == '\\' {
                    in_token = true;
                    if let Some(next) = chars.next() {
                        current.push(next);
                    }
                } else {
                    in_token = true;
                    current.push(ch);
                }
            }
            Some(_) => {}
        }
    }
    if in_token {
        tokens.push(current);
    }
    tokens
}

/// Unwraps `env VAR=val /snap/bin/firefox %u` desktop commandlines (used by Snap `.desktop` files) to the underlying
/// executable path so PDF/media viewers wrapped in `env` are still recognized.
#[cfg(any(target_os = "linux", test))]
fn resolve_env_commandline(commandline: &str) -> Option<PathBuf> {
    let mut tokens = tokenize_commandline(commandline).into_iter();
    let first = tokens.next()?;
    if Path::new(&first).file_name().and_then(|n| n.to_str()) != Some("env") {
        return None;
    }
    let mut skip_next = false;
    let mut end_of_opts = false;
    for token in tokens {
        if token.is_empty() {
            continue;
        }
        if skip_next {
            skip_next = false;
            continue;
        }
        if !end_of_opts {
            if token == "--" {
                end_of_opts = true;
                continue;
            }
            if matches!(token.as_str(), "-u" | "-C" | "-S" | "--unset" | "--chdir" | "--split-string") {
                skip_next = true;
                continue;
            }
            if token.starts_with('-') {
                continue;
            }
            if token.contains('=') && !token.starts_with('/') {
                continue;
            }
        }
        if token.starts_with('%') {
            return None;
        }
        return Some(PathBuf::from(token));
    }
    None
}

/// The program that opens `path` by default: GIO's choice for its type on Linux (a Flatpak app's program is `flatpak`,
/// which nothing here knows), the association for its extension on Windows.
#[cfg(target_os = "linux")]
fn default_app(path: &str) -> Option<PathBuf> {
    use gio::prelude::AppInfoExt;
    let (kind, _) = gio::content_type_guess(Some(path), &[]);
    let info = gio::AppInfo::default_for_type(&kind, false)?;
    let program = info.executable();
    if program.file_name().is_some_and(|n| n == "env") {
        if let Some(resolved) = info.commandline().and_then(|c| resolve_env_commandline(&c.to_string_lossy())) {
            return Some(resolved);
        }
    }
    (!program.as_os_str().is_empty()).then_some(program)
}

#[cfg(windows)]
fn default_app(path: &str) -> Option<PathBuf> {
    use windows_sys::Win32::UI::Shell::{AssocQueryStringW, ASSOCSTR_EXECUTABLE};
    const ASSOCF_NOTRUNCATE: u32 = 0x0000_0020;
    let extension = Path::new(path).extension()?.to_string_lossy().to_string();
    let wide: Vec<u16> = format!(".{extension}").encode_utf16().chain([0]).collect();
    let mut buffer = vec![0u16; 1024];
    let mut length = buffer.len() as u32;
    // SAFETY: the extension is NUL-terminated, the buffer holds `length` characters and gets the count written back.
    let mut result = unsafe {
        AssocQueryStringW(
            ASSOCF_NOTRUNCATE as _,
            ASSOCSTR_EXECUTABLE,
            wide.as_ptr(),
            std::ptr::null(),
            buffer.as_mut_ptr(),
            &mut length,
        )
    };
    if result != 0 && length > buffer.len() as u32 && length <= 32_768 {
        buffer.resize(length as usize, 0);
        let mut retry_len = buffer.len() as u32;
        result = unsafe {
            AssocQueryStringW(
                ASSOCF_NOTRUNCATE as _,
                ASSOCSTR_EXECUTABLE,
                wide.as_ptr(),
                std::ptr::null(),
                buffer.as_mut_ptr(),
                &mut retry_len,
            )
        };
        length = retry_len;
    }
    if result != 0 || length <= 1 || (length as usize) > buffer.len() {
        return None;
    }
    let slice = &buffer[..length as usize - 1];
    let end = slice.iter().position(|&c| c == 0).unwrap_or(slice.len());
    let text = String::from_utf16_lossy(&slice[..end]);
    (!text.is_empty()).then(|| PathBuf::from(text))
}

#[cfg(not(any(target_os = "linux", windows)))]
fn default_app(_: &str) -> Option<PathBuf> {
    None   // the shell is only tried out on a Mac, where the DigUp app opens at the page or moment itself
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn each_app_is_told_where_its_way() {
        let pdf = if cfg!(windows) { r"C:\Users\me\My Papers\report.pdf" } else { "/home/me/My Papers/report.pdf" };
        let page = |program: &str| arguments(Path::new(program), pdf, Some(3), None);
        assert_eq!(page("/usr/bin/evince"), Some(vec!["--page-index=3".to_string(), "--".into(), pdf.into()]));
        assert_eq!(page("okular"), Some(vec!["-p".to_string(), "3".into(), "--".into(), pdf.into()]));
        assert_eq!(page("SumatraPDF.exe"), Some(vec!["-page".to_string(), "3".into(), pdf.into()]));
        assert_eq!(page("Acrobat.exe"), Some(vec!["/A".to_string(), "page=3".into(), pdf.into()]));
        let url = page("msedge.exe").unwrap();
        assert!(url[0].starts_with("file:///") && url[0].ends_with("My%20Papers/report.pdf#page=3"), "{url:?}");
        assert_eq!(page("gnome-text-editor"), None);
        let video = "/home/me/-clip.mp4";
        let moment = |program: &str| arguments(Path::new(program), video, None, Some(6.08));
        assert_eq!(moment("vlc"), Some(vec!["--start-time=6.1".to_string(), "--".into(), video.into()]));
        assert_eq!(moment("mpv"), Some(vec!["--start=6.1".to_string(), "--".into(), video.into()]));
        assert_eq!(moment("mpc-hc64.exe"), Some(vec![video.to_string(), "/start".into(), "6080".into()]));
        assert_eq!(moment("totem"), None);
        assert_eq!(arguments(Path::new("vlc"), video, None, None), None);
    }

    #[test]
    fn guards_invalid_page_and_seconds_and_normalizes_paths() {
        let pdf = if cfg!(windows) { r"C:\Users\me\report.pdf" } else { "/home/me/report.pdf" };
        assert_eq!(arguments(Path::new("evince"), pdf, Some(0), None), None);
        assert_eq!(arguments(Path::new("vlc"), "/home/me/clip.mp4", None, Some(-1.0)), None);
        assert_eq!(arguments(Path::new("vlc"), "/home/me/clip.mp4", None, Some(f64::NAN)), None);
        assert_eq!(arguments(Path::new("vlc"), "/home/me/clip.mp4", None, Some(f64::INFINITY)), None);
        assert_eq!(normalize_windows_path("D:/My Docs/report.pdf"), r"D:\My Docs\report.pdf");
    }

    #[test]
    fn unwraps_snap_and_quoted_env_commandlines() {
        assert_eq!(
            resolve_env_commandline("env BAMF_DESKTOP_FILE_HINT=/var/lib/snapd/desktop/applications/firefox_firefox.desktop /snap/bin/firefox %u"),
            Some(PathBuf::from("/snap/bin/firefox"))
        );
        assert_eq!(
            resolve_env_commandline("/usr/bin/env -u FOO BAR=1 -- /usr/bin/evince %U"),
            Some(PathBuf::from("/usr/bin/evince"))
        );
        assert_eq!(
            resolve_env_commandline(r#"env FOO="hello world" "/opt/My Apps/vlc" %U"#),
            Some(PathBuf::from("/opt/My Apps/vlc"))
        );
        assert_eq!(
            resolve_env_commandline("env BAR='a b' '/opt/PDF Viewer/papers' %f"),
            Some(PathBuf::from("/opt/PDF Viewer/papers"))
        );
        assert_eq!(resolve_env_commandline("/usr/bin/firefox %u"), None);
        assert_eq!(resolve_env_commandline("env FOO=1 %u"), None);
    }

    /// Windows knows an app for text files: Notepad, unless the person chose another.
    #[cfg(windows)]
    #[test]
    fn finds_the_default_app() {
        let program = default_app(r"C:\x\notes.txt").expect("an app for .txt");
        assert!(program.extension().is_some_and(|extension| extension.eq_ignore_ascii_case("exe")), "{program:?}");
    }
}
