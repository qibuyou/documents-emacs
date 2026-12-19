//! The software [`DocumentGpuHost`]: what Romacs's wgpu renderer does in
//! `renderer/documents.rs`, done in memory. A view is one RGB buffer; a draw
//! clears it to the background, places the page pictures and blends the tints
//! over them (in linear light, as an sRGB render target does).

use std::collections::{HashMap, HashSet};
use std::sync::OnceLock;

use crate::view::{DocumentDraw, DocumentGpuHost, PageKey};

/// The longest edge of a frame, in device pixels.
const MAX_FRAME: u32 = 8192;

struct Page {
    width: usize,
    height: usize,
    rgb: Vec<u8>,
}

#[derive(Default)]
struct Surface {
    width: usize,
    height: usize,
    rgb: Vec<u8>,
    pages: HashMap<PageKey, Page>,
}

/// Every view's frame.
#[derive(Default)]
pub struct Canvas {
    surfaces: HashMap<u32, Surface>,
    changed: HashSet<u32>,
}

impl Canvas {
    /// The views drawn since the last call.
    pub fn take_changed(&mut self) -> Vec<u32> {
        let mut changed: Vec<u32> = self.changed.drain().collect();
        changed.sort_unstable();
        changed
    }

    /// View `id`'s frame as a binary PPM (P6), which Emacs shows without any
    /// image library.
    #[must_use]
    pub fn ppm(&self, id: u32) -> Option<Vec<u8>> {
        let surface = self.surfaces.get(&id).filter(|s| !s.rgb.is_empty())?;
        let header = format!("P6\n{} {}\n255\n", surface.width, surface.height);
        let mut out = Vec::with_capacity(header.len() + surface.rgb.len());
        out.extend_from_slice(header.as_bytes());
        out.extend_from_slice(&surface.rgb);
        Some(out)
    }
}

impl Canvas {
    /// View `id`'s frame as it is: its width, its height and the packed RGB bytes.
    #[must_use]
    pub fn raw(&self, id: u32) -> Option<(usize, usize, &[u8])> {
        self.surfaces.get(&id).filter(|s| !s.rgb.is_empty()).map(|s| (s.width, s.height, s.rgb.as_slice()))
    }

    /// View `id`'s frame shrunk by FACTOR (a box average of FACTOR x FACTOR
    /// pixels) as a binary PPM: the picture Emacs decodes and draws while the
    /// view moves, FACTOR squared times cheaper.  Emacs shows it scaled back up.
    #[must_use]
    pub fn ppm_draft(&self, id: u32, factor: usize) -> Option<Vec<u8>> {
        if factor <= 1 {
            return self.ppm(id);
        }
        let surface = self.surfaces.get(&id).filter(|s| !s.rgb.is_empty())?;
        let (width, height) = ((surface.width / factor).max(1), (surface.height / factor).max(1));
        let header = format!("P6\n{width} {height}\n255\n");
        let mut out = Vec::with_capacity(header.len() + width * height * 3);
        out.extend_from_slice(header.as_bytes());
        let stride = surface.width * 3;
        let area = (factor * factor) as u32;
        let mut sums = vec![0_u32; width * 3];
        for y in 0..height {
            sums.fill(0);
            for dy in 0..factor {
                let row = &surface.rgb[(y * factor + dy) * stride..][..width * factor * 3];
                for (sum, block) in sums.chunks_exact_mut(3).zip(row.chunks_exact(factor * 3)) {
                    for pixel in block.chunks_exact(3) {
                        sum[0] += u32::from(pixel[0]);
                        sum[1] += u32::from(pixel[1]);
                        sum[2] += u32::from(pixel[2]);
                    }
                }
            }
            out.extend(sums.iter().map(|&v| u8::try_from((v + area / 2) / area).unwrap_or(u8::MAX)));
        }
        Some(out)
    }
}

/// A channel of 0..=1 as a byte.
#[expect(clippy::cast_possible_truncation, clippy::cast_sign_loss, reason = "clamped to 0..=255")]
fn byte(channel: f32) -> u8 {
    (channel * 255.0).round().clamp(0.0, 255.0) as u8
}

fn linear() -> &'static [f32; 256] {
    static TABLE: OnceLock<[f32; 256]> = OnceLock::new();
    TABLE.get_or_init(|| {
        std::array::from_fn(|v| {
            #[expect(clippy::cast_precision_loss, reason = "0..256")]
            let c = v as f32 / 255.0;
            if c <= 0.040_45 { c / 12.92 } else { ((c + 0.055) / 1.055).powf(2.4) }
        })
    })
}

fn srgb(linear: f32) -> u8 {
    let c = linear.clamp(0.0, 1.0);
    byte(if c <= 0.003_130_8 { c * 12.92 } else { 1.055 * c.powf(1.0 / 2.4) - 0.055 })
}

/// The pixels of 0..`limit` whose centres lie in `from`..`to`.
#[expect(
    clippy::cast_possible_truncation,
    clippy::cast_sign_loss,
    clippy::cast_precision_loss,
    reason = "clamped to 0..=limit, far below 2^24"
)]
fn span(from: f32, to: f32, limit: usize) -> std::ops::Range<usize> {
    let edge = |v: f32| (v - 0.5).ceil().clamp(0.0, limit as f32) as usize;
    let start = edge(from);
    start..edge(to).max(start)
}

/// Where each destination pixel of `span` samples a source `len` long shown
/// over `from`..`to`: the two source indices and the second's weight in 256ths.
#[expect(
    clippy::cast_possible_truncation,
    clippy::cast_sign_loss,
    clippy::cast_precision_loss,
    reason = "clamped to the source"
)]
fn samples(span: std::ops::Range<usize>, from: f32, to: f32, len: usize) -> Vec<(usize, usize, u32)> {
    let step = len as f32 / (to - from).max(f32::EPSILON);
    span.map(|d| {
        let at = ((d as f32 + 0.5 - from) * step - 0.5).clamp(0.0, (len - 1) as f32);
        let low = at as usize;
        (low, (low + 1).min(len - 1), ((at - low as f32) * 256.0) as u32)
    })
    .collect()
}

fn place(surface: &mut Surface, key: PageKey, rect: [f32; 4]) {
    let Some(page) = surface.pages.get(&key) else { return };
    let [x0, y0, x1, y1] = rect;
    let (xs, ys) = (span(x0, x1, surface.width), span(y0, y1, surface.height));
    if xs.is_empty() || ys.is_empty() {
        return;
    }
    let stride = surface.width * 3;
    #[expect(clippy::cast_precision_loss, reason = "pictures are at most 8192 pixels")]
    let exact = (x1 - x0 - page.width as f32).abs() < 1.0 && (y1 - y0 - page.height as f32).abs() < 1.0;
    if exact {
        // Pixel for pixel: the common case, a row at a time.
        #[expect(clippy::cast_possible_truncation, reason = "a view's offsets are small")]
        let (left, top) = (x0.round() as isize, y0.round() as isize);
        for y in ys {
            let Some(sy) = y.checked_add_signed(-top).filter(|&sy| sy < page.height) else { continue };
            let sx = xs.start.saturating_add_signed(-left);
            let n = xs.len().min(page.width.saturating_sub(sx));
            let (to, from) = (y * stride + xs.start * 3, (sy * page.width + sx) * 3);
            surface.rgb[to..to + n * 3].copy_from_slice(&page.rgb[from..from + n * 3]);
        }
        return;
    }
    // A picture at another width stands in: bilinear, as a sampler would.
    let across = samples(xs.clone(), x0, x1, page.width);
    let down = samples(ys.clone(), y0, y1, page.height);
    for (y, &(top, bottom, wy)) in ys.zip(&down) {
        let row = &mut surface.rgb[y * stride + xs.start * 3..y * stride + xs.end * 3];
        for (pixel, &(left, right, wx)) in row.chunks_exact_mut(3).zip(&across) {
            for (c, out) in pixel.iter_mut().enumerate() {
                let at = |x: usize, y: usize| u32::from(page.rgb[(y * page.width + x) * 3 + c]);
                let a = at(left, top) * (256 - wx) + at(right, top) * wx;
                let b = at(left, bottom) * (256 - wx) + at(right, bottom) * wx;
                *out = u8::try_from((a * (256 - wy) + b * wy) >> 16).unwrap_or(u8::MAX);
            }
        }
    }
}

fn tint(surface: &mut Surface, rect: [f32; 4], color: [f32; 4]) {
    let xs = span(rect[0], rect[2], surface.width);
    let ys = span(rect[1], rect[3], surface.height);
    let alpha = color[3].clamp(0.0, 1.0);
    let table = linear();
    // What each byte becomes under this tint, per channel.
    let blend: [[u8; 256]; 3] = std::array::from_fn(|c| {
        let over = table[usize::from(byte(color[c]))] * alpha;
        std::array::from_fn(|v| srgb(over + table[v] * (1.0 - alpha)))
    });
    let stride = surface.width * 3;
    for y in ys {
        for pixel in surface.rgb[y * stride + xs.start * 3..y * stride + xs.end * 3].chunks_exact_mut(3) {
            for (c, out) in pixel.iter_mut().enumerate() {
                *out = blend[c][usize::from(*out)];
            }
        }
    }
}

impl DocumentGpuHost for Canvas {
    #[expect(
        clippy::cast_possible_truncation,
        clippy::cast_sign_loss,
        clippy::cast_precision_loss,
        reason = "clamped to 1..=MAX_FRAME"
    )]
    fn document_target(&mut self, id: u32, logical: (u32, u32), scale: f32) -> Result<(u32, u32), String> {
        let px = |v: u32| (v as f32 * scale).round().clamp(1.0, MAX_FRAME as f32) as u32;
        let size = (px(logical.0), px(logical.1));
        let surface = self.surfaces.entry(id).or_default();
        surface.width = size.0 as usize;
        surface.height = size.1 as usize;
        surface.rgb.clear();
        surface.rgb.resize(surface.width * surface.height * 3, 0);
        Ok(size)
    }

    fn document_page_upload(&mut self, id: u32, key: PageKey, width: u32, height: u32, rgba: &[u8]) -> Result<(), String> {
        let surface = self.surfaces.get_mut(&id).ok_or_else(|| format!("document surface {id} has no target"))?;
        let (width, height) = (width as usize, height as usize);
        if width == 0 || height == 0 || width.checked_mul(height).and_then(|n| n.checked_mul(4)) != Some(rgba.len()) {
            return Err(format!("document page {width}x{height} has {} bytes, not RGBA8", rgba.len()));
        }
        let rgb = rgba.chunks_exact(4).flat_map(|p| [p[0], p[1], p[2]]).collect();
        surface.pages.insert(key, Page { width, height, rgb });
        Ok(())
    }

    fn document_page_drop(&mut self, id: u32, key: PageKey) {
        if let Some(surface) = self.surfaces.get_mut(&id) {
            surface.pages.remove(&key);
        }
    }

    fn document_draw(&mut self, id: u32, draw: &DocumentDraw) -> Result<(), String> {
        let surface = self.surfaces.get_mut(&id).ok_or_else(|| format!("document surface {id} has no target"))?;
        let background = draw.background.map(byte);
        for pixel in surface.rgb.chunks_exact_mut(3) {
            pixel.copy_from_slice(&background);
        }
        for placed in &draw.pages {
            place(surface, placed.key, placed.rect);
        }
        for t in &draw.tints {
            tint(surface, t.rect, t.color);
        }
        self.changed.insert(id);
        Ok(())
    }

    fn document_free(&mut self, id: u32) {
        self.surfaces.remove(&id);
        self.changed.remove(&id);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::view::{PlacedPage, Tint};

    const KEY: PageKey = PageKey { page: 1, width: 2, invert: false };

    fn frame(canvas: &Canvas) -> Vec<u8> {
        let ppm = canvas.ppm(1).unwrap();
        ppm[b"P6\n4 3\n255\n".len()..].to_vec()
    }

    fn canvas() -> Canvas {
        let mut canvas = Canvas::default();
        canvas.document_target(1, (4, 3), 1.0).unwrap();
        canvas.document_page_upload(1, KEY, 2, 2, &[10, 20, 30, 255].repeat(4)).unwrap();
        canvas
    }

    fn pixel(frame: &[u8], x: usize, y: usize) -> [u8; 3] {
        let at = (y * 4 + x) * 3;
        [frame[at], frame[at + 1], frame[at + 2]]
    }

    #[test]
    fn a_page_is_placed_over_the_background_and_clipped() {
        let mut canvas = canvas();
        let pages = vec![PlacedPage { key: KEY, rect: [3.0, -1.0, 5.0, 1.0] }];
        canvas.document_draw(1, &DocumentDraw { background: [1.0, 0.0, 0.0], pages, tints: Vec::new() }).unwrap();
        let frame = frame(&canvas);
        assert_eq!(pixel(&frame, 3, 0), [10, 20, 30]);
        assert_eq!(pixel(&frame, 2, 0), [255, 0, 0]);
        assert_eq!(pixel(&frame, 3, 1), [255, 0, 0]);
        assert_eq!(canvas.take_changed(), [1]);
        assert!(canvas.take_changed().is_empty());
    }

    #[test]
    fn a_draft_is_the_frame_averaged_down() {
        let mut canvas = canvas();
        let pages = vec![PlacedPage { key: KEY, rect: [0.0, 0.0, 4.0, 3.0] }];
        canvas.document_draw(1, &DocumentDraw { background: [0.0; 3], pages, tints: Vec::new() }).unwrap();
        let ppm = canvas.ppm_draft(1, 2).unwrap();
        let header = b"P6\n2 1\n255\n";
        assert!(ppm.starts_with(header));
        assert!(ppm[header.len()..].chunks_exact(3).all(|p| p == [10, 20, 30]));
        assert_eq!(canvas.ppm_draft(1, 1), canvas.ppm(1));
    }

    #[test]
    fn a_scaled_stand_in_covers_its_rect() {
        let mut canvas = canvas();
        let pages = vec![PlacedPage { key: KEY, rect: [0.0, 0.0, 4.0, 3.0] }];
        canvas.document_draw(1, &DocumentDraw { background: [0.0; 3], pages, tints: Vec::new() }).unwrap();
        assert!(frame(&canvas).chunks_exact(3).all(|p| p == [10, 20, 30]));
    }

    #[test]
    fn tints_blend_in_linear_light() {
        let mut canvas = canvas();
        let tints = vec![Tint { rect: [0.0, 0.0, 1.0, 1.0], color: [1.0, 1.0, 1.0, 0.5] }];
        canvas.document_draw(1, &DocumentDraw { background: [0.0; 3], pages: Vec::new(), tints }).unwrap();
        let frame = frame(&canvas);
        assert_eq!(pixel(&frame, 0, 0), [188, 188, 188]);
        assert_eq!(pixel(&frame, 1, 0), [0, 0, 0]);
    }
}

#[cfg(test)]
mod bench {
    use super::*;
    use crate::view::{PlacedPage, Tint};
    use std::time::Instant;

    #[test]
    #[ignore = "a timing, not a test: cargo test --release bench -- --ignored --nocapture"]
    fn frame_costs() {
        let mut canvas = Canvas::default();
        canvas.document_target(1, (1500, 846), 1.0).unwrap();
        let exact = PageKey { page: 1, width: 1400, invert: false };
        let near = PageKey { page: 2, width: 1000, invert: false };
        canvas.document_page_upload(1, exact, 1400, 1980, &vec![200; 1400 * 1980 * 4]).unwrap();
        canvas.document_page_upload(1, near, 1000, 1414, &vec![180; 1000 * 1414 * 4]).unwrap();
        let time = |name: &str, f: &mut dyn FnMut()| {
            let t = Instant::now();
            for _ in 0..20 { f(); }
            println!("{name:28} {:6.2} ms", t.elapsed().as_secs_f64() * 50.0);
        };
        let draw = |pages: Vec<PlacedPage>, tints: Vec<Tint>| DocumentDraw { background: [0.5; 3], pages, tints };
        let mut sharp = || {
            let d = draw(vec![PlacedPage { key: exact, rect: [50.3, -300.0, 1450.3, 1680.0] }], vec![]);
            canvas.document_draw(1, &d).unwrap();
        };
        time("compose, page 1:1 (fractional)", &mut sharp);
        let mut stand_in = || {
            let d = draw(vec![PlacedPage { key: near, rect: [50.0, -300.0, 1450.0, 1680.0] }], vec![]);
            canvas.document_draw(1, &d).unwrap();
        };
        time("compose, stand-in (bilinear)", &mut stand_in);
        let mut tinted = || {
            let d = draw(vec![PlacedPage { key: exact, rect: [50.0, -300.0, 1450.0, 1680.0] }],
                         vec![Tint { rect: [60.0, 100.0, 1400.0, 700.0], color: [1.0, 0.8, 0.2, 0.4] }]);
            canvas.document_draw(1, &d).unwrap();
        };
        time("compose, page + big tint", &mut tinted);
        time("ppm copy", &mut || { std::hint::black_box(canvas.ppm(1)); });
    }
}
