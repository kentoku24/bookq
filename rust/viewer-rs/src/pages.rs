//! What a page tells about itself: its size, where its margins are, which
//! side of the spread it was drawn for, and whether its drawing runs on into
//! the next page.
//!
//! The reader app turns these into spreads (`BookqCore/Spreads.swift`). The
//! server only measures: a correction made on the device has to take effect
//! at once and offline, so the decision is not made here.
//!
//! Everything is read off one 400px-wide grey copy of the page. `lean` is
//! positive when the page looks like the right-hand one of a right-to-left
//! spread (outer edge on the right), negative for the left-hand one.

use image::DynamicImage;
use serde::{Deserialize, Serialize};

const WIDTH: usize = 400;
/// Of the copy: enough for a strip of 75 screens.
const HEIGHT: usize = 40_000;
const EDGE: usize = 240;

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
pub struct Facts {
    pub w: u32,
    pub h: u32,
    /// Blank share of the page on each side: left, top, right, bottom.
    pub trim: [f32; 4],
    /// Right-hand page > 0, left-hand page < 0, no idea = 0.
    pub lean: f32,
    /// Evidence that this page and the one *after* it are one drawing.
    pub join: f32,
    /// Centres of the horizontal gutters between tiers of panels, top to
    /// bottom, as a share of the height.
    pub cuts: Vec<f32>,
}

/// Facts plus what is needed to compare a page with its neighbour.
pub struct Measured {
    pub facts: Facts,
    chroma: f32,
    /// Brightness profile down the inside of each side edge; `None` when the
    /// page is blank.
    left: Option<Vec<f32>>,
    right: Option<Vec<f32>>,
}

impl Measured {
    /// A page that could not be read; its size stays 0.
    pub fn unknown() -> Self {
        Self {
            facts: Facts::default(),
            chroma: 0.0,
            left: None,
            right: None,
        }
    }
}

struct Grey {
    w: usize,
    h: usize,
    px: Vec<f32>,
}

impl Grey {
    fn at(&self, x: usize, y: usize) -> f32 {
        self.px[y * self.w + x]
    }
    fn row(&self, y: usize) -> impl Iterator<Item = f32> + '_ {
        self.px[y * self.w..(y + 1) * self.w].iter().copied()
    }
    fn col(&self, x: usize) -> impl Iterator<Item = f32> + '_ {
        (0..self.h).map(move |y| self.at(x, y))
    }
}

/// Area-average down to `w` columns, keeping the aspect ratio unless that
/// takes more than [`HEIGHT`] rows: a hair-thin picture may be 65,535 high.
fn shrink(im: &DynamicImage, w: usize) -> Grey {
    let luma = match im {
        DynamicImage::ImageLuma8(b) => std::borrow::Cow::Borrowed(b),
        _ => std::borrow::Cow::Owned(im.to_luma8()),
    };
    let (sw, sh) = (luma.width() as usize, luma.height() as usize);
    let h = (sh * w / sw).clamp(1, HEIGHT);
    let raw = luma.as_raw();
    let span = |i: usize, n: usize, s: usize| {
        let a = i * s / n;
        (a, ((i + 1) * s).div_ceil(n).clamp(a + 1, s))
    };
    let mut px = Vec::with_capacity(w * h);
    let mut sums = vec![0u32; w];
    for y in 0..h {
        let (y0, y1) = span(y, h, sh);
        sums.fill(0);
        for sy in y0..y1 {
            let line = &raw[sy * sw..(sy + 1) * sw];
            for (x, sum) in sums.iter_mut().enumerate() {
                let (x0, x1) = span(x, w, sw);
                *sum += line[x0..x1].iter().map(|&v| v as u32).sum::<u32>();
            }
        }
        for (x, sum) in sums.iter().enumerate() {
            let (x0, x1) = span(x, w, sw);
            px.push(*sum as f32 / ((x1 - x0) * (y1 - y0)) as f32 / 255.0);
        }
    }
    Grey { w, h, px }
}

/// Linear-interpolated percentile (numpy's default).
fn percentile(values: &mut [f32], p: f32) -> f32 {
    if values.is_empty() {
        return 0.0;
    }
    values.sort_unstable_by(f32::total_cmp);
    let at = p / 100.0 * (values.len() - 1) as f32;
    let (lo, hi) = (at.floor() as usize, at.ceil() as usize);
    values[lo] + (values[hi] - values[lo]) * (at - lo as f32)
}

fn mean(values: impl Iterator<Item = f32>) -> f32 {
    let (mut sum, mut n) = (0.0, 0usize);
    for v in values {
        sum += v;
        n += 1;
    }
    if n == 0 {
        0.0
    } else {
        sum / n as f32
    }
}

/// How much colour the page has: grey and yellowed pages stay near zero.
fn chroma(im: &DynamicImage) -> f32 {
    if matches!(
        im,
        DynamicImage::ImageLuma8(_) | DynamicImage::ImageLuma16(_)
    ) {
        return 0.0;
    }
    let small = im.thumbnail_exact(60, 85).to_rgb8();
    let mut spread: Vec<f32> = small
        .pixels()
        .map(|p| {
            let (lo, hi) = (p.0.iter().min(), p.0.iter().max());
            (*hi.unwrap_or(&0) as f32 - *lo.unwrap_or(&0) as f32) / 255.0
        })
        .collect();
    percentile(&mut spread, 70.0)
}

pub fn measure(im: &DynamicImage) -> Measured {
    let (iw, ih) = (im.width().max(1), im.height().max(1));
    let g = shrink(im, WIDTH);
    let (w, h) = (g.w, g.h);
    let chroma = chroma(im);

    // A scan bed or a black letterbox: whole lines of one tone at the edge.
    let mut rim: Vec<f32> = g
        .row(0)
        .chain(g.row(h - 1))
        .chain(g.col(0))
        .chain(g.col(w - 1))
        .collect();
    let tone = percentile(&mut rim, 50.0);
    let plain = |line: &mut dyn Iterator<Item = f32>| {
        mean(line.map(|v| f32::from((v - tone).abs() > 0.06))) <= 0.01
    };
    let l = (0..w).take_while(|&x| plain(&mut g.col(x))).count();
    let r = (0..w).rev().take_while(|&x| plain(&mut g.col(x))).count();
    let t = (0..h).take_while(|&y| plain(&mut g.row(y))).count();
    let b = (0..h).rev().take_while(|&y| plain(&mut g.row(y))).count();
    // Blank from edge to edge, or but for a thread the rows make nothing of.
    if l + r >= w || t + b >= h {
        return Measured {
            facts: Facts {
                w: iw,
                h: ih,
                ..Facts::default()
            },
            chroma,
            left: None,
            right: None,
        };
    }

    let paper = percentile(&mut g.px.clone(), 92.0);
    let ink = |x: usize, y: usize| g.at(x, y) < paper - 0.18;
    let band = (w as f32 * 0.012).round().max(2.0) as usize;
    let covered =
        |xs: std::ops::Range<usize>| mean((0..h).map(|y| f32::from(xs.clone().any(|x| ink(x, y)))));
    let (bleed_l, bleed_r) = (covered(0..band), covered(w - band..w));
    let inked = |x: usize| mean((0..h).map(|y| f32::from(ink(x, y)))) > 0.004;
    let ml = (0..w).position(inked).unwrap_or(0) as f32 / w as f32;
    let mr = (0..w).rev().position(inked).unwrap_or(0) as f32 / w as f32;

    let mut lean = 0.0f32;
    // A panel that runs off one side only is cut at the outer edge.
    if bleed_r > 0.03 && bleed_l < 0.01 && ml > 0.02 {
        lean += 1.0;
    }
    if bleed_l > 0.03 && bleed_r < 0.01 && mr > 0.02 {
        lean -= 1.0;
    }
    lean += ((ml - mr) * 20.0).clamp(-0.5, 0.5);
    // A folio: one small mark standing alone in an outer bottom corner.
    let y0 = (h as f32 * 0.93).round() as usize;
    let (mut fx, mut fy) = ((w, 0), (h, 0));
    for y in y0..h {
        for x in band..w - band {
            if ink(x, y) {
                fx = (fx.0.min(x), fx.1.max(x));
                fy = (fy.0.min(y), fy.1.max(y));
            }
        }
    }
    if fx.0 <= fx.1
        && ((fx.1 - fx.0) as f32) < w as f32 * 0.08
        && ((fy.1 - fy.0) as f32) < h as f32 * 0.03
    {
        let cx = (fx.0 + fx.1) as f32 / 2.0 / w as f32;
        if cx > 0.65 {
            lean += 0.8;
        } else if cx < 0.35 {
            lean -= 0.8;
        }
    }
    // The shadow a flat-bed scan leaves toward the spine.
    let columns: Vec<f32> = (0..w)
        .map(|x| percentile(&mut g.col(x).collect::<Vec<_>>(), 90.0))
        .collect();
    let near = (w as f32 * 0.03).round() as usize;
    let base = percentile(&mut columns.clone(), 50.0);
    if ((l + r) as f32) < w as f32 * 0.3 && l + r + 2 * (near + 2) < w {
        let dl = base - mean(columns[l + 2..l + 2 + near].iter().copied());
        let dr = base - mean(columns[w - r - 2 - near..w - r - 2].iter().copied());
        if dl.max(dr) > 0.05 {
            lean += ((dl - dr) * 8.0).clamp(-0.8, 0.8);
        }
    }
    // A few words on an empty page say little about its margins.
    let full = ((1.0 - ml - mr) / 0.7).clamp(0.0, 1.0);
    let lean = lean.clamp(-1.6, 1.6) * full * full;

    let strip = (w as f32 * 0.01).round().max(2.0) as usize;
    let (top, bottom) = (t, (h - b).max(t + 1));
    let profile = |x0: usize| {
        let x0 = x0.min(w - strip);
        let line: Vec<f32> = (top..bottom)
            .map(|y| mean((x0..x0 + strip).map(|x| g.at(x, y))))
            .collect();
        smooth(&resample(&line, EDGE))
    };
    let left = profile(if l > 0 { l + 1 } else { 0 });
    let right = profile(if r > 0 {
        (w - r).saturating_sub(strip + 1)
    } else {
        w - strip
    });

    Measured {
        facts: Facts {
            w: iw,
            h: ih,
            trim: blank_sides(&g, tone, paper),
            lean: round(lean),
            join: 0.0,
            cuts: cuts(&g, paper, l, w - r, t, h - b),
        },
        chroma,
        left: Some(left),
        right: Some(right),
    }
}

fn round(v: f32) -> f32 {
    (v * 1000.0).round() / 1000.0
}

fn resample(line: &[f32], n: usize) -> Vec<f32> {
    (0..n)
        .map(|i| {
            let at = i as f32 / (n - 1) as f32 * (line.len() - 1) as f32;
            let (lo, hi) = (at.floor() as usize, at.ceil() as usize);
            line[lo] + (line[hi] - line[lo]) * (at - lo as f32)
        })
        .collect()
}

fn smooth(v: &[f32]) -> Vec<f32> {
    let n = v.len() as isize;
    (0..n)
        .map(|i| {
            (-2..=2)
                .map(|d| v[(i + d).clamp(0, n - 1) as usize])
                .sum::<f32>()
                / 5.0
        })
        .collect()
}

/// Share of the page that can be cut away on each side without touching
/// anything drawn: bed, letterbox and paper all count as blank.
fn blank_sides(g: &Grey, tone: f32, paper: f32) -> [f32; 4] {
    let blank = |line: &mut dyn Iterator<Item = f32>| {
        mean(line.map(|v| f32::from((v - tone).abs() > 0.08 && (v - paper).abs() > 0.08))) <= 0.004
    };
    let (w, h) = (g.w, g.h);
    let l = (0..w).take_while(|&x| blank(&mut g.col(x))).count();
    let r = (0..w - l)
        .take_while(|&x| blank(&mut g.col(w - 1 - x)))
        .count();
    let t = (0..h).take_while(|&y| blank(&mut g.row(y))).count();
    let b = (0..h - t)
        .take_while(|&y| blank(&mut g.row(h - 1 - y)))
        .count();
    [
        round(l as f32 / w as f32),
        round(t as f32 / h as f32),
        round(r as f32 / w as f32),
        round(b as f32 / h as f32),
    ]
}

/// Made to be scrolled, not turned: a screen shows only a piece of it at a
/// readable size. (`Page.isStrip` in the app.)
pub fn is_strip(w: u32, h: u32) -> bool {
    w as f32 <= h as f32 * 0.4
}

/// Rows of bare paper crossing the whole page between tiers of panels.
fn cuts(g: &Grey, paper: f32, x0: usize, x1: usize, y0: usize, y1: usize) -> Vec<f32> {
    // A long strip has no page to speak of: the bare rows between its panels
    // are of any tone, and what counts as a gap goes by the width.
    let strip = is_strip(g.w as u32, g.h as u32);
    let bare = |y: usize| {
        let row = (x0..x1).map(|x| g.at(x, y));
        if strip {
            let tone = mean(row.clone());
            mean(row.map(|v| f32::from((v - tone).abs() > 0.06))) < 0.012
        } else {
            mean(row.map(|v| f32::from(v < paper - 0.12))) < 0.012
        }
    };
    let least = if strip {
        (g.w as f32 * 0.02).round().max(2.0) as usize
    } else {
        (g.h as f32 * 0.004).round().max(2.0) as usize
    };
    let mut out = Vec::new();
    let mut seen_ink = false;
    let mut y = y0;
    while y < y1 {
        if !bare(y) {
            seen_ink = true;
            y += 1;
            continue;
        }
        let from = y;
        while y < y1 && bare(y) {
            y += 1;
        }
        // Not the margins above the first and below the last panel.
        if seen_ink && y < y1 && y - from >= least {
            let at = (from + y) as f32 / 2.0 / g.h as f32;
            out.push(if strip { at } else { round(at) });
        }
    }
    out
}

fn deviation(v: &[f32]) -> f32 {
    let m = mean(v.iter().copied());
    mean(v.iter().map(|x| (x - m) * (x - m))).sqrt()
}

fn correlation(a: &[f32], b: &[f32]) -> f32 {
    let (ma, mb) = (mean(a.iter().copied()), mean(b.iter().copied()));
    let (mut ab, mut aa, mut bb) = (0.0, 0.0, 0.0);
    for (x, y) in a.iter().zip(b) {
        ab += (x - ma) * (y - mb);
        aa += (x - ma) * (x - ma);
        bb += (y - mb) * (y - mb);
    }
    if aa * bb <= 0.0 {
        0.0
    } else {
        ab / (aa * bb).sqrt()
    }
}

/// Is `after`, set to the left of `page`, the other half of one drawing?
pub fn join(page: &Measured, after: &Measured) -> f32 {
    let (Some(u), Some(v)) = (&page.left, &after.right) else {
        return 0.0;
    };
    if (page.chroma - after.chroma).abs() > 0.12 {
        return -1.0;
    }
    let (su, sv) = (deviation(u), deviation(v));
    if su < 0.05 || sv < 0.05 {
        // One side runs into the seam and the other stops short of it.
        return if su.max(sv) > 0.15 { -0.3 } else { 0.0 };
    }
    // Scans of the two halves rarely line up to the pixel.
    let best = (0..=10usize)
        .map(|d| correlation(&u[d..d + EDGE - 10], &v[5..EDGE - 5]))
        .fold(-1.0, f32::max);
    round(((best - 0.45) * 5.0).clamp(-0.5, 2.5) * (su.min(sv) / 0.12).min(1.0))
}

#[cfg(test)]
mod tests {
    use super::*;
    use image::{GrayImage, Luma};

    fn page(draw: impl Fn(u32, u32) -> bool) -> DynamicImage {
        DynamicImage::ImageLuma8(GrayImage::from_fn(600, 900, |x, y| {
            Luma([if draw(x, y) { 20 } else { 250 }])
        }))
    }

    fn panels(x0: u32, x1: u32) -> impl Fn(u32, u32) -> bool {
        move |x, y| {
            let row = [(60, 300), (330, 560), (590, 840)]
                .iter()
                .any(|&(a, b)| (a..b).contains(&y));
            row && (x0..x1).contains(&x) && (x / 7 + y / 9) % 2 == 0
        }
    }

    #[test]
    fn a_panel_cut_at_one_side_tells_which_hand_the_page_is_for() {
        let right = measure(&page(panels(50, 600))).facts;
        let left = measure(&page(panels(0, 550))).facts;
        let centred = measure(&page(panels(50, 550))).facts;
        assert!(right.lean > 0.8, "{}", right.lean);
        assert!(left.lean < -0.8, "{}", left.lean);
        assert!(centred.lean.abs() < 0.2, "{}", centred.lean);
    }

    #[test]
    fn a_thread_down_an_empty_page_is_nothing_to_measure() {
        // Dust on the scanner: each row is as good as blank, no column is.
        for width in [3, 6] {
            let im = GrayImage::from_fn(800, 1200, |x, _| {
                Luma([if (400..400 + width).contains(&x) {
                    20
                } else {
                    250
                }])
            });
            let m = measure(&DynamicImage::ImageLuma8(im));
            assert_eq!((m.facts.w, m.facts.h), (800, 1200));
            assert_eq!(m.facts.lean, 0.0);
        }
    }

    #[test]
    fn a_hair_thin_picture_does_not_fill_the_memory() {
        let im = DynamicImage::ImageLuma8(GrayImage::new(1, 65_535));
        assert_eq!(shrink(&im, WIDTH).px.len(), WIDTH * HEIGHT);
        let f = measure(&im).facts;
        assert_eq!((f.w, f.h), (1, 65_535));
    }

    #[test]
    fn margins_and_tiers_are_found() {
        let f = measure(&page(panels(60, 540))).facts;
        assert_eq!((f.w, f.h), (600, 900));
        for (got, want) in f.trim.iter().zip([0.1, 60.0 / 900.0, 0.1, 60.0 / 900.0]) {
            assert!((got - want).abs() < 0.01, "{:?}", f.trim);
        }
        assert_eq!(f.cuts.len(), 2, "{:?}", f.cuts);
        assert!((f.cuts[0] - 315.0 / 900.0).abs() < 0.01);
        // Drawn to the edge: nothing to cut.
        let bleed = measure(&page(|x, y| (x / 11 + y / 13) % 2 == 0)).facts;
        assert_eq!(bleed.trim, [0.0; 4]);
    }

    #[test]
    fn a_long_strip_is_cut_between_its_panels() {
        // Forty panels, a narrow gap after each, white and black in turn.
        let strip = DynamicImage::ImageLuma8(GrayImage::from_fn(400, 24_000, |x, y| {
            let gap = y % 600 >= 570;
            let ink = (x / 7 + y / 9) % 2 == 0;
            Luma([if gap {
                if y / 600 % 2 == 0 {
                    250
                } else {
                    5
                }
            } else if ink {
                20
            } else {
                235
            }])
        }));
        let f = measure(&strip).facts;
        assert_eq!(f.cuts.len(), 39, "{:?}", f.cuts);
        for (i, c) in f.cuts.iter().enumerate() {
            let want = (i as f32 * 600.0 + 585.0) / 24_000.0;
            assert!((c - want).abs() * 24_000.0 < 2.0, "{c} {want}");
        }
    }

    #[test]
    fn two_halves_of_one_drawing_join() {
        // One 1200px drawing cut down the middle; right half is read first.
        let wide =
            |x: u32, y: u32| ((x as f32 / 90.0).sin() * 120.0 + y as f32) as i32 / 47 % 2 == 0;
        let right = measure(&page(|x, y| wide(x + 600, y)));
        let left = measure(&page(|x, y| wide(x, y)));
        let other = measure(&page(|x, y| (y * y / 9000 + x / 200) % 2 == 0));
        assert!(join(&right, &left) > 1.0, "{}", join(&right, &left));
        assert!(join(&right, &other) < 0.5, "{}", join(&right, &other));
    }

    #[test]
    fn blank_and_tiny_pages_do_not_panic() {
        for im in [
            DynamicImage::new_luma8(1, 1),
            DynamicImage::new_rgb8(3, 900),
            DynamicImage::new_rgb8(900, 3),
        ] {
            let m = measure(&im);
            assert_eq!(m.facts.lean, 0.0);
            assert_eq!(join(&m, &m), 0.0);
        }
        let speck = measure(&page(|x, y| x == 300 && y == 400));
        assert_eq!(speck.facts.lean, 0.0);
    }
}
