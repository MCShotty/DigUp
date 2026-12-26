//! The editors a code result opens in, at its line (the Mac app's CodeEditors.swift): each found by its command-line
//! program, on PATH or where its installer puts it, and told the line the way it takes it. Visual Studio Code's own
//! `vscode://file/…` links would need no program, but they ask for a confirmation each time.

use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

/// How an editor is told the line.
#[derive(Clone, Copy, Debug, PartialEq)]
enum Form {
    /// `-g path:line`: Visual Studio Code and the editors built on it.
    Goto,
    /// `path:line`: Zed, Sublime Text.
    Suffix,
    /// `-nLINE path`: Notepad++.
    DashN,
    /// `+LINE path`: gedit.
    Plus,
    /// `-l LINE path`: Kate.
    DashL,
    /// `--line LINE path`: JetBrains' IDEs.
    LineFlag,
}

pub struct Editor {
    pub id: &'static str,
    pub name: &'static str,
    /// Its program's names, looked for on PATH (and in Flatpak's and Snap's folders on Linux).
    programs: &'static [&'static str],
    /// Where its installers put the program on Windows when it may not be on PATH: below %LOCALAPPDATA% or
    /// %ProgramFiles%.
    #[cfg_attr(not(windows), allow(dead_code))]
    windows: &'static [&'static str],
    /// Native 64-bit JetBrains executable filename (`*64.exe`) located under `%ProgramFiles%\JetBrains\*\bin\` or
    /// `%LOCALAPPDATA%\Programs\*\bin\`.
    #[cfg_attr(not(windows), allow(dead_code))]
    jetbrains_exe: Option<&'static str>,
    form: Form,
}

pub const EDITORS: &[Editor] = &[
    Editor {
        id: "vscode",
        name: "Visual Studio Code",
        programs: &["code", "com.visualstudio.code"],
        windows: &[
            "Programs/Microsoft VS Code/Code.exe",
            "Microsoft VS Code/Code.exe",
            "Programs/Microsoft VS Code/bin/code.cmd",
            "Microsoft VS Code/bin/code.cmd",
        ],
        jetbrains_exe: None,
        form: Form::Goto,
    },
    Editor {
        id: "vscode-insiders",
        name: "Visual Studio Code - Insiders",
        programs: &["code-insiders", "com.visualstudio.code.insiders"],
        windows: &[
            "Programs/Microsoft VS Code Insiders/Code - Insiders.exe",
            "Microsoft VS Code Insiders/Code - Insiders.exe",
            "Programs/Microsoft VS Code Insiders/bin/code-insiders.cmd",
            "Microsoft VS Code Insiders/bin/code-insiders.cmd",
        ],
        jetbrains_exe: None,
        form: Form::Goto,
    },
    Editor {
        id: "cursor",
        name: "Cursor",
        programs: &["cursor"],
        windows: &["Programs/cursor/Cursor.exe", "Programs/cursor/resources/app/bin/cursor.cmd"],
        jetbrains_exe: None,
        form: Form::Goto,
    },
    Editor {
        id: "windsurf",
        name: "Windsurf",
        programs: &["windsurf"],
        windows: &["Programs/Windsurf/Windsurf.exe", "Programs/Windsurf/bin/windsurf.cmd"],
        jetbrains_exe: None,
        form: Form::Goto,
    },
    Editor {
        id: "vscodium",
        name: "VSCodium",
        programs: &["codium", "com.vscodium.codium"],
        windows: &[
            "Programs/VSCodium/VSCodium.exe",
            "VSCodium/VSCodium.exe",
            "Programs/VSCodium/bin/codium.cmd",
            "VSCodium/bin/codium.cmd",
        ],
        jetbrains_exe: None,
        form: Form::Goto,
    },
    Editor {
        id: "zed",
        name: "Zed",
        programs: &["zed", "zeditor", "dev.zed.Zed"],
        windows: &["Programs/Zed/bin/zed.exe", "Programs/Zed/Zed.exe"],
        jetbrains_exe: None,
        form: Form::Suffix,
    },
    Editor {
        id: "sublime",
        name: "Sublime Text",
        programs: &["subl", "com.sublimetext.three"],
        windows: &["Sublime Text/subl.exe", "Sublime Text 3/subl.exe"],
        jetbrains_exe: None,
        form: Form::Suffix,
    },
    Editor {
        id: "notepad++",
        name: "Notepad++",
        programs: &["notepad++"],
        windows: &["Notepad++/notepad++.exe"],
        jetbrains_exe: None,
        form: Form::DashN,
    },
    Editor {
        id: "gedit",
        name: "gedit",
        programs: &["gedit", "org.gnome.gedit"],
        windows: &[],
        jetbrains_exe: None,
        form: Form::Plus,
    },
    Editor {
        id: "kate",
        name: "Kate",
        programs: &["kate", "org.kde.kate"],
        windows: &["Kate/bin/kate.exe"],
        jetbrains_exe: None,
        form: Form::DashL,
    },
    Editor {
        id: "idea",
        name: "IntelliJ IDEA",
        programs: &[
            "idea",
            "idea64",
            "intellij-idea-ultimate",
            "intellij-idea-community",
            "com.jetbrains.IntelliJ-IDEA-Ultimate",
            "com.jetbrains.IntelliJ-IDEA-Community",
        ],
        windows: &[],
        jetbrains_exe: Some("idea64.exe"),
        form: Form::LineFlag,
    },
    Editor {
        id: "pycharm",
        name: "PyCharm",
        programs: &[
            "pycharm",
            "pycharm64",
            "pycharm-professional",
            "pycharm-community",
            "com.jetbrains.PyCharm-Professional",
            "com.jetbrains.PyCharm-Community",
        ],
        windows: &[],
        jetbrains_exe: Some("pycharm64.exe"),
        form: Form::LineFlag,
    },
    Editor {
        id: "webstorm",
        name: "WebStorm",
        programs: &["webstorm", "webstorm64", "com.jetbrains.WebStorm"],
        windows: &[],
        jetbrains_exe: Some("webstorm64.exe"),
        form: Form::LineFlag,
    },
    Editor {
        id: "goland",
        name: "GoLand",
        programs: &["goland", "goland64", "com.jetbrains.GoLand"],
        windows: &[],
        jetbrains_exe: Some("goland64.exe"),
        form: Form::LineFlag,
    },
    Editor {
        id: "clion",
        name: "CLion",
        programs: &["clion", "clion64", "com.jetbrains.CLion"],
        windows: &[],
        jetbrains_exe: Some("clion64.exe"),
        form: Form::LineFlag,
    },
    Editor {
        id: "rustrover",
        name: "RustRover",
        programs: &["rustrover", "rustrover64", "com.jetbrains.RustRover"],
        windows: &[],
        jetbrains_exe: Some("rustrover64.exe"),
        form: Form::LineFlag,
    },
    Editor {
        id: "rider",
        name: "Rider",
        programs: &["rider", "rider64", "com.jetbrains.Rider"],
        windows: &[],
        jetbrains_exe: Some("rider64.exe"),
        form: Form::LineFlag,
    },
];

/// Returns true if `path` is a Windows batch launcher (`.cmd` or `.bat`) that runs through `cmd.exe`.
#[cfg(any(windows, test))]
fn is_batch_script(path: &Path) -> bool {
    path.extension()
        .and_then(|ext| ext.to_str())
        .is_some_and(|ext| ext.eq_ignore_ascii_case("cmd") || ext.eq_ignore_ascii_case("bat"))
}

/// Extracts a referenced native `.exe` path from a small `.cmd`/`.bat` wrapper (such as JetBrains Toolbox scripts).
#[cfg(any(windows, test))]
fn extract_exe_from_batch(script: &Path) -> Option<PathBuf> {
    let meta = std::fs::metadata(script).ok()?;
    if meta.len() > 16 * 1024 {
        return None;
    }
    let content = std::fs::read_to_string(script).ok()?;
    let mut rest = content.as_str();
    while let Some(open) = rest.find('"') {
        let after_open = &rest[open + 1..];
        let Some(close) = after_open.find('"') else { break };
        let token = after_open[..close].trim();
        rest = &after_open[close + 1..];
        if token.len() > 4 && token.to_ascii_lowercase().ends_with(".exe") {
            let candidate = PathBuf::from(token);
            let is_cmd = candidate
                .file_name()
                .and_then(|n| n.to_str())
                .is_some_and(|n| n.eq_ignore_ascii_case("cmd.exe"));
            if !is_cmd && candidate.is_file() {
                return Some(candidate);
            }
        }
    }
    None
}

/// Resolves a `.cmd`/`.bat` wrapper on Windows to its native `.exe` (VS Code/Insiders/Cursor/Windsurf/VSCodium
/// siblings, or the quoted `.exe` inside a JetBrains Toolbox `.cmd`), avoiding `cmd.exe` metacharacter hazards.
#[cfg(any(windows, test))]
fn resolve_native_exe(program: &Path) -> PathBuf {
    if !is_batch_script(program) {
        return program.to_path_buf();
    }
    if let Some(stem) = program.file_stem().and_then(|s| s.to_str()) {
        let candidates: &[(&str, usize)] = match stem.to_ascii_lowercase().as_str() {
            "code" => &[("Code.exe", 2)],
            "code-insiders" => &[("Code - Insiders.exe", 2)],
            "cursor" => &[("Cursor.exe", 4), ("Cursor.exe", 2)],
            "windsurf" => &[("Windsurf.exe", 2)],
            "codium" => &[("VSCodium.exe", 2)],
            _ => &[],
        };
        for &(exe_name, levels_up) in candidates {
            let mut dir = Some(program);
            for _ in 0..levels_up {
                dir = dir.and_then(Path::parent);
            }
            if let Some(candidate) = dir.map(|root| root.join(exe_name)).filter(|p| p.is_file()) {
                return candidate;
            }
        }
    }
    if let Some(target) = extract_exe_from_batch(program) {
        return target;
    }
    program.to_path_buf()
}

/// Scans standard Windows JetBrains install layouts (`<base>/JetBrains/*/bin/<exe>` and `<base>/Programs/*/bin/<exe>`)
/// returning the highest-sorting install folder's native 64-bit executable when present.
#[cfg(any(windows, test))]
fn find_jetbrains_windows_exe(exe_name: &str, bases: &[PathBuf]) -> Option<PathBuf> {
    let mut matches: Vec<(String, PathBuf)> = Vec::new();
    for base in bases {
        for container in ["JetBrains", "Programs"] {
            let root = base.join(container);
            let Ok(entries) = std::fs::read_dir(&root) else { continue };
            for entry in entries.flatten() {
                let dir = entry.path();
                if !dir.is_dir() {
                    continue;
                }
                let candidate = dir.join("bin").join(exe_name);
                if candidate.is_file() {
                    let sort_key = entry.file_name().to_string_lossy().to_ascii_lowercase();
                    matches.push((sort_key, candidate));
                }
            }
        }
    }
    matches.sort_by(|a, b| b.0.cmp(&a.0));
    matches.into_iter().next().map(|(_, path)| path)
}

/// Guards `.cmd`/`.bat` invocations against `cmd.exe` metacharacter/variable expansion and newline injection
/// (which `cmd.exe` performs even inside double-quoted arguments when evaluating `%*`).
#[cfg(any(windows, test))]
fn validate_batch_args(program: &Path, args: &[String]) -> std::io::Result<()> {
    const UNSAFE_CHARS: &[char] = &['%', '&', '|', '<', '>', '^', '!', '"', '\r', '\n', '\0'];
    if is_batch_script(program) && args.iter().any(|arg| arg.contains(UNSAFE_CHARS)) {
        return Err(std::io::Error::new(
            std::io::ErrorKind::InvalidInput,
            "refusing to pass cmd.exe metacharacters or control characters to a Windows .cmd/.bat launcher",
        ));
    }
    Ok(())
}

impl Editor {
    /// Its program, when it's installed: in `folders` (`program_folders()`), or where its installer puts it.
    fn program(&self, folders: &[PathBuf]) -> Option<PathBuf> {
        if let Some(found) = self.programs.iter().find_map(|name| find(name, folders)) {
            #[cfg(windows)]
            return Some(resolve_native_exe(&found));
            #[cfg(not(windows))]
            return Some(found);
        }
        #[cfg(windows)]
        {
            let bases: Vec<PathBuf> = ["LOCALAPPDATA", "ProgramFiles", "ProgramFiles(x86)"]
                .iter()
                .filter_map(|variable| std::env::var_os(variable).map(PathBuf::from))
                .collect();
            if let Some(found) = self
                .windows
                .iter()
                .flat_map(|below| bases.iter().map(move |base| base.join(below)))
                .find(|path| path.is_file())
            {
                return Some(resolve_native_exe(&found));
            }
            if let Some(exe_name) = self.jetbrains_exe {
                if let Some(found) = find_jetbrains_windows_exe(exe_name, &bases) {
                    return Some(found);
                }
            }
        }
        None
    }

    /// What its program is given to open `path` at `line` (from 1).
    fn arguments(&self, path: &str, line: u32) -> Vec<String> {
        match self.form {
            Form::Goto => vec!["-g".into(), format!("{path}:{line}")],
            Form::Suffix => vec![format!("{path}:{line}")],
            Form::DashN => vec![format!("-n{line}"), path.into()],
            Form::Plus => vec![format!("+{line}"), path.into()],
            Form::DashL => vec!["-l".into(), line.to_string(), path.into()],
            Form::LineFlag => vec!["--line".into(), line.to_string(), path.into()],
        }
    }

    /// Opens `path` at `line` with `program` (this editor's), without waiting for it.
    pub fn open(&self, program: &Path, path: &str, line: u32) -> std::io::Result<()> {
        #[cfg(windows)]
        let resolved = resolve_native_exe(program);
        #[cfg(windows)]
        let program = resolved.as_path();
        #[cfg(windows)]
        let native = path.replace('/', "\\");
        #[cfg(windows)]
        let path = native.as_str();

        let args = self.arguments(path, line);
        #[cfg(windows)]
        validate_batch_args(program, &args)?;
        let res = crate::launch::start(program, &args);
        if let Err(ref err) = res {
            if err.kind() == std::io::ErrorKind::NotFound {
                invalidate_cache();
            }
        }
        res
    }
}

struct InstalledCache {
    fetched_at: Instant,
    path_env: Option<OsString>,
    editors: Vec<(&'static Editor, PathBuf)>,
}

const INSTALLED_CACHE_TTL: Duration = Duration::from_secs(30);
static INSTALLED_CACHE: OnceLock<Mutex<Option<InstalledCache>>> = OnceLock::new();

fn cache_lock() -> &'static Mutex<Option<InstalledCache>> {
    INSTALLED_CACHE.get_or_init(|| Mutex::new(None))
}

/// Clears the cached editor discovery list so the next call rescans `PATH` and installer locations.
pub fn invalidate_cache() {
    *cache_lock().lock().unwrap_or_else(|e| e.into_inner()) = None;
}

/// The editors installed, in the list's order (cached for 30 s and automatically refreshed if `PATH` changes).
pub fn installed() -> Vec<(&'static Editor, PathBuf)> {
    let path_env = std::env::var_os("PATH");
    {
        let guard = cache_lock().lock().unwrap_or_else(|e| e.into_inner());
        if let Some(cached) = guard.as_ref() {
            if cached.fetched_at.elapsed() < INSTALLED_CACHE_TTL && cached.path_env == path_env {
                return cached.editors.clone();
            }
        }
    }
    let discovered = installed_in(&program_folders());
    let mut guard = cache_lock().lock().unwrap_or_else(|e| e.into_inner());
    *guard = Some(InstalledCache {
        fetched_at: Instant::now(),
        path_env,
        editors: discovered.clone(),
    });
    discovered
}

fn installed_in(folders: &[PathBuf]) -> Vec<(&'static Editor, PathBuf)> {
    EDITORS.iter().filter_map(|editor| editor.program(folders).map(|program| (editor, program))).collect()
}

/// The editor code opens in: the one chosen (`choice`: an id) if it's installed, else the first installed; none for
/// "default" (the file's default app) or when none is.
pub fn chosen(choice: &str) -> Option<(&'static Editor, PathBuf)> {
    if choice == "default" {
        return None;
    }
    let found = installed();
    if !choice.is_empty() {
        if let Some(hit) = found.iter().find(|(editor, _)| editor.id == choice) {
            return Some(hit.clone());
        }
    }
    found.into_iter().next()
}

#[cfg(all(test, unix))]
fn chosen_in(choice: &str, folders: &[PathBuf]) -> Option<(&'static Editor, PathBuf)> {
    if choice == "default" {
        return None;
    }
    if !choice.is_empty() {
        if let Some(editor) = EDITORS.iter().find(|editor| editor.id == choice) {
            if let Some(program) = editor.program(folders) {
                return Some((editor, program));
            }
        }
    }
    EDITORS.iter().find_map(|editor| editor.program(folders).map(|program| (editor, program)))
}

/// Where programs are: PATH, and on Linux the folders a desktop session's PATH may lack (~/.local/bin, Snap's,
/// Flatpak's, JetBrains Toolbox), plus JetBrains Toolbox scripts on Windows.
pub fn program_folders() -> Vec<PathBuf> {
    let mut folders: Vec<PathBuf> = std::env::var_os("PATH").map(|path| std::env::split_paths(&path).collect()).unwrap_or_default();
    if cfg!(target_os = "linux") {
        if let Some(home) = std::env::var_os("HOME").map(PathBuf::from) {
            folders.push(home.join(".local/bin"));
            folders.push(home.join(".local/share/flatpak/exports/bin"));
            folders.push(home.join(".local/share/JetBrains/Toolbox/scripts"));
        }
        folders.push("/snap/bin".into());
        folders.push("/var/lib/flatpak/exports/bin".into());
    }
    if cfg!(windows) {
        if let Some(local) = std::env::var_os("LOCALAPPDATA").map(PathBuf::from) {
            folders.push(local.join(r"JetBrains\Toolbox\scripts"));
        }
    }
    let mut seen = Vec::with_capacity(folders.len());
    for folder in folders {
        if !folder.as_os_str().is_empty() && !seen.contains(&folder) {
            seen.push(folder);
        }
    }
    seen
}

/// `name` as a program in one of `folders` (with Windows' .exe, .cmd and .bat).
pub fn find(name: &str, folders: &[PathBuf]) -> Option<PathBuf> {
    let names: Vec<String> = if cfg!(windows) {
        ["exe", "cmd", "bat"].iter().map(|extension| format!("{name}.{extension}")).collect()
    } else {
        vec![name.to_string()]
    };
    folders.iter().flat_map(|folder| names.iter().map(move |name| folder.join(name))).find(|path| runnable(path))
}

#[cfg(unix)]
fn runnable(path: &Path) -> bool {
    use std::ffi::CString;
    use std::os::unix::ffi::OsStrExt;
    if !std::fs::metadata(path).is_ok_and(|metadata| metadata.is_file()) {
        return false;
    }
    let Ok(cpath) = CString::new(path.as_os_str().as_bytes()) else {
        return false;
    };
    // SAFETY: `cpath` is a valid NUL-terminated path buffer.
    unsafe { libc::access(cpath.as_ptr(), libc::X_OK) == 0 }
}

#[cfg(not(unix))]
fn runnable(path: &Path) -> bool {
    path.is_file()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn editor(id: &str) -> &'static Editor {
        EDITORS.iter().find(|editor| editor.id == id).unwrap()
    }

    #[test]
    fn each_editor_is_told_the_line_its_way() {
        let path = "/home/me/code/my app/main.rs";
        assert_eq!(editor("vscode").arguments(path, 12), ["-g", "/home/me/code/my app/main.rs:12"]);
        assert_eq!(editor("vscode-insiders").arguments(path, 12), ["-g", "/home/me/code/my app/main.rs:12"]);
        assert_eq!(editor("zed").arguments(path, 12), ["/home/me/code/my app/main.rs:12"]);
        assert_eq!(editor("sublime").arguments(path, 1), ["/home/me/code/my app/main.rs:1"]);
        assert_eq!(editor("notepad++").arguments(path, 7), ["-n7", path]);
        assert_eq!(editor("gedit").arguments(path, 7), ["+7", path]);
        assert_eq!(editor("kate").arguments(path, 7), ["-l", "7", path]);
        assert_eq!(editor("pycharm").arguments(path, 7), ["--line", "7", path]);
    }

    #[test]
    fn ids_are_unique_and_include_insiders_kate_and_jetbrains_snaps_flatpaks() {
        let mut ids: Vec<&str> = EDITORS.iter().map(|editor| editor.id).collect();
        ids.sort();
        ids.dedup();
        assert_eq!(ids.len(), EDITORS.len());

        assert!(editor("vscode-insiders").programs.contains(&"code-insiders"));
        assert!(editor("kate").programs.contains(&"org.kde.kate"));
        assert!(editor("zed").windows.contains(&"Programs/Zed/Zed.exe"));
        assert!(editor("idea").programs.contains(&"intellij-idea-community"));
        assert!(editor("idea").programs.contains(&"com.jetbrains.IntelliJ-IDEA-Ultimate"));
        assert!(editor("pycharm").programs.contains(&"pycharm-professional"));
        assert!(editor("pycharm").programs.contains(&"com.jetbrains.PyCharm-Community"));
        assert!(editor("rustrover").programs.contains(&"com.jetbrains.RustRover"));
    }

    #[test]
    fn guards_all_cmd_batch_metacharacters_and_resolves_native_exes() {
        let cmd = Path::new("/tmp/code.cmd");
        let bat = Path::new("/tmp/idea.bat");
        let exe = Path::new("/tmp/Code.exe");
        for unsafe_path in [
            r"C:\Users\me\100%real\main.rs:1",
            r"C:\Users\me\%TEMP%\main.rs:1",
            r"C:\Users\me\R&D\main.rs:1",
            r"C:\Users\me\a|b\main.rs:1",
            r"C:\Users\me\a<b\main.rs:1",
            r"C:\Users\me\a>b\main.rs:1",
            r"C:\Users\me\a^b\main.rs:1",
            r"C:\Users\me\a!b\main.rs:1",
            "C:\\Users\\me\\a\"b\\main.rs:1",
            "C:\\Users\\me\\a\nb\\main.rs:1",
            "C:\\Users\\me\\a\rb\\main.rs:1",
            "C:\\Users\\me\\a\0b\\main.rs:1",
        ] {
            assert!(validate_batch_args(cmd, &["-g".into(), unsafe_path.into()]).is_err(), "cmd should reject {unsafe_path:?}");
            assert!(validate_batch_args(bat, &["--line".into(), "1".into(), unsafe_path.into()]).is_err(), "bat should reject {unsafe_path:?}");
            assert!(validate_batch_args(exe, &["-g".into(), unsafe_path.into()]).is_ok(), "native exe should accept {unsafe_path:?}");
        }
        assert!(validate_batch_args(cmd, &["-g".into(), r"C:\Users\me\my app\main.rs:1".into()]).is_ok());

        let root = std::env::temp_dir().join(format!("digup-editor-native-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let bin = root.join("bin");
        std::fs::create_dir_all(&bin).unwrap();
        let code_cmd = bin.join("code.cmd");
        let code_exe = root.join("Code.exe");
        std::fs::write(&code_cmd, "@echo off\n").unwrap();
        std::fs::write(&code_exe, "exe").unwrap();
        assert_eq!(resolve_native_exe(&code_cmd), code_exe);

        // JetBrains Toolbox .cmd wrapper resolves directly to its quoted *64.exe target.
        let jb_root = root.join("JetBrains").join("IntelliJ IDEA 2025.1").join("bin");
        std::fs::create_dir_all(&jb_root).unwrap();
        let idea_exe = jb_root.join("idea64.exe");
        std::fs::write(&idea_exe, "exe").unwrap();
        let toolbox_cmd = bin.join("idea.cmd");
        std::fs::write(&toolbox_cmd, format!("@echo off\r\nstart \"\" \"{}\" %*\r\n", idea_exe.display())).unwrap();
        assert_eq!(resolve_native_exe(&toolbox_cmd), idea_exe);

        // Standard Windows JetBrains directory scan picks the newest version under JetBrains/ or Programs/.
        let jb_older = root.join("JetBrains").join("IntelliJ IDEA 2024.1").join("bin");
        std::fs::create_dir_all(&jb_older).unwrap();
        std::fs::write(jb_older.join("idea64.exe"), "old").unwrap();
        assert_eq!(find_jetbrains_windows_exe("idea64.exe", std::slice::from_ref(&root)), Some(idea_exe));

        let prog_pycharm = root.join("Programs").join("PyCharm Professional").join("bin");
        std::fs::create_dir_all(&prog_pycharm).unwrap();
        let pycharm_exe = prog_pycharm.join("pycharm64.exe");
        std::fs::write(&pycharm_exe, "exe").unwrap();
        assert_eq!(find_jetbrains_windows_exe("pycharm64.exe", std::slice::from_ref(&root)), Some(pycharm_exe));

        std::fs::remove_dir_all(&root).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn found_on_path_and_chosen() {
        use std::os::unix::fs::PermissionsExt;
        let folder = std::env::temp_dir().join(format!("digup-editors-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&folder);
        std::fs::create_dir_all(&folder).unwrap();
        for name in ["subl", "codium", "kate"] {
            let program = folder.join(name);
            std::fs::write(&program, "#!/bin/sh\n").unwrap();
            std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o755)).unwrap();
        }
        std::fs::write(folder.join("zed"), "not runnable").unwrap();
        // A directory with +x must never be treated as a runnable binary.
        std::fs::create_dir_all(folder.join("gedit")).unwrap();
        let folders = [folder.clone()];
        assert_eq!(editor("sublime").program(&folders), Some(folder.join("subl")));
        assert_eq!(editor("kate").program(&folders), Some(folder.join("kate")));
        assert_eq!(editor("zed").program(&folders), None);
        assert_eq!(editor("gedit").program(&folders), None);
        // The first installed in the list's order, unless another installed one is chosen.
        assert_eq!(chosen_in("", &folders).map(|(editor, _)| editor.id), Some("vscodium"));
        assert_eq!(chosen_in("sublime", &folders).map(|(editor, _)| editor.id), Some("sublime"));
        assert_eq!(chosen_in("kate", &folders).map(|(editor, _)| editor.id), Some("kate"));
        assert_eq!(chosen_in("zed", &folders).map(|(editor, _)| editor.id), Some("vscodium"));
        assert!(chosen_in("default", &folders).is_none());
        std::fs::remove_dir_all(folder).unwrap();
    }

    /// Visual Studio Code's command line on Windows is a .cmd: it runs without a console window, and a path with
    /// spaces reaches it whole.
    #[cfg(windows)]
    #[test]
    fn runs_a_cmd_editor() {
        let folder = std::env::temp_dir().join(format!("digup editors {}", std::process::id()));
        std::fs::create_dir_all(&folder).unwrap();
        let program = folder.join("code.cmd");
        let said = folder.join("said.txt");
        std::fs::write(&program, format!("@echo off\r\necho %* > \"{}\"\r\n", said.display())).unwrap();
        let file = folder.join("my app").join("main.rs").display().to_string();
        editor("vscode").open(&program, &file, 12).unwrap();
        let mut text = String::new();
        for _ in 0..50 {
            text = std::fs::read_to_string(&said).unwrap_or_default();
            if text.ends_with('\n') {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(100));
        }
        assert_eq!(text.trim(), format!("-g \"{file}:12\""));
        std::fs::remove_dir_all(folder).unwrap();
    }
}
