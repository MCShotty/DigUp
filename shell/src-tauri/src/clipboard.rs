//! Copying a result as a file (Ctrl+C), to paste in a file manager, a mail or a chat: the system's file list on Windows
//! (CF_HDROP, as Explorer's own Copy), GNOME's and the freedesktop file targets on Linux (Files, Dolphin and the rest take
//! one of them), with the path as text besides.

use std::path::Path;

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
pub fn copy_file(window: &tauri::WebviewWindow, path: &Path) -> Result<(), String> {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Foundation::{GlobalFree, POINT};
    use windows_sys::Win32::System::DataExchange::{CloseClipboard, EmptyClipboard, SetClipboardData};
    use windows_sys::Win32::System::Memory::{GlobalAlloc, GlobalLock, GlobalUnlock, GMEM_MOVEABLE};
    use windows_sys::Win32::UI::Shell::DROPFILES;
    const CF_HDROP: u32 = 15;
    // DROPFILES, then the paths, each ending in a NUL and the list in another; written as Windows writes them (the helper
    // reports "D:/…").
    let native = std::path::PathBuf::from(path.to_string_lossy().replace('/', "\\"));
    let names: Vec<u16> = native.as_os_str().encode_wide().chain([0, 0]).collect();
    let header = std::mem::size_of::<DROPFILES>();
    let names_bytes = names.len().checked_mul(2).ok_or_else(|| "path too long for the clipboard".to_string())?;
    let total = header.checked_add(names_bytes).ok_or_else(|| "path too long for the clipboard".to_string())?;
    let owner = window.hwnd().map_err(|error| error.to_string())?.0 as _;
    // SAFETY: the memory is allocated for the header and the names and written within that; once the clipboard has it,
    // it's the clipboard's (freed here only when it didn't take it).
    unsafe {
        let memory = GlobalAlloc(GMEM_MOVEABLE, total);
        if memory.is_null() {
            return Err("no memory for the clipboard".into());
        }
        let start = GlobalLock(memory) as *mut u8;
        if start.is_null() {
            GlobalFree(memory);
            return Err("couldn't lock clipboard memory".into());
        }
        start.cast::<DROPFILES>().write(DROPFILES { pFiles: header as u32, pt: POINT { x: 0, y: 0 }, fNC: 0, fWide: 1 });
        std::ptr::copy_nonoverlapping(names.as_ptr().cast::<u8>(), start.add(header), names_bytes);
        GlobalUnlock(memory);
        // The window owns the clipboard: without an owner, Windows won't take the data.
        if !open_clipboard_with_retry(owner) {
            GlobalFree(memory);
            return Err("the clipboard is busy".into());
        }
        if EmptyClipboard() == 0 {
            CloseClipboard();
            GlobalFree(memory);
            return Err("couldn't clear the clipboard".into());
        }
        let taken = !SetClipboardData(CF_HDROP, memory).is_null();
        CloseClipboard();
        if !taken {
            GlobalFree(memory);
            return Err("the clipboard didn't take the file".into());
        }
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

/// GTK's clipboard, from the main thread; it answers whoever pastes for as long as DigUp runs (it lives in the tray).
#[cfg(target_os = "linux")]
pub fn copy_file(window: &tauri::WebviewWindow, path: &Path) -> Result<(), String> {
    use gio::prelude::FileExt;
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
        Ok(())
    })
}

#[cfg(not(any(windows, target_os = "linux")))]
pub fn copy_file(_: &tauri::WebviewWindow, _: &Path) -> Result<(), String> {
    Err("the shell copies files on Windows and Linux (on a Mac, the DigUp app does)".into())
}

/// Copies plain UTF-8 text (e.g. a diagnostics report) to the system clipboard.
#[cfg(windows)]
pub fn copy_text(window: &tauri::WebviewWindow, text: &str) -> Result<(), String> {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Foundation::GlobalFree;
    use windows_sys::Win32::System::DataExchange::{CloseClipboard, EmptyClipboard, SetClipboardData};
    use windows_sys::Win32::System::Memory::{GlobalAlloc, GlobalLock, GlobalUnlock, GMEM_MOVEABLE};
    const CF_UNICODETEXT: u32 = 13;
    let wide: Vec<u16> = std::ffi::OsStr::new(text).encode_wide().chain([0]).collect();
    let total = wide.len().checked_mul(2).ok_or_else(|| "text too long for the clipboard".to_string())?;
    let owner = window.hwnd().map_err(|error| error.to_string())?.0 as _;
    unsafe {
        let memory = GlobalAlloc(GMEM_MOVEABLE, total);
        if memory.is_null() {
            return Err("no memory for the clipboard".into());
        }
        let dst = GlobalLock(memory) as *mut u16;
        if dst.is_null() {
            GlobalFree(memory);
            return Err("couldn't lock clipboard memory".into());
        }
        std::ptr::copy_nonoverlapping(wide.as_ptr(), dst, wide.len());
        GlobalUnlock(memory);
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
        let targets = [
            gtk::TargetEntry::new("UTF8_STRING", gtk::TargetFlags::empty(), 0),
            gtk::TargetEntry::new("text/plain;charset=utf-8", gtk::TargetFlags::empty(), 0),
            gtk::TargetEntry::new("TEXT", gtk::TargetFlags::empty(), 0),
            gtk::TargetEntry::new("STRING", gtk::TargetFlags::empty(), 0),
        ];
        let clipboard = gtk::Clipboard::for_display(&display, &gtk::gdk::SELECTION_CLIPBOARD);
        let ok = clipboard.set_with_data(&targets, move |_, selection, _| {
            selection.set_text(&owned);
        });
        if !ok {
            return Err("the clipboard didn't take the text".into());
        }
        Ok(())
    })
}

#[cfg(not(any(windows, target_os = "linux")))]
pub fn copy_text(_: &tauri::WebviewWindow, _: &str) -> Result<(), String> {
    Err("copy_text is supported on Windows and Linux".into())
}
