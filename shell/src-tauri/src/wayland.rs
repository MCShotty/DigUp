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

/// Validates a Wayland panel input rectangle: origins must be non-negative, width and height must be positive, and
/// coordinates must not overflow.
#[cfg(any(target_os = "linux", test))]
fn valid_area(area: (i32, i32, i32, i32)) -> Option<(i32, i32, i32, i32)> {
    let (x, y, width, height) = area;
    if x < 0
        || y < 0
        || width <= 0
        || height <= 0
        || x.checked_add(width).is_none()
        || y.checked_add(height).is_none()
    {
        return None;
    }
    Some((x, y, width, height))
}

/// Validates floating-point coordinates from JS before converting to integer GTK coordinates: rejects NaN/infinity,
/// negative origins, non-positive sizes, and values overflowing `i32`.
#[allow(dead_code)]
pub fn valid_area_f64(x: f64, y: f64, width: f64, height: f64) -> Option<(i32, i32, i32, i32)> {
    if !x.is_finite() || !y.is_finite() || !width.is_finite() || !height.is_finite() {
        return None;
    }
    if x < 0.0 || y < 0.0 || width <= 0.0 || height <= 0.0 {
        return None;
    }
    let max = i32::MAX as f64;
    let (xf, yf, wc, hc) = (x.floor(), y.floor(), width.ceil(), height.ceil());
    if xf > max || yf > max || wc > max || hc > max {
        return None;
    }
    let (xi, yi, wi, hi) = (xf as i32, yf as i32, wc as i32, hc as i32);
    if xi < 0 || yi < 0 || wi <= 0 || hi <= 0 || xi.checked_add(wi).is_none() || yi.checked_add(hi).is_none() {
        return None;
    }
    Some((xi, yi, wi, hi))
}

/// The panel in its window (x, y, width, height): the part that takes the pointer.
#[cfg(target_os = "linux")]
static AREA: Mutex<Option<(i32, i32, i32, i32)>> = Mutex::new(None);

/// Clears any cached Wayland panel input rectangle (call when hiding the panel so a stale pre-maximize region isn't
/// reapplied on the next `size-allocate` before WebKit finishes laying out the maximized window).
pub fn clear_area() {
    #[cfg(target_os = "linux")]
    {
        *AREA.lock().unwrap_or_else(|e| e.into_inner()) = None;
    }
}

/// Keeps the pointer to the panel's area. GTK gives the whole window the pointer again each time it lays the window
/// out, so the area goes back on after it.
#[cfg(target_os = "linux")]
pub fn track(panel: &tauri::WebviewWindow) {
    // Clear any stale region left over from a previous panel window (e.g. after remake_panel).
    clear_area();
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
        assert_eq!(valid_area((0, 0, 640, 420)), Some((0, 0, 640, 420)));
        assert_eq!(valid_area((-1, 0, 640, 420)), None);
        assert_eq!(valid_area((0, -1, 640, 420)), None);
        assert_eq!(valid_area((0, 0, 0, 400)), None);
        assert_eq!(valid_area((0, 0, 400, 0)), None);
        assert_eq!(valid_area((0, 0, -10, 400)), None);
        assert_eq!(valid_area((0, 0, 400, -1)), None);
        assert_eq!(valid_area((i32::MAX, 0, 10, 10)), None);
        assert_eq!(valid_area((0, i32::MAX, 10, 10)), None);
    }

    #[test]
    fn rejects_non_finite_and_negative_f64_areas() {
        assert_eq!(valid_area_f64(100.4, 80.9, 640.2, 420.1), Some((100, 80, 641, 421)));
        assert_eq!(valid_area_f64(0.0, 0.0, 780.0, 56.0), Some((0, 0, 780, 56)));
        assert_eq!(valid_area_f64(f64::NAN, 0.0, 640.0, 400.0), None);
        assert_eq!(valid_area_f64(0.0, f64::INFINITY, 640.0, 400.0), None);
        assert_eq!(valid_area_f64(0.0, 0.0, f64::NEG_INFINITY, 400.0), None);
        assert_eq!(valid_area_f64(0.0, 0.0, 640.0, f64::NAN), None);
        assert_eq!(valid_area_f64(-0.1, 0.0, 640.0, 400.0), None);
        assert_eq!(valid_area_f64(0.0, -5.0, 640.0, 400.0), None);
        assert_eq!(valid_area_f64(0.0, 0.0, 0.0, 400.0), None);
        assert_eq!(valid_area_f64(1e20, 0.0, 640.0, 400.0), None);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn clear_area_resets_cached_region() {
        *AREA.lock().unwrap_or_else(|e| e.into_inner()) = Some((10, 20, 300, 400));
        clear_area();
        assert_eq!(*AREA.lock().unwrap_or_else(|e| e.into_inner()), None);
    }
}
