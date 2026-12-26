//! Copying a result as a file (Ctrl+C), to paste in a file manager, a mail or a chat: the system's file list on Windows
//! (CF_HDROP, as Explorer's own Copy), GNOME's and the freedesktop file targets on Linux (Files, Dolphin and the rest take
//! one of them), with the path as text besides.

use std::path::Path;

/// Normalizes a Windows path for clipboard targets: turns `/` into `\` and strips `\\?\` / `\\?\UNC\` verbatim
/// prefixes so Explorer, terminals, and chat apps receive a standard path.
#[cfg(any(windows, test))]
fn normalize_windows_clipboard_path(path: &Path) -> String {
    let replaced = path.to_string_lossy().replace('/', "\\");
    if replaced.get(..8).is_some_and(|prefix| prefix.eq_ignore_ascii_case(r"\\?\UNC\")) {
        format!(r"\\{}", &replaced[8..])
    } else if let Some(rest) = replaced.strip_prefix(r"\\?\") {
        rest.to_string()
    } else {
        replaced
    }
}

/// Validates a Linux filesystem path before placing it on the clipboard: must be absolute and exist on disk.
#[cfg(any(target_os = "linux", test))]
fn validate_linux_copy_path(path: &Path) -> Result<(), String> {
    if !path.is_absolute() {
        return Err("cannot copy a relative path".into());
    }
    if !path.exists() {
        return Err("file no longer exists".into());
    }
    Ok(())
}

#[cfg(windows)]
unsafe fn open_clipboard_with_retry(owner: windows_sys::Win32::Foundation::HWND) -> bool {
    use windows_sys::Win32::System::DataExchange::OpenClipboard;
    for attempt in 0..5 {
        if OpenClipboard(owner) != 0 {
            return true;
        }
        if attempt < 4 {
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
    }
    false
}

#[cfg(windows)]
unsafe fn alloc_clipboard_bytes(bytes: &[u8]) -> Result<*mut core::ffi::c_void, String> {
    use windows_sys::Win32::Foundation::GlobalFree;
    use windows_sys::Win32::System::Memory::{GlobalAlloc, GlobalLock, GlobalUnlock, GMEM_MOVEABLE};
    let memory = GlobalAlloc(GMEM_MOVEABLE, bytes.len());
    if memory.is_null() {
        return Err("no memory for the clipboard".into());
    }
    let dst = GlobalLock(memory) as *mut u8;
    if dst.is_null() {
        GlobalFree(memory);
        return Err("couldn't lock clipboard memory".into());
    }
    std::ptr::copy_nonoverlapping(bytes.as_ptr(), dst, bytes.len());
    GlobalUnlock(memory);
    Ok(memory)
}

#[cfg(windows)]
pub fn copy_file(window: &tauri::WebviewWindow, path: impl AsRef<Path>) -> Result<(), String> {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Foundation::{GlobalFree, POINT};
    use windows_sys::Win32::System::DataExchange::{
        CloseClipboard, EmptyClipboard, RegisterClipboardFormatW, SetClipboardData,
    };
    use windows_sys::Win32::UI::Shell::DROPFILES;

    const CF_UNICODETEXT: u32 = 13;
    const CF_HDROP: u32 = 15;
    const DROPEFFECT_COPY: u32 = 1;

    let path = path.as_ref();
    let native = normalize_windows_clipboard_path(path);
    if native.is_empty() {
        return Err("cannot copy an empty path".into());
    }

    // 1. CF_HDROP: DROPFILES header followed by double-NUL-terminated UTF-16 path list.
    let drop_names: Vec<u16> = std::ffi::OsStr::new(&native).encode_wide().chain([0, 0]).collect();
    let header = std::mem::size_of::<DROPFILES>();
    let names_bytes = drop_names
        .len()
        .checked_mul(2)
        .ok_or_else(|| "path too long for the clipboard".to_string())?;
    let total_drop = header
        .checked_add(names_bytes)
        .ok_or_else(|| "path too long for the clipboard".to_string())?;
    let mut hdrop_buf = vec![0u8; total_drop];
    let drop_header = DROPFILES {
        pFiles: header as u32,
        pt: POINT { x: 0, y: 0 },
        fNC: 0,
        fWide: 1,
    };
    // SAFETY: `hdrop_buf` has size `total_drop >= size_of::<DROPFILES>()` and `copy_nonoverlapping` handles alignment.
    unsafe {
        std::ptr::copy_nonoverlapping(
            (&drop_header as *const DROPFILES).cast::<u8>(),
            hdrop_buf.as_mut_ptr(),
            header,
        );
        std::ptr::copy_nonoverlapping(
            drop_names.as_ptr().cast::<u8>(),
            hdrop_buf.as_mut_ptr().add(header),
            names_bytes,
        );
    }

    // 2. CF_UNICODETEXT: single-NUL-terminated UTF-16 path so Ctrl+V works in terminals, editors, and chats.
    let text_wide: Vec<u16> = std::ffi::OsStr::new(&native).encode_wide().chain([0]).collect();
    let text_bytes = text_wide
        .len()
        .checked_mul(2)
        .ok_or_else(|| "path too long for the clipboard".to_string())?;
    let mut text_buf = vec![0u8; text_bytes];
    unsafe {
        std::ptr::copy_nonoverlapping(text_wide.as_ptr().cast::<u8>(), text_buf.as_mut_ptr(), text_bytes);
    }

    // 3. Preferred DropEffect: DROPEFFECT_COPY (1) so file managers always copy rather than move.
    let effect_buf = DROPEFFECT_COPY.to_le_bytes();
    let drop_effect_name: Vec<u16> = "Preferred DropEffect\0".encode_utf16().collect();

    let owner = window.hwnd().map_err(|error| error.to_string())?.0 as _;

    // SAFETY: each `GlobalAlloc` block is either transferred to Windows via `SetClipboardData` or freed on error.
    unsafe {
        let drop_effect_fmt = RegisterClipboardFormatW(drop_effect_name.as_ptr());
        let hdrop_mem = alloc_clipboard_bytes(&hdrop_buf)?;
        let text_mem = match alloc_clipboard_bytes(&text_buf) {
            Ok(mem) => mem,
            Err(err) => {
                GlobalFree(hdrop_mem);
                return Err(err);
            }
        };
        let effect_mem = if drop_effect_fmt != 0 {
            alloc_clipboard_bytes(&effect_buf).ok()
        } else {
            None
        };

        // The window owns the clipboard: without an owner, Windows won't take the data.
        if !open_clipboard_with_retry(owner) {
            GlobalFree(hdrop_mem);
            GlobalFree(text_mem);
            if let Some(mem) = effect_mem {
                GlobalFree(mem);
            }
            return Err("the clipboard is busy".into());
        }
        if EmptyClipboard() == 0 {
            CloseClipboard();
            GlobalFree(hdrop_mem);
            GlobalFree(text_mem);
            if let Some(mem) = effect_mem {
                GlobalFree(mem);
            }
            return Err("couldn't clear the clipboard".into());
        }

        let taken_hdrop = !SetClipboardData(CF_HDROP, hdrop_mem).is_null();
        if !taken_hdrop {
            CloseClipboard();
            GlobalFree(hdrop_mem);
            GlobalFree(text_mem);
            if let Some(mem) = effect_mem {
                GlobalFree(mem);
            }
            return Err("the clipboard didn't take the file".into());
        }

        if SetClipboardData(CF_UNICODETEXT, text_mem).is_null() {
            GlobalFree(text_mem);
        }
        if let Some(mem) = effect_mem {
            if SetClipboardData(drop_effect_fmt, mem).is_null() {
                GlobalFree(mem);
            }
        }
        CloseClipboard();
    }
    Ok(())
}

/// Runs a GTK clipboard operation on the main thread and propagates its result without deadlocking if we are already
/// on the GTK main thread.
#[cfg(target_os = "linux")]
fn run_on_gtk_main<T: Send + 'static>(
    window: &tauri::WebviewWindow,
    f: impl FnOnce() -> Result<T, String> + Send + 'static,
) -> Result<T, String> {
    if gtk::is_initialized_main_thread() {
        return f();
    }
    let (tx, rx) = std::sync::mpsc::sync_channel(1);
    window
        .run_on_main_thread(move || {
            let _ = tx.send(f());
        })
        .map_err(|error| error.to_string())?;
    rx.recv_timeout(std::time::Duration::from_secs(2))
        .map_err(|_| "the clipboard didn't answer in time".to_string())?
}

/// Marks all currently offered clipboard targets storable and hands them to the desktop clipboard manager so contents
/// persist after the panel hides or DigUp exits.
#[cfg(target_os = "linux")]
fn persist_gtk_clipboard(clipboard: &gtk::Clipboard) {
    use gtk::glib::translate::ToGlibPtr;
    // SAFETY: passing `(NULL, 0)` tells GTK that all current clipboard targets can be stored.
    unsafe {
        gtk::ffi::gtk_clipboard_set_can_store(clipboard.to_glib_none().0, std::ptr::null(), 0);
    }
    clipboard.store();
}

/// GTK's clipboard, from the main thread; it answers whoever pastes and hands targets to the clipboard manager.
#[cfg(target_os = "linux")]
pub fn copy_file(window: &tauri::WebviewWindow, path: impl AsRef<Path>) -> Result<(), String> {
    use gio::prelude::FileExt;
    let path = path.as_ref();
    validate_linux_copy_path(path)?;
    let uri = gio::File::for_path(path).uri().to_string();
    let text = path.display().to_string();
    run_on_gtk_main(window, move || {
        let Some(display) = gtk::gdk::Display::default() else {
            return Err("no display for the clipboard".into());
        };
        let targets = [
            gtk::TargetEntry::new("x-special/gnome-copied-files", gtk::TargetFlags::empty(), 0),
            gtk::TargetEntry::new("text/uri-list", gtk::TargetFlags::empty(), 1),
            gtk::TargetEntry::new("UTF8_STRING", gtk::TargetFlags::empty(), 2),
            gtk::TargetEntry::new("text/plain;charset=utf-8", gtk::TargetFlags::empty(), 2),
            gtk::TargetEntry::new("text/plain", gtk::TargetFlags::empty(), 2),
        ];
        let clipboard = gtk::Clipboard::for_display(&display, &gtk::gdk::SELECTION_CLIPBOARD);
        let ok = clipboard.set_with_data(&targets, move |_, selection, info| match info {
            0 => selection.set(&selection.target(), 8, format!("copy\n{uri}").as_bytes()),
            1 => selection.set(&selection.target(), 8, format!("{uri}\r\n").as_bytes()),
            _ => {
                selection.set_text(&text);
            }
        });
        if !ok {
            return Err("the clipboard didn't take the file".into());
        }
        persist_gtk_clipboard(&clipboard);
        Ok(())
    })
}

#[cfg(not(any(windows, target_os = "linux")))]
pub fn copy_file(_: &tauri::WebviewWindow, _: impl AsRef<Path>) -> Result<(), String> {
    Err("the shell copies files on Windows and Linux (on a Mac, the DigUp app does)".into())
}

/// Copies plain UTF-8 text (e.g. a diagnostics report or file path) to the system clipboard.
#[cfg(windows)]
pub fn copy_text(window: &tauri::WebviewWindow, text: &str) -> Result<(), String> {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Foundation::GlobalFree;
    use windows_sys::Win32::System::DataExchange::{CloseClipboard, EmptyClipboard, SetClipboardData};
    const CF_UNICODETEXT: u32 = 13;
    let wide: Vec<u16> = std::ffi::OsStr::new(text).encode_wide().chain([0]).collect();
    let total = wide
        .len()
        .checked_mul(2)
        .ok_or_else(|| "text too long for the clipboard".to_string())?;
    let mut buf = vec![0u8; total];
    unsafe {
        std::ptr::copy_nonoverlapping(wide.as_ptr().cast::<u8>(), buf.as_mut_ptr(), total);
    }
    let owner = window.hwnd().map_err(|error| error.to_string())?.0 as _;
    unsafe {
        let memory = alloc_clipboard_bytes(&buf)?;
        if !open_clipboard_with_retry(owner) {
            GlobalFree(memory);
            return Err("the clipboard is busy".into());
        }
        if EmptyClipboard() == 0 {
            CloseClipboard();
            GlobalFree(memory);
            return Err("couldn't clear the clipboard".into());
        }
        let taken = !SetClipboardData(CF_UNICODETEXT, memory).is_null();
        CloseClipboard();
        if !taken {
            GlobalFree(memory);
            return Err("the clipboard didn't take the text".into());
        }
    }
    Ok(())
}

#[cfg(target_os = "linux")]
pub fn copy_text(window: &tauri::WebviewWindow, text: &str) -> Result<(), String> {
    let owned = text.to_string();
    run_on_gtk_main(window, move || {
        let Some(display) = gtk::gdk::Display::default() else {
            return Err("no display for the clipboard".into());
        };
        let clipboard = gtk::Clipboard::for_display(&display, &gtk::gdk::SELECTION_CLIPBOARD);
        clipboard.set_text(&owned);
        persist_gtk_clipboard(&clipboard);
        Ok(())
    })
}

#[cfg(not(any(windows, target_os = "linux")))]
pub fn copy_text(_: &tauri::WebviewWindow, _: &str) -> Result<(), String> {
    Err("copy_text is supported on Windows and Linux".into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalizes_windows_clipboard_paths_and_strips_verbatim_prefixes() {
        assert_eq!(normalize_windows_clipboard_path(Path::new("C:/Users/me/doc.pdf")), r"C:\Users\me\doc.pdf");
        assert_eq!(normalize_windows_clipboard_path(Path::new(r"\\?\C:\Users\me\doc.pdf")), r"C:\Users\me\doc.pdf");
        assert_eq!(
            normalize_windows_clipboard_path(Path::new(r"\\?\UNC\server\share\doc.pdf")),
            r"\\server\share\doc.pdf"
        );
        assert_eq!(
            normalize_windows_clipboard_path(Path::new(r"\\?\unc\server\share\doc.pdf")),
            r"\\server\share\doc.pdf"
        );
        assert_eq!(
            normalize_windows_clipboard_path(Path::new(r"\\server\share\doc.pdf")),
            r"\\server\share\doc.pdf"
        );
        // Non-ASCII paths whose byte index 8 falls inside a multi-byte UTF-8 character must never panic.
        assert_eq!(
            normalize_windows_clipboard_path(Path::new("日本語/フォルダ/file.txt")),
            r"日本語\フォルダ\file.txt"
        );
    }

    #[test]
    fn validates_linux_copy_paths() {
        assert!(validate_linux_copy_path(Path::new("relative/file.txt")).is_err());
        let existing = std::env::temp_dir();
        let missing = existing.join("digup-missing-clipboard-test-file-12345");
        assert!(validate_linux_copy_path(&missing).is_err());
        assert!(validate_linux_copy_path(&existing).is_ok());
    }
}
