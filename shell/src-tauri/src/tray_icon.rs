//! The tray icon: DigUp's logo (Resources/AppIcon/tray.svg and its tray*.png, as the Mac app's menubar shows it). While
//! the model downloads or files index, the tiles are dimmed and get their color back in a sweep from the top, clockwise,
//! as far as it has come; while indexing is paused, two bars take the D's place. An update waiting puts a red dot at the
//! top right, as on the Mac.

use std::f64::consts::TAU;
use std::sync::OnceLock;
use tauri::image::Image;

const LOGO: &[u8] = include_bytes!("../../../Resources/AppIcon/tray.png");
const DIMMED: &[u8] = include_bytes!("../../../Resources/AppIcon/tray-dim.png");
const PAUSED: &[u8] = include_bytes!("../../../Resources/AppIcon/tray-paused.png");

struct Decoded {
    rgba: Vec<u8>,
    width: u32,
    height: u32,
}

impl Decoded {
    fn from_png(png: &[u8]) -> Self {
        let img = Image::from_bytes(png).expect("the tray's pictures are PNGs");
        Self { rgba: img.rgba().to_vec(), width: img.width(), height: img.height() }
    }

    fn as_image(&'static self) -> Image<'static> {
        Image::new(&self.rgba, self.width, self.height)
    }
}

static LOGO_DECODED: OnceLock<Decoded> = OnceLock::new();
static DIMMED_DECODED: OnceLock<Decoded> = OnceLock::new();
static PAUSED_DECODED: OnceLock<Decoded> = OnceLock::new();

fn cached(slot: &'static OnceLock<Decoded>, png: &'static [u8]) -> &'static Decoded {
    slot.get_or_init(|| Decoded::from_png(png))
}

/// What the icon shows: progress (0…1) or none, whether indexing is paused, held for quiet hours, in an error state,
/// and whether an update waits.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Look {
    /// In steps of a twenty-fourth of a turn: a tray icon redraws only when the sweep visibly moves.
    pub step: Option<u8>,
    pub paused: bool,
    pub held: bool,
    pub error: bool,
    pub update: bool,
}

impl Look {
    pub fn new(progress: Option<f64>, paused: bool) -> Look {
        Self::status(paused, false, false, progress, false)
    }

    pub fn status(paused: bool, held: bool, error: bool, progress: Option<f64>, update: bool) -> Look {
        let step = if paused || held {
            None
        } else {
            progress.filter(|p| p.is_finite()).map(|progress| {
                if progress <= 0.0 {
                    0
                } else if progress >= 1.0 {
                    24
                } else {
                    // Active indexing (0 < progress < 1) stays in 1..=23 so 0.01 isn't invisible and 0.99 never looks idle.
                    ((progress * 24.0).round() as u8).clamp(1, 23)
                }
            })
        };
        Look { step, paused, held, error, update }
    }

    pub fn with_update(self, update: bool) -> Look {
        Look { update, ..self }
    }

    #[allow(dead_code)]
    pub fn with_held(self, held: bool) -> Look {
        let step = if self.paused || held { None } else { self.step };
        Look { held, step, ..self }
    }

    #[allow(dead_code)]
    pub fn with_error(self, error: bool) -> Look {
        Look { error, ..self }
    }
}

/// The idle full-color DigUp tray logo.
#[allow(dead_code)]
pub fn logo() -> Image<'static> {
    cached(&LOGO_DECODED, LOGO).as_image()
}

/// Backward-compatible helper for paused/progress/update tray icon states.
#[allow(dead_code)]
pub fn for_state(paused: bool, progress: Option<f64>, update: bool) -> Image<'static> {
    image(Look::new(progress, paused).with_update(update))
}

/// Renders the tray icon for the full indexing/app status (paused, quiet-hours held, error, progress, update).
pub fn for_status(paused: bool, held: bool, error: bool, progress: Option<f64>, update: bool) -> Image<'static> {
    image(Look::status(paused, held, error, progress, update))
}

/// Smooth 1-pixel anti-aliased coverage from a signed distance (`<= -0.5` is opaque, `>= 0.5` is transparent).
fn smooth_cov(signed_dist: f64) -> f64 {
    (0.5 - signed_dist).clamp(0.0, 1.0)
}

/// Smoothly erases alpha under a badge cutout ring so the badge reads cleanly against the icon.
fn erase_alpha(pixel: &mut [u8], cutout_cov: f64) {
    let cov = cutout_cov.clamp(0.0, 1.0);
    if cov <= 0.0 {
        return;
    }
    let keep = 1.0 - cov;
    let new_a = (f64::from(pixel[3]) * keep).round().clamp(0.0, 255.0) as u8;
    pixel[3] = new_a;
    if new_a == 0 {
        pixel[0] = 0;
        pixel[1] = 0;
        pixel[2] = 0;
    }
}

/// Porter-Duff source-over compositing of an opaque RGB badge with anti-aliased coverage onto a straight-RGBA pixel.
fn over_rgb(dst: &mut [u8], src: [u8; 3], cov: f64) {
    let sa = cov.clamp(0.0, 1.0);
    if sa <= 0.0 {
        return;
    }
    if sa >= 1.0 {
        dst[0] = src[0];
        dst[1] = src[1];
        dst[2] = src[2];
        dst[3] = 255;
        return;
    }
    let da = f64::from(dst[3]) / 255.0;
    let out_a = sa + da * (1.0 - sa);
    if out_a <= 0.0 {
        dst.copy_from_slice(&[0, 0, 0, 0]);
        return;
    }
    for c in 0..3 {
        let num = f64::from(src[c]) * sa + f64::from(dst[c]) * da * (1.0 - sa);
        dst[c] = (num / out_a).round().clamp(0.0, 255.0) as u8;
    }
    dst[3] = (out_a * 255.0).round().clamp(0.0, 255.0) as u8;
}

/// Blends two straight-RGBA pixels in premultiplied space (`t = 0` → `a`, `t = 1` → `b`).
fn blend_rgba(a: &[u8], b: &[u8], t: f64) -> [u8; 4] {
    let t = t.clamp(0.0, 1.0);
    if t <= 0.0 {
        return [a[0], a[1], a[2], a[3]];
    }
    if t >= 1.0 {
        return [b[0], b[1], b[2], b[3]];
    }
    let aa = f64::from(a[3]) / 255.0;
    let ba = f64::from(b[3]) / 255.0;
    let out_a = aa * (1.0 - t) + ba * t;
    if out_a <= 0.0 {
        return [0, 0, 0, 0];
    }
    let mut out = [0u8; 4];
    for c in 0..3 {
        let premul = f64::from(a[c]) * aa * (1.0 - t) + f64::from(b[c]) * ba * t;
        out[c] = (premul / out_a).round().clamp(0.0, 255.0) as u8;
    }
    out[3] = (out_a * 255.0).round().clamp(0.0, 255.0) as u8;
    out
}

/// Distance from point `(px, py)` to the line segment `(ax, ay) -> (bx, by)` minus capsule radius `r`.
fn sd_capsule(px: f64, py: f64, ax: f64, ay: f64, bx: f64, by: f64, r: f64) -> f64 {
    let (pax, pay) = (px - ax, py - ay);
    let (bax, bay) = (bx - ax, by - ay);
    let denom = bax * bax + bay * bay;
    let h = if denom > 0.0 { ((pax * bax + pay * bay) / denom).clamp(0.0, 1.0) } else { 0.0 };
    let dx = pax - bax * h;
    let dy = pay - bay * h;
    (dx * dx + dy * dy).sqrt() - r
}

fn draw_update_badge(rgba: &mut [u8], width: u32, height: u32) {
    if width == 0 || height == 0 {
        return;
    }
    // Red dot at top-right with an anti-aliased cutout ring (matching the Mac's StatusIcon at 18pt).
    let scale = f64::from(width) / 18.0;
    let (cx, cy) = (15.0 * scale, 3.0 * scale);
    let dot_r = 2.25 * scale;
    let cutout_r = 3.5 * scale;
    for (index, pixel) in rgba.chunks_exact_mut(4).enumerate() {
        let x = (index as u32 % width) as f64 + 0.5 - cx;
        let y = (index as u32 / width) as f64 + 0.5 - cy;
        let dist = (x * x + y * y).sqrt();
        if dist <= cutout_r + 1.0 {
            erase_alpha(pixel, smooth_cov(dist - cutout_r));
            over_rgb(pixel, [255, 59, 48], smooth_cov(dist - dot_r));
        }
    }
}

fn draw_held_badge(rgba: &mut [u8], width: u32, height: u32) {
    if width == 0 || height == 0 {
        return;
    }
    // Quiet-hours crescent moon badge at bottom-right in soft indigo-blue.
    let scale = f64::from(width) / 18.0;
    let (cx, cy) = (14.1 * scale, 14.1 * scale);
    let outer_r = 2.65 * scale;
    let cutout_r = 3.65 * scale;
    let (sx, sy) = (cx + 1.15 * scale, cy - 0.85 * scale);
    let sub_r = 2.15 * scale;
    for (index, pixel) in rgba.chunks_exact_mut(4).enumerate() {
        let px = (index as u32 % width) as f64 + 0.5;
        let py = (index as u32 / width) as f64 + 0.5;
        let dist_outer = ((px - cx).powi(2) + (py - cy).powi(2)).sqrt();
        if dist_outer <= cutout_r + 1.0 {
            let d_outer = dist_outer - outer_r;
            let d_sub = ((px - sx).powi(2) + (py - sy).powi(2)).sqrt() - sub_r;
            let d_moon = d_outer.max(-d_sub);
            erase_alpha(pixel, smooth_cov(dist_outer - cutout_r));
            over_rgb(pixel, [110, 142, 235], smooth_cov(d_moon));
        }
    }
}

fn draw_error_badge(rgba: &mut [u8], width: u32, height: u32) {
    if width == 0 || height == 0 {
        return;
    }
    // Error/warning badge at bottom-right: vibrant orange-red disc with crisp white exclamation mark.
    let scale = f64::from(width) / 18.0;
    let (cx, cy) = (14.1 * scale, 14.1 * scale);
    let badge_r = 2.75 * scale;
    let cutout_r = 3.8 * scale;
    for (index, pixel) in rgba.chunks_exact_mut(4).enumerate() {
        let px = (index as u32 % width) as f64 + 0.5;
        let py = (index as u32 / width) as f64 + 0.5;
        let dist = ((px - cx).powi(2) + (py - cy).powi(2)).sqrt();
        if dist <= cutout_r + 1.0 {
            erase_alpha(pixel, smooth_cov(dist - cutout_r));
            over_rgb(pixel, [234, 88, 12], smooth_cov(dist - badge_r));
            if dist <= badge_r {
                let d_bar = sd_capsule(px, py, cx, cy - 1.35 * scale, cx, cy + 0.1 * scale, 0.42 * scale);
                let d_dot = ((px - cx).powi(2) + (py - (cy + 1.15 * scale)).powi(2)).sqrt() - 0.44 * scale;
                over_rgb(pixel, [255, 255, 255], smooth_cov(d_bar.min(d_dot)));
            }
        }
    }
}

pub fn image(look: Look) -> Image<'static> {
    let drawn = picture(look);
    let show_held_badge = look.held && !look.paused && !look.error;
    if !look.update && !look.error && !show_held_badge {
        return drawn;
    }
    let (width, height) = (drawn.width(), drawn.height());
    let expected = (width as usize).saturating_mul(height as usize).saturating_mul(4);
    if width == 0 || height == 0 || drawn.rgba().len() != expected {
        return drawn;
    }
    let mut rgba = drawn.rgba().to_vec();
    if look.error {
        draw_error_badge(&mut rgba, width, height);
    } else if show_held_badge {
        draw_held_badge(&mut rgba, width, height);
    }
    if look.update {
        draw_update_badge(&mut rgba, width, height);
    }
    Image::new_owned(rgba, width, height)
}

fn picture(look: Look) -> Image<'static> {
    if look.paused {
        return cached(&PAUSED_DECODED, PAUSED).as_image();
    }
    if look.held {
        return cached(&DIMMED_DECODED, DIMMED).as_image();
    }
    let Some(step) = look.step else { return cached(&LOGO_DECODED, LOGO).as_image() };
    if step == 0 {
        return cached(&DIMMED_DECODED, DIMMED).as_image();
    }
    if step >= 24 {
        return cached(&LOGO_DECODED, LOGO).as_image();
    }
    let logo = cached(&LOGO_DECODED, LOGO);
    let dimmed = cached(&DIMMED_DECODED, DIMMED);
    let (width, height) = (logo.width, logo.height);
    let expected = (width as usize).saturating_mul(height as usize).saturating_mul(4);
    if width == 0
        || height == 0
        || dimmed.width != width
        || dimmed.height != height
        || logo.rgba.len() != expected
        || dimmed.rgba.len() != expected
    {
        return logo.as_image();
    }
    let reached = f64::from(step) / 24.0;
    let target = reached * TAU;
    let (cos_t, sin_t) = (target.cos(), target.sin());
    let (half_w, half_h) = (f64::from(width) / 2.0, f64::from(height) / 2.0);
    const SUB: [f64; 4] = [-0.375, -0.125, 0.125, 0.375];

    let mut rgba = dimmed.rgba.clone();
    for (index, pixel) in rgba.chunks_exact_mut(4).enumerate() {
        let x = (index as u32 % width) as f64 + 0.5 - half_w;
        let y = (index as u32 / width) as f64 + 0.5 - half_h;
        let near_center = x * x + y * y < 4.0;
        let near_top_ray = y <= 1.5 && x.abs() < 1.5;
        let near_end_ray = (x * cos_t + y * sin_t).abs() < 1.5;
        let cov = if near_center || near_top_ray || near_end_ray {
            let mut hits = 0u32;
            for &dy in &SUB {
                for &dx in &SUB {
                    if ((x + dx).atan2(-(y + dy)) / TAU).rem_euclid(1.0) < reached {
                        hits += 1;
                    }
                }
            }
            f64::from(hits) / 16.0
        } else if (x.atan2(-y) / TAU).rem_euclid(1.0) < reached {
            1.0
        } else {
            0.0
        };
        if cov > 0.0 {
            let src = &logo.rgba[index * 4..index * 4 + 4];
            if cov >= 1.0 {
                pixel.copy_from_slice(src);
            } else {
                let blended = blend_rgba(pixel, src, cov);
                pixel.copy_from_slice(&blended);
            }
        }
    }
    Image::new_owned(rgba, width, height)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn draws_each_look() {
        let pixels = |look: Look| image(look).rgba().to_vec();
        let idle = pixels(Look::new(None, false));
        let none = pixels(Look::new(Some(0.0), false));
        let paused = pixels(Look::new(None, true));
        assert_eq!(logo().rgba(), idle.as_slice());
        assert_eq!(for_state(false, None, false).rgba(), idle.as_slice());
        assert_eq!(for_status(false, false, false, None, false).rgba(), idle.as_slice());
        assert_ne!(idle, none);
        assert_ne!(none, paused);
        assert_eq!(pixels(Look::new(Some(1.0), false)), idle);   // all the way round: the logo
        // Half way: the right half is the logo's, the left half still dimmed.
        let half = pixels(Look::new(Some(0.5), false));
        let width = image(Look::new(None, false)).width() as usize;
        let at = |rgba: &[u8], x: usize, y: usize| rgba[(y * width + x) * 4..(y * width + x) * 4 + 4].to_vec();
        assert_eq!(at(&half, width * 3 / 4, width / 4), at(&idle, width * 3 / 4, width / 4));
        assert_eq!(at(&half, width / 4, width * 3 / 4), at(&none, width / 4, width * 3 / 4));
        assert_eq!(Look::new(Some(0.5), false), Look::new(Some(0.51), false));
        // An update waiting: a red dot at the top right, the rest as it was.
        let dotted = pixels(Look::new(None, false).with_update(true));
        assert_eq!(at(&dotted, width * 15 / 18, width * 3 / 18), vec![255, 59, 48, 255]);
        assert_eq!(at(&dotted, width / 2, width / 2), at(&idle, width / 2, width / 2));
        // Anti-aliased update dot edge has intermediate alpha values (not only 0 and 255).
        let has_aa = dotted.chunks_exact(4).any(|px| px[0] == 255 && px[1] == 59 && px[2] == 48 && px[3] > 0 && px[3] < 255);
        assert!(has_aa, "expected anti-aliased edge pixels on update dot");
    }

    #[test]
    fn clamps_active_progress_and_distinguishes_all_status_visuals() {
        // Active indexing progress strictly between 0 and 1 clamps to 1..=23 (never looks idle at 0.99 or empty at 0.01).
        assert_eq!(Look::new(Some(0.0), false).step, Some(0));
        assert_eq!(Look::new(Some(0.01), false).step, Some(1));
        assert_eq!(Look::new(Some(0.98), false).step, Some(23));
        assert_eq!(Look::new(Some(0.99), false).step, Some(23));
        assert_eq!(Look::new(Some(1.0), false).step, Some(24));

        let idle = for_status(false, false, false, None, false).rgba().to_vec();
        let almost_done = for_status(false, false, false, Some(0.99), false).rgba().to_vec();
        let paused = for_status(true, false, false, None, false).rgba().to_vec();
        let held = for_status(false, true, false, None, false).rgba().to_vec();
        let error = for_status(false, false, true, None, false).rgba().to_vec();
        let update = for_status(false, false, false, None, true).rgba().to_vec();
        let error_and_update = for_status(false, false, true, None, true).rgba().to_vec();

        assert_ne!(almost_done, idle, "99% indexing must remain visually distinct from idle logo");
        assert_ne!(held, idle);
        assert_ne!(held, paused);
        assert_ne!(error, idle);
        assert_ne!(error, held);
        assert_ne!(error, update);
        assert_ne!(error_and_update, error);
        assert_ne!(error_and_update, update);
    }

    #[test]
    fn normalizes_paused_held_and_non_finite_progress() {
        assert_eq!(Look::new(Some(f64::NAN), false), Look::new(None, false));
        assert_eq!(Look::new(Some(f64::INFINITY), false), Look::new(None, false));
        assert_eq!(Look::new(Some(0.2), true), Look::new(Some(0.8), true));
        assert_eq!(Look::new(Some(0.5), true).step, None);
        assert_eq!(Look::status(false, true, false, Some(0.5), false).step, None);
    }
}
