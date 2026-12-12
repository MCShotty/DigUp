//! The panel on Wayland, where an app can't place its windows (the desktop puts them: GNOME at the top left). To have
//! it centered (Settings), its window fills the screen's work area instead (maximized and transparent), the page draws
//! the panel where the Mac app puts it, and the window takes the pointer only over the panel, so a click beside it
//! reaches the app below. That costs memory with the screen's size (screen-sized frames), so it's the person's choice.

#[cfg(target_os = "linux")]
use gtk::prelude::*;
#[cfg(target_os = "linux")]
use std::sync::Mutex;

/// GTK runs on Wayland here: the desktop places DigUp's windows.
pub fn active() -> bool {
    #[cfg(target_os = "linux")]
    return gtk::gdk::Display::default().is_some_and(|display| display.backend().is_wayland());
    #[cfg(not(target_os = "linux"))]
    false
}

/// Validates a Wayland panel input rectangle: width and height must be positive and coordinates must not overflow.
#[cfg(any(target_os = "linux", test))]
fn valid_area(area: (i32, i32, i32, i32)) -> Option<(i32, i32, i32, i32)> {
    let (x, y, width, height) = area;
    if width <= 0 || height <= 0 || x.checked_add(width).is_none() || y.checked_add(height).is_none() {
        return None;
    }
    Some((x, y, width, height))
}

/// The panel in its window (x, y, width, height): the part that takes the pointer.
#[cfg(target_os = "linux")]
static AREA: Mutex<Option<(i32, i32, i32, i32)>> = Mutex::new(None);

/// Keeps the pointer to the panel's area. GTK gives the whole window the pointer again each time it lays the window
/// out, so the area goes back on after it.
#[cfg(target_os = "linux")]
pub fn track(panel: &tauri::WebviewWindow) {
    // Clear any stale region left over from a previous panel window (e.g. after remake_panel).
    *AREA.lock().unwrap_or_else(|e| e.into_inner()) = None;
    if let Ok(window) = panel.gtk_window() {
        window.connect_size_allocate(|window, _| apply(window));
    }
}

/// Where the panel is now (the page measures it).
#[cfg(target_os = "linux")]
pub fn set_area(panel: &tauri::WebviewWindow, area: (i32, i32, i32, i32)) {
    let Some(area) = valid_area(area) else { return };
    *AREA.lock().unwrap_or_else(|e| e.into_inner()) = Some(area);
    let window = panel.clone();
    let _ = panel.run_on_main_thread(move || {
        if let Ok(window) = window.gtk_window() {
            apply(&window);
        }
    });
}

#[cfg(target_os = "linux")]
fn apply(window: &impl IsA<gtk::Widget>) {
    let Some((x, y, width, height)) = (*AREA.lock().unwrap_or_else(|e| e.into_inner())).and_then(valid_area) else {
        return;
    };
    let region = gtk::cairo::Region::create_rectangle(&gtk::cairo::RectangleInt::new(x, y, width, height));
    window.input_shape_combine_region(Some(&region));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_empty_negative_and_overflowing_areas() {
        assert_eq!(valid_area((100, 80, 640, 420)), Some((100, 80, 640, 420)));
        assert_eq!(valid_area((0, 0, 0, 400)), None);
        assert_eq!(valid_area((0, 0, 400, 0)), None);
        assert_eq!(valid_area((0, 0, -10, 400)), None);
        assert_eq!(valid_area((0, 0, 400, -1)), None);
        assert_eq!(valid_area((i32::MAX, 0, 10, 10)), None);
        assert_eq!(valid_area((0, i32::MAX, 10, 10)), None);
    }
}
