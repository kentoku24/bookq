//! Page pixel sizes for `/api/v1/images` (`sizes[]`) — header reads only.
//!
//! Native readers size every spread from its pages' aspect ratios. Without
//! this they guess the ratio of a page they have not fetched yet and lay the
//! spread out again once its image arrives, which can shift the neighbours.
//! The server reads just enough of each file to find its pixel size and
//! never decodes pixels:
//!
//! | format | where the size lives | orientation |
//! |---|---|---|
//! | JPEG | SOF*n* frame header | the *last* `Exif` APP1 before SOS |
//! | PNG  | IHDR (always the first chunk) | an `eXIf` chunk before the first IDAT |
//! | GIF  | logical screen descriptor | — |
//! | BMP  | DIB header (core and info variants, top-down rows) | — |
//! | WebP | `VP8 ` / `VP8L` / `VP8X` first chunk | the first `EXIF` chunk of a `VP8X` file |
//! | AVIF | `meta` → `iprp` → `ispe` of the primary item (`pitm` + `ipma`) | see below |
//!
//! A size is the size of the picture `/view` serves: `thumbs::load_oriented`
//! decodes with the `image` crate and applies `ImageDecoder::orientation()`,
//! which reads EXIF from exactly the places in the table above (zune-jpeg,
//! the png crate's pre-IDAT chunks, image-webp's chunk map). Orientation
//! 5–8 swaps w and h; the EXIF payload must start with the TIFF header, as
//! `Orientation::from_exif_chunk` requires. The `dims_match_view_decoder`
//! test pins this against `load_oriented` itself. Native readers decode
//! `/view`, so this is the size they will see.
//!
//! AVIF with a quarter-turn `irot` is `null`: `/view` ignores `irot` (the
//! `image` crate's AVIF decoder reports no orientation) while browsers
//! rotate the raw file, so there is no single displayed size to promise.
//! SVG has no pixel size and is always `null`, as is any file whose header
//! does not parse or whose orientation could not be found within the walk
//! bounds below.
//!
//! Cost bound (the listing must not get slower on a cold folder): a folder
//! measured before is one map lookup, keyed on the directory mtime like the
//! name memo in serve.rs. A cold folder starts a background job of
//! [`WORKERS`] threads and the request waits at most [`LISTING_BUDGET`] for
//! it. Pages not measured by then are `null`; the job keeps going and fills
//! the memo, so the next listing of that folder is complete. At most
//! [`MAX_JOBS`] folders are measured at once; beyond that a cold listing
//! simply carries no sizes.

use std::{
    collections::hash_map::DefaultHasher,
    collections::{HashMap, VecDeque},
    fs::File,
    hash::{Hash, Hasher},
    io::{self, BufReader, Read, Seek, SeekFrom},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicUsize, Ordering},
        Arc, Condvar, LazyLock, Mutex, MutexGuard,
    },
    time::{Duration, Instant},
};

/// Displayed pixel size of one page. Both sides are always ≥ 1.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Dims {
    pub w: u32,
    pub h: u32,
}

impl Dims {
    fn new(w: u32, h: u32) -> Option<Self> {
        (w > 0 && h > 0).then_some(Self { w, h })
    }

    fn swapped(self) -> Self {
        Self {
            w: self.h,
            h: self.w,
        }
    }
}

/// Sizes aligned index-for-index with a listing's `images`.
pub type Sizes = Vec<Option<Dims>>;

// ── header readers ───────────────────────────────────────────────────────────

/// Bytes sniffed up front: enough for the PNG, GIF, BMP and WebP sizes.
const HEAD_LEN: usize = 32;
/// JPEG segments walked looking for the frame header and the end of the
/// header section (SOS).
const MAX_JPEG_SEGMENTS: usize = 256;
/// PNG chunks walked looking for `eXIf` before the first IDAT.
const MAX_PNG_CHUNKS: usize = 64;
/// WebP chunks walked looking for `EXIF` (it usually follows the image
/// data; animated files carry one `ANMF` chunk per frame before it).
const MAX_WEBP_CHUNKS: usize = 1024;
/// Largest PNG `eXIf` / WebP `EXIF` payload read; a bigger one leaves the
/// orientation, and so the size, unknown. (A JPEG APP1 is ≤ 64 KiB.)
const EXIF_READ_CAP: u64 = 1 << 20;
/// Top-level ISOBMFF boxes walked looking for `meta`.
const MAX_TOP_BOXES: usize = 32;
/// Largest `meta` box read into memory (real ones are a few hundred bytes).
const META_READ_CAP: u64 = 1 << 20;

/// Displayed size of the image at `path`, from its header only.
pub fn read_dims(path: &Path) -> Option<Dims> {
    let f = File::open(path).ok()?;
    dims_from(&mut BufReader::with_capacity(8 * 1024, f))
}

/// Sniff the format from magic bytes (never the extension) and read its size.
pub fn dims_from<R: Read + Seek>(r: &mut BufReader<R>) -> Option<Dims> {
    let mut buf = [0u8; HEAD_LEN];
    let n = read_full(r, &mut buf)?;
    let head = &buf[..n];
    if head.starts_with(&[0xFF, 0xD8]) {
        jpeg(r)
    } else if head.starts_with(b"\x89PNG\r\n\x1a\n") {
        png(r, head)
    } else if head.starts_with(b"GIF87a") || head.starts_with(b"GIF89a") {
        Dims::new(le16(head, 6)?.into(), le16(head, 8)?.into())
    } else if head.starts_with(b"BM") {
        bmp(head)
    } else if head.starts_with(b"RIFF") && head.get(8..12) == Some(&b"WEBP"[..]) {
        webp(r, head)
    } else if head.get(4..8) == Some(&b"ftyp"[..]) {
        isobmff(r)
    } else {
        None
    }
}

/// `d` as displayed under EXIF `orientation` (5–8 are quarter turns).
fn oriented(d: Dims, orientation: Option<u16>) -> Option<Dims> {
    Some(if orientation.is_some_and(|o| (5..=8).contains(&o)) {
        d.swapped()
    } else {
        d
    })
}

fn png<R: Read + Seek>(r: &mut BufReader<R>, head: &[u8]) -> Option<Dims> {
    if head.get(12..16)? != b"IHDR" {
        return None;
    }
    let d = Dims::new(be32(head, 16)?, be32(head, 20)?)?;
    // The png crate reads the chunks up to the first IDAT before decoding;
    // an eXIf among them is the orientation `/view` applies.
    let after_ihdr = 8 + 8 + u64::from(be32(head, 8)?) + 4;
    r.seek(SeekFrom::Start(after_ihdr)).ok()?;
    for _ in 0..MAX_PNG_CHUNKS {
        let mut hdr = [0u8; 8];
        r.read_exact(&mut hdr).ok()?;
        let len = be32(&hdr, 0)?;
        match &hdr[4..8] {
            b"IDAT" => return Some(d),
            b"eXIf" => return oriented(d, read_exif(r, len.into())?),
            _ => r.seek_relative(i64::from(len) + 4).ok()?, // data + CRC
        }
    }
    None
}

/// Orientation of an `len`-byte EXIF payload at the reader's position
/// (`Some(None)` = readable but no usable orientation tag).
fn read_exif<R: Read>(r: &mut R, len: u64) -> Option<Option<u16>> {
    if len > EXIF_READ_CAP {
        return None;
    }
    let mut exif = vec![0u8; usize::try_from(len).ok()?];
    r.read_exact(&mut exif).ok()?;
    Some(exif_orientation(&exif))
}

fn bmp(head: &[u8]) -> Option<Dims> {
    match le32(head, 14)? {
        // BITMAPCOREHEADER: 16-bit unsigned sides.
        12 => Dims::new(le16(head, 18)?.into(), le16(head, 20)?.into()),
        // Every later DIB header: 32-bit signed, negative height = top-down.
        _ => {
            let w = le32(head, 18)? as i32;
            let h = le32(head, 22)? as i32;
            Dims::new(u32::try_from(w).ok()?, h.unsigned_abs())
        }
    }
}

fn webp<R: Read + Seek>(r: &mut BufReader<R>, head: &[u8]) -> Option<Dims> {
    match head.get(12..16)? {
        // Lossy: 3-byte frame tag, start code, then 14-bit sides (the top
        // two bits are an upscale hint, not part of the size).
        b"VP8 " => {
            if head.get(23..26)? != [0x9D, 0x01, 0x2A] {
                return None;
            }
            Dims::new(
                (le16(head, 26)? & 0x3FFF).into(),
                (le16(head, 28)? & 0x3FFF).into(),
            )
        }
        // Lossless: signature byte, then (w-1, h-1) as two 14-bit fields.
        b"VP8L" => {
            if *head.get(20)? != 0x2F {
                return None;
            }
            let bits = le32(head, 21)?;
            Dims::new((bits & 0x3FFF) + 1, ((bits >> 14) & 0x3FFF) + 1)
        }
        // Extended: flags + reserved, then 24-bit (w-1, h-1) canvas. Only
        // this form carries metadata chunks, so only it can be rotated.
        b"VP8X" => {
            let d = Dims::new(le24(head, 24)? + 1, le24(head, 27)? + 1)?;
            oriented(d, webp_exif_orientation(r)?)
        }
        _ => None,
    }
}

/// image-webp's extended-format chunk map keeps the *first* `EXIF` chunk
/// anywhere in the file (it usually follows the image data). `Some(None)`
/// = the walk reached the end without one.
fn webp_exif_orientation<R: Read + Seek>(r: &mut BufReader<R>) -> Option<Option<u16>> {
    r.seek(SeekFrom::Start(12)).ok()?;
    for _ in 0..MAX_WEBP_CHUNKS {
        let mut hdr = [0u8; 8];
        if read_full(r, &mut hdr)? < hdr.len() {
            return Some(None); // end of file: no EXIF chunk
        }
        let size = u64::from(le32(&hdr, 4)?);
        if &hdr[..4] == b"EXIF" {
            return read_exif(r, size);
        }
        // Chunk payloads are padded to an even length.
        r.seek_relative(i64::try_from(size + (size & 1)).ok()?)
            .ok()?;
    }
    None
}

fn jpeg<R: Read + Seek>(r: &mut BufReader<R>) -> Option<Dims> {
    r.seek(SeekFrom::Start(2)).ok()?;
    let mut frame = None;
    // zune-jpeg reads every marker up to SOS and keeps the *last* `Exif`
    // APP1, so one after the frame header counts, and a later one without
    // an orientation tag cancels an earlier rotation.
    let mut orientation = None;
    for _ in 0..MAX_JPEG_SEGMENTS {
        let Some(marker) = next_marker(r) else {
            return oriented(frame?, orientation); // truncated / garbage
        };
        match marker {
            0x01 | 0xD0..=0xD8 => continue, // TEM, RSTn, SOI: no length
            0xD9 | 0xDA => return oriented(frame?, orientation), // EOI / SOS
            _ => {}
        }
        let mut len = [0u8; 2];
        r.read_exact(&mut len).ok()?;
        let body = usize::from(u16::from_be_bytes(len).checked_sub(2)?);
        // SOF0..SOF15 except DHT (C4), JPG (C8) and DAC (CC).
        let is_sof = (0xC0..=0xCF).contains(&marker) && !matches!(marker, 0xC4 | 0xC8 | 0xCC);
        if is_sof && frame.is_none() {
            let mut sof = [0u8; 5]; // precision, height, width
            r.read_exact(&mut sof).ok()?;
            frame = Some(Dims::new(be16(&sof, 3)?.into(), be16(&sof, 1)?.into())?);
            r.seek_relative(i64::try_from(body.checked_sub(sof.len())?).ok()?)
                .ok()?;
        } else if marker == 0xE1 && body > 6 {
            let mut app1 = vec![0u8; body];
            r.read_exact(&mut app1).ok()?;
            if let Some(tiff) = app1.strip_prefix(b"Exif\0\0") {
                orientation = exif_orientation(tiff);
            }
        } else {
            r.seek_relative(i64::try_from(body).ok()?).ok()?;
        }
    }
    None // header section never ended within the bound: orientation unknown
}

/// Next marker code: `0xFF`, any fill `0xFF`s, then the code byte.
fn next_marker<R: Read>(r: &mut R) -> Option<u8> {
    if read_u8(r)? != 0xFF {
        return None;
    }
    let mut marker = read_u8(r)?;
    while marker == 0xFF {
        marker = read_u8(r)?;
    }
    Some(marker)
}

/// Orientation tag (0x0112) of IFD0 in a raw EXIF payload that starts with
/// the TIFF header, or `None` when absent/unreadable. Same acceptance as
/// the `image` crate's `Orientation::from_exif_chunk`: type SHORT, count 1.
fn exif_orientation(tiff: &[u8]) -> Option<u16> {
    let little = match tiff.get(0..4)? {
        b"II*\0" => true,
        b"MM\0*" => false,
        _ => return None,
    };
    let u16_at = |at: usize| {
        if little {
            le16(tiff, at)
        } else {
            be16(tiff, at)
        }
    };
    let u32_at = |at: usize| {
        if little {
            le32(tiff, at)
        } else {
            be32(tiff, at)
        }
    };
    let ifd = usize::try_from(u32_at(4)?).ok()?;
    let count = usize::from(u16_at(ifd)?);
    (0..count).find_map(|i| {
        let entry = ifd + 2 + i * 12;
        // SHORT (type 3), count 1: the value is left-justified in the field.
        if u16_at(entry)? == 0x0112 && u16_at(entry + 2)? == 3 && u32_at(entry + 4)? == 1 {
            u16_at(entry + 8)
        } else {
            None
        }
    })
}

/// AVIF (any ISOBMFF image): find the top-level `meta` box and read it.
fn isobmff<R: Read + Seek>(r: &mut BufReader<R>) -> Option<Dims> {
    r.seek(SeekFrom::Start(0)).ok()?;
    for _ in 0..MAX_TOP_BOXES {
        let mut hdr = [0u8; 8];
        r.read_exact(&mut hdr).ok()?;
        let mut size = u64::from(be32(&hdr, 0)?);
        let mut hlen = 8u64;
        if size == 1 {
            let mut large = [0u8; 8];
            r.read_exact(&mut large).ok()?;
            size = u64::from_be_bytes(large);
            hlen = 16;
        }
        if &hdr[4..8] == b"meta" {
            // size 0 = "to the end of the file".
            let len = if size == 0 {
                META_READ_CAP
            } else {
                size.checked_sub(hlen)?
            };
            if len > META_READ_CAP {
                return None;
            }
            let mut meta = Vec::new();
            r.by_ref().take(len).read_to_end(&mut meta).ok()?;
            return meta_dims(&meta);
        }
        if size == 0 {
            return None; // last box, and it was not `meta`
        }
        r.seek_relative(i64::try_from(size.checked_sub(hlen)?).ok()?)
            .ok()?;
    }
    None
}

/// Size of the primary item from a `meta` box body (FullBox: 4 bytes of
/// version/flags, then children). Falls back to the first `ispe` when the
/// primary item's property associations cannot be resolved.
fn meta_dims(meta: &[u8]) -> Option<Dims> {
    let mut primary = None;
    let mut props: Vec<(&[u8], &[u8])> = Vec::new();
    let mut assoc: Vec<(u32, Vec<usize>)> = Vec::new();
    for (ty, body) in boxes(meta.get(4..)?) {
        match ty {
            b"pitm" => primary = pitm(body),
            b"iprp" => {
                for (ty, body) in boxes(body) {
                    match ty {
                        b"ipco" => props = boxes(body),
                        b"ipma" => assoc.extend(ipma(body).unwrap_or_default()),
                        _ => {}
                    }
                }
            }
            _ => {}
        }
    }
    let primary_props = primary
        .and_then(|id| assoc.iter().find(|(item, _)| *item == id))
        .map(|(_, indices)| indices.as_slice());
    // ispe is a FullBox: version/flags, then width and height.
    let ispe = find_prop(&props, primary_props, b"ispe")?;
    let d = Dims::new(be32(ispe, 4)?, be32(ispe, 8)?)?;
    // irot: low two bits = anticlockwise quarter turns. `/view` decodes
    // AVIF without applying it but browsers rotate the raw file, so a
    // quarter turn has no single displayed size: report none.
    let quarter_turns = find_prop(&props, primary_props, b"irot")
        .and_then(|b| b.first())
        .map_or(0, |a| a & 3);
    (quarter_turns % 2 == 0).then_some(d)
}

/// Body of the first `want` property associated with the primary item
/// (ipma indices are 1-based into ipco's children), or of the first `want`
/// in ipco when there are no associations to go by.
fn find_prop<'a>(
    props: &[(&'a [u8], &'a [u8])],
    indices: Option<&[usize]>,
    want: &[u8],
) -> Option<&'a [u8]> {
    match indices {
        Some(indices) => indices
            .iter()
            .filter_map(|&k| props.get(k.checked_sub(1)?))
            .find(|(ty, _)| *ty == want)
            .map(|(_, body)| *body),
        None => props
            .iter()
            .find(|(ty, _)| *ty == want)
            .map(|(_, body)| *body),
    }
}

/// Child boxes of an in-memory box body as `(type, body)`; stops at the
/// first malformed header.
fn boxes(mut buf: &[u8]) -> Vec<(&[u8], &[u8])> {
    let mut out = Vec::new();
    while buf.len() >= 8 {
        let Some(size) = be32(buf, 0) else { break };
        let (hlen, total) = match size {
            0 => (8, buf.len() as u64),
            1 => match be64(buf, 8) {
                Some(large) => (16, large),
                None => break,
            },
            n => (8, u64::from(n)),
        };
        if total < hlen || total > buf.len() as u64 {
            break;
        }
        out.push((&buf[4..8], &buf[hlen as usize..total as usize]));
        buf = &buf[total as usize..];
    }
    out
}

fn pitm(body: &[u8]) -> Option<u32> {
    if *body.first()? == 0 {
        be16(body, 4).map(u32::from)
    } else {
        be32(body, 4)
    }
}

/// `ipma` entries as `(item_id, [1-based property index])`.
fn ipma(body: &[u8]) -> Option<Vec<(u32, Vec<usize>)>> {
    let version = *body.first()?;
    let wide_index = (body.get(3)? & 1) == 1;
    let entries = be32(body, 4)?;
    let mut at = 8;
    let mut out = Vec::new();
    for _ in 0..entries {
        let item = if version < 1 {
            at += 2;
            u32::from(be16(body, at - 2)?)
        } else {
            at += 4;
            be32(body, at - 4)?
        };
        let n = usize::from(*body.get(at)?);
        at += 1;
        let mut indices = Vec::with_capacity(n);
        for _ in 0..n {
            // The top bit of each association is the "essential" flag.
            if wide_index {
                indices.push(usize::from(be16(body, at)? & 0x7FFF));
                at += 2;
            } else {
                indices.push(usize::from(body.get(at)? & 0x7F));
                at += 1;
            }
        }
        out.push((item, indices));
    }
    Some(out)
}

fn read_full<R: Read>(r: &mut R, buf: &mut [u8]) -> Option<usize> {
    let mut n = 0;
    while n < buf.len() {
        match r.read(&mut buf[n..]) {
            Ok(0) => break,
            Ok(k) => n += k,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
            Err(_) => return None,
        }
    }
    Some(n)
}

fn read_u8<R: Read>(r: &mut R) -> Option<u8> {
    let mut b = [0u8; 1];
    r.read_exact(&mut b).ok()?;
    Some(b[0])
}

fn be16(b: &[u8], at: usize) -> Option<u16> {
    Some(u16::from_be_bytes(b.get(at..at + 2)?.try_into().ok()?))
}

fn le16(b: &[u8], at: usize) -> Option<u16> {
    Some(u16::from_le_bytes(b.get(at..at + 2)?.try_into().ok()?))
}

fn be32(b: &[u8], at: usize) -> Option<u32> {
    Some(u32::from_be_bytes(b.get(at..at + 4)?.try_into().ok()?))
}

fn le32(b: &[u8], at: usize) -> Option<u32> {
    Some(u32::from_le_bytes(b.get(at..at + 4)?.try_into().ok()?))
}

fn le24(b: &[u8], at: usize) -> Option<u32> {
    let s = b.get(at..at + 3)?;
    Some(u32::from(s[0]) | u32::from(s[1]) << 8 | u32::from(s[2]) << 16)
}

fn be64(b: &[u8], at: usize) -> Option<u64> {
    Some(u64::from_be_bytes(b.get(at..at + 8)?.try_into().ok()?))
}

// ── per-folder memo + bounded background measuring ──────────────────────────

/// Longest a listing waits for a cold folder's sizes.
pub const LISTING_BUDGET: Duration = Duration::from_millis(20);
/// Header-reading threads per folder.
const WORKERS: usize = 4;
/// Folders measured at the same time; a cold listing beyond this gets none.
const MAX_JOBS: usize = 8;
/// Folders whose sizes stay memoized (LRU).
const MEMO_CAP: usize = 512;

/// Process-wide cache used by `/api/v1/images`.
pub static PAGE_SIZES: LazyLock<SizeCache> = LazyLock::new(SizeCache::new);

pub struct SizeCache {
    memo: Mutex<Memo>,
}

struct Memo {
    /// dir → (dir mtime, hash of the listed names, sizes).
    measured: HashMap<PathBuf, (u128, u64, Arc<Sizes>)>,
    lru: VecDeque<PathBuf>,
    jobs: HashMap<PathBuf, Arc<Job>>,
}

struct Job {
    root: PathBuf,
    dir: PathBuf,
    key: u128,
    names_hash: u64,
    names: Vec<String>,
    next: AtomicUsize,
    state: Mutex<JobState>,
    done: Condvar,
}

struct JobState {
    sizes: Sizes,
    remaining: usize,
}

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

fn names_hash(names: &[String]) -> u64 {
    let mut h = DefaultHasher::new();
    names.hash(&mut h);
    h.finish()
}

impl SizeCache {
    pub fn new() -> Self {
        Self {
            memo: Mutex::new(Memo {
                measured: HashMap::new(),
                lru: VecDeque::new(),
                jobs: HashMap::new(),
            }),
        }
    }

    /// Sizes for `names` (the listing of `dir`, whose mtime is `key`),
    /// waiting at most `budget` for pages not measured yet.
    ///
    /// `root` is the resolved library root: a symlinked page that resolves
    /// outside it is never opened (the containment rule of `/image`).
    /// `None` = nothing to offer this time (the job pool is full, or an
    /// older listing of the same folder is still being measured).
    pub fn sizes(
        &'static self,
        root: &Path,
        dir: &Path,
        key: u128,
        names: &[String],
        budget: Duration,
    ) -> Option<Sizes> {
        if names.is_empty() {
            return Some(Vec::new());
        }
        let hash = names_hash(names);
        let (job, start) = {
            let mut m = lock(&self.memo);
            if let Some((k, h, sizes)) = m.measured.get(dir) {
                if *k == key && *h == hash {
                    return Some(sizes.as_ref().clone());
                }
            }
            match m.jobs.get(dir) {
                Some(job) if job.key == key && job.names_hash == hash => (job.clone(), false),
                Some(_) => return None,
                None if m.jobs.len() >= MAX_JOBS => return None,
                None => {
                    let job = Arc::new(Job {
                        root: root.to_path_buf(),
                        dir: dir.to_path_buf(),
                        key,
                        names_hash: hash,
                        names: names.to_vec(),
                        next: AtomicUsize::new(0),
                        state: Mutex::new(JobState {
                            sizes: vec![None; names.len()],
                            remaining: names.len(),
                        }),
                        done: Condvar::new(),
                    });
                    m.jobs.insert(dir.to_path_buf(), job.clone());
                    (job, true)
                }
            }
        };
        if start {
            let mut spawned = 0;
            for _ in 0..WORKERS.min(names.len()) {
                let job = job.clone();
                let worker = std::thread::Builder::new()
                    .name("page-sizes".into())
                    .spawn(move || self.work(&job));
                spawned += usize::from(worker.is_ok());
            }
            if spawned == 0 {
                lock(&self.memo).jobs.remove(dir);
                return None;
            }
        }
        let deadline = Instant::now() + budget;
        let mut state = lock(&job.state);
        while state.remaining > 0 {
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                break;
            }
            state = job
                .done
                .wait_timeout(state, left)
                .unwrap_or_else(|e| e.into_inner())
                .0;
        }
        Some(state.sizes.clone())
    }

    /// Worker loop: claim the next page, read its header, record it. The
    /// worker that records the last page publishes the result to the memo.
    fn work(&self, job: &Job) {
        loop {
            let i = job.next.fetch_add(1, Ordering::Relaxed);
            let Some(name) = job.names.get(i) else { return };
            let path = job.dir.join(name);
            // A parser bug must not leave the job unfinished forever.
            let dims = std::panic::catch_unwind(|| measure(&job.root, &path))
                .ok()
                .flatten();
            let finished = {
                let mut state = lock(&job.state);
                state.sizes[i] = dims;
                state.remaining -= 1;
                state.remaining == 0
            };
            if finished {
                job.done.notify_all();
                self.publish(job);
                return;
            }
        }
    }

    fn publish(&self, job: &Job) {
        let sizes = Arc::new(lock(&job.state).sizes.clone());
        let mut m = lock(&self.memo);
        if m.jobs
            .get(&job.dir)
            .is_some_and(|j| std::ptr::eq(j.as_ref(), job))
        {
            m.jobs.remove(&job.dir);
        }
        m.lru.retain(|p| p != &job.dir);
        m.lru.push_back(job.dir.clone());
        m.measured
            .insert(job.dir.clone(), (job.key, job.names_hash, sizes));
        while m.measured.len() > MEMO_CAP {
            match m.lru.pop_front() {
                Some(old) => {
                    m.measured.remove(&old);
                }
                None => break,
            }
        }
    }
}

fn measure(root: &Path, path: &Path) -> Option<Dims> {
    let meta = std::fs::symlink_metadata(path).ok()?;
    if meta.file_type().is_symlink() && !crate::serve::is_within(root, path) {
        return None;
    }
    read_dims(path)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    fn dims(bytes: &[u8]) -> Option<Dims> {
        dims_from(&mut BufReader::new(Cursor::new(bytes.to_vec())))
    }

    fn d(w: u32, h: u32) -> Option<Dims> {
        Some(Dims { w, h })
    }

    fn encode(format: image::ImageFormat, w: u32, h: u32) -> Vec<u8> {
        let img = image::DynamicImage::ImageRgb8(image::RgbImage::new(w, h));
        let mut out = Cursor::new(Vec::new());
        img.write_to(&mut out, format).unwrap();
        out.into_inner()
    }

    // ── real encoder output ──

    #[test]
    fn reads_sizes_written_by_real_encoders() {
        use image::ImageFormat::*;
        for format in [Png, Jpeg, Gif, Bmp, WebP] {
            assert_eq!(dims(&encode(format, 37, 53)), d(37, 53), "{format:?}");
            assert_eq!(dims(&encode(format, 640, 480)), d(640, 480), "{format:?}");
        }
    }

    #[test]
    fn sniffs_content_not_extension() {
        let dir = temp_dir("sniff");
        let path = dir.join("actually-a-png.jpg");
        std::fs::write(&path, encode(image::ImageFormat::Png, 12, 34)).unwrap();
        assert_eq!(read_dims(&path), d(12, 34));
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn unknown_or_truncated_input_is_none() {
        assert_eq!(dims(b""), None);
        assert_eq!(
            dims(br#"<svg xmlns="http://www.w3.org/2000/svg" width="40" height="60"/>"#),
            None
        );
        assert_eq!(dims(b"\x89PNG\r\n\x1a\n\0\0\0\x0dIHDR\0\0"), None);
        assert_eq!(dims(&[0xFF, 0xD8]), None);
        assert_eq!(dims(&[0xFF, 0xD8, 0xFF, 0xE0, 0x00]), None);
    }

    // ── JPEG ──

    fn segment(marker: u8, body: &[u8]) -> Vec<u8> {
        let mut out = vec![0xFF, marker];
        out.extend_from_slice(&u16::try_from(body.len() + 2).unwrap().to_be_bytes());
        out.extend_from_slice(body);
        out
    }

    fn sof(marker: u8, w: u16, h: u16) -> Vec<u8> {
        let mut body = vec![8];
        body.extend_from_slice(&h.to_be_bytes());
        body.extend_from_slice(&w.to_be_bytes());
        body.extend_from_slice(&[1, 1, 0x11, 0]);
        segment(marker, &body)
    }

    fn exif(orientation: u16, little: bool) -> Vec<u8> {
        let (u16b, u32b): (fn(u16) -> [u8; 2], fn(u32) -> [u8; 4]) = if little {
            (u16::to_le_bytes, u32::to_le_bytes)
        } else {
            (u16::to_be_bytes, u32::to_be_bytes)
        };
        let mut b = b"Exif\0\0".to_vec();
        b.extend_from_slice(if little { b"II*\0" } else { b"MM\0*" });
        b.extend_from_slice(&u32b(8)); // IFD0 right after the header
        b.extend_from_slice(&u16b(2)); // two entries
                                       // ImageDescription (ASCII) first, so the reader has to walk.
        b.extend_from_slice(&u16b(0x010E));
        b.extend_from_slice(&u16b(2));
        b.extend_from_slice(&u32b(4));
        b.extend_from_slice(b"abc\0");
        b.extend_from_slice(&u16b(0x0112));
        b.extend_from_slice(&u16b(3));
        b.extend_from_slice(&u32b(1));
        b.extend_from_slice(&u16b(orientation));
        b.extend_from_slice(&[0, 0]);
        b.extend_from_slice(&u32b(0)); // no IFD1
        b
    }

    fn jpeg_with(segments: &[Vec<u8>]) -> Vec<u8> {
        let mut out = vec![0xFF, 0xD8];
        for s in segments {
            out.extend_from_slice(s);
        }
        out.extend_from_slice(&[0xFF, 0xD9]);
        out
    }

    #[test]
    fn jpeg_skips_segments_to_the_frame_header() {
        let app0 = segment(0xE0, b"JFIF\0\x01\x01\0\0\x01\0\x01\0\0");
        let dqt = segment(0xDB, &[0u8; 65]);
        let big_app2 = segment(0xE2, &vec![7u8; 60_000]); // past one buffer
        let jpg = jpeg_with(&[app0, dqt, big_app2, sof(0xC0, 1200, 1700)]);
        assert_eq!(dims(&jpg), d(1200, 1700));
    }

    #[test]
    fn jpeg_progressive_and_fill_bytes() {
        let mut fill = vec![0xFF, 0xFF];
        fill.extend(sof(0xC2, 300, 200));
        assert_eq!(dims(&jpeg_with(&[fill])), d(300, 200));
    }

    #[test]
    fn jpeg_exif_orientation_swaps_quarter_turns_only() {
        for (orientation, want) in [
            (1, d(400, 300)),
            (3, d(400, 300)),
            (5, d(300, 400)),
            (6, d(300, 400)),
            (7, d(300, 400)),
            (8, d(300, 400)),
        ] {
            for little in [true, false] {
                let jpg = jpeg_with(&[
                    segment(0xE1, &exif(orientation, little)),
                    sof(0xC0, 400, 300),
                ]);
                assert_eq!(
                    dims(&jpg),
                    want,
                    "orientation {orientation} little={little}"
                );
            }
        }
    }

    #[test]
    fn jpeg_ignores_non_exif_app1() {
        let xmp = segment(0xE1, b"http://ns.adobe.com/xap/1.0/\0<x:xmpmeta/>");
        let jpg = jpeg_with(&[xmp, segment(0xE1, &exif(6, true)), sof(0xC0, 40, 60)]);
        assert_eq!(dims(&jpg), d(60, 40));
    }

    #[test]
    fn jpeg_without_frame_header_is_none() {
        // SOS before SOF, and a DHT (C4) that must not be mistaken for SOF.
        let dht = segment(0xC4, &[0u8; 20]);
        assert_eq!(dims(&jpeg_with(&[dht, segment(0xDA, &[0u8; 8])])), None);
        // Zero height (DNL-defined) has no usable size.
        assert_eq!(dims(&jpeg_with(&[sof(0xC0, 100, 0)])), None);
    }

    // ── PNG / GIF / BMP / WebP by hand ──

    #[test]
    fn gif87a_logical_screen() {
        let mut gif = b"GIF87a".to_vec();
        gif.extend_from_slice(&321u16.to_le_bytes());
        gif.extend_from_slice(&123u16.to_le_bytes());
        gif.extend_from_slice(&[0u8; 20]);
        assert_eq!(dims(&gif), d(321, 123));
    }

    fn bmp_header(dib_size: u32, dib: &[u8]) -> Vec<u8> {
        let mut b = b"BM".to_vec();
        b.extend_from_slice(&[0u8; 12]);
        b.extend_from_slice(&dib_size.to_le_bytes());
        b.extend_from_slice(dib);
        b.extend_from_slice(&[0u8; 16]);
        b
    }

    #[test]
    fn bmp_core_and_top_down_headers() {
        let mut core = 70u16.to_le_bytes().to_vec();
        core.extend_from_slice(&90u16.to_le_bytes());
        assert_eq!(dims(&bmp_header(12, &core)), d(70, 90));
        let mut info = 800i32.to_le_bytes().to_vec();
        info.extend_from_slice(&(-600i32).to_le_bytes());
        assert_eq!(dims(&bmp_header(40, &info)), d(800, 600));
    }

    fn riff(chunk: &[u8; 4], payload: &[u8]) -> Vec<u8> {
        let mut b = b"RIFF\0\0\0\0WEBP".to_vec();
        b.extend_from_slice(chunk);
        b.extend_from_slice(&u32::try_from(payload.len()).unwrap().to_le_bytes());
        b.extend_from_slice(payload);
        b.extend_from_slice(&[0u8; 8]);
        b
    }

    #[test]
    fn webp_lossy_and_extended() {
        // Frame tag, start code, then 14-bit sides with scale bits set.
        let mut vp8 = vec![0x10, 0x02, 0x00, 0x9D, 0x01, 0x2A];
        vp8.extend_from_slice(&(1000u16 | 0xC000).to_le_bytes());
        vp8.extend_from_slice(&(1500u16 | 0x4000).to_le_bytes());
        assert_eq!(dims(&riff(b"VP8 ", &vp8)), d(1000, 1500));

        let mut vp8x = vec![0x10, 0, 0, 0];
        vp8x.extend_from_slice(&(4095u32 - 1).to_le_bytes()[..3]);
        vp8x.extend_from_slice(&(70000u32 - 1).to_le_bytes()[..3]);
        assert_eq!(dims(&riff(b"VP8X", &vp8x)), d(4095, 70000));
    }

    // ── AVIF ──

    fn bx(ty: &[u8; 4], body: &[u8]) -> Vec<u8> {
        let mut out = u32::try_from(body.len() + 8)
            .unwrap()
            .to_be_bytes()
            .to_vec();
        out.extend_from_slice(ty);
        out.extend_from_slice(body);
        out
    }

    fn full(ty: &[u8; 4], version: u8, flags: u32, body: &[u8]) -> Vec<u8> {
        let mut b = vec![version];
        b.extend_from_slice(&flags.to_be_bytes()[1..]);
        b.extend_from_slice(body);
        bx(ty, &b)
    }

    fn ispe(w: u32, h: u32) -> Vec<u8> {
        let mut b = w.to_be_bytes().to_vec();
        b.extend_from_slice(&h.to_be_bytes());
        full(b"ispe", 0, 0, &b)
    }

    /// ftyp + `pre` (top-level boxes before meta) + meta{pitm?, iprp} + mdat.
    fn avif(
        pre: &[u8],
        pitm_id: Option<u16>,
        ipco: &[Vec<u8>],
        ipma_body: Option<Vec<u8>>,
    ) -> Vec<u8> {
        let mut out = bx(b"ftyp", b"avif\0\0\0\0avifmif1miaf");
        out.extend_from_slice(pre);
        let mut meta = full(b"hdlr", 0, 0, b"\0\0\0\0pict\0\0\0\0\0\0\0\0\0\0\0\0\0");
        if let Some(id) = pitm_id {
            meta.extend(full(b"pitm", 0, 0, &id.to_be_bytes()));
        }
        let mut iprp = bx(b"ipco", &ipco.concat());
        if let Some(body) = ipma_body {
            iprp.extend(bx(b"ipma", &body));
        }
        meta.extend(bx(b"iprp", &iprp));
        out.extend(full(b"meta", 0, 0, &meta));
        out.extend(bx(b"mdat", &[0u8; 64]));
        out
    }

    /// ipma v0, 1-byte indices: item 1 → [2, 3 essential], item 2 → [1].
    fn ipma_primary_is_second_ispe() -> Vec<u8> {
        let mut b = vec![0, 0, 0, 0];
        b.extend_from_slice(&2u32.to_be_bytes());
        b.extend_from_slice(&1u16.to_be_bytes());
        b.extend_from_slice(&[2, 2, 0x80 | 3]);
        b.extend_from_slice(&2u16.to_be_bytes());
        b.extend_from_slice(&[1, 1]);
        b
    }

    #[test]
    fn avif_reads_the_primary_items_ispe() {
        let ipco = [ispe(10, 10), ispe(300, 400), bx(b"pasp", &[0u8; 8])];
        let file = avif(&[], Some(1), &ipco, Some(ipma_primary_is_second_ispe()));
        assert_eq!(dims(&file), d(300, 400));
    }

    #[test]
    fn avif_quarter_turn_irot_has_no_size() {
        // `/view` ignores irot, browsers apply it: no single size to promise.
        let ipco = [ispe(10, 10), ispe(300, 400), bx(b"irot", &[1])];
        let file = avif(&[], Some(1), &ipco, Some(ipma_primary_is_second_ispe()));
        assert_eq!(dims(&file), None);
        // A half turn keeps the size either way.
        let half_turn = [ispe(10, 10), ispe(300, 400), bx(b"irot", &[2])];
        let file = avif(
            &[],
            Some(1),
            &half_turn,
            Some(ipma_primary_is_second_ispe()),
        );
        assert_eq!(dims(&file), d(300, 400));
    }

    // ── the contract: sizes == what `/view` renders ──

    /// Real encoder output carrying `tiff` as its EXIF payload.
    fn encode_with_exif(format: image::ImageFormat, tiff: &[u8], w: u32, h: u32) -> Vec<u8> {
        use image::codecs::{jpeg::JpegEncoder, png::PngEncoder, webp::WebPEncoder};
        use image::{ExtendedColorType::Rgb8, ImageEncoder};
        let raw = vec![128u8; (w * h * 3) as usize];
        let mut out = Vec::new();
        match format {
            image::ImageFormat::Png => {
                let mut e = PngEncoder::new(&mut out);
                e.set_exif_metadata(tiff.to_vec()).unwrap();
                e.write_image(&raw, w, h, Rgb8).unwrap();
            }
            image::ImageFormat::Jpeg => {
                let mut e = JpegEncoder::new_with_quality(&mut out, 90);
                e.set_exif_metadata(tiff.to_vec()).unwrap();
                e.write_image(&raw, w, h, Rgb8).unwrap();
            }
            image::ImageFormat::WebP => {
                let mut e = WebPEncoder::new_lossless(&mut out);
                e.set_exif_metadata(tiff.to_vec()).unwrap();
                e.write_image(&raw, w, h, Rgb8).unwrap();
            }
            other => panic!("no EXIF encoder for {other:?}"),
        }
        out
    }

    /// Size of the picture `/view` renders for `bytes`.
    fn view_dims(bytes: &[u8]) -> Option<Dims> {
        let im = crate::thumbs::load_oriented(bytes)?;
        Some(Dims {
            w: im.width(),
            h: im.height(),
        })
    }

    /// `jpg` with `seg` spliced in before its first `before` marker.
    fn splice_jpeg(jpg: &[u8], before: u8, seg: &[u8]) -> Vec<u8> {
        let mut at = 2;
        while jpg[at + 1] != before {
            at += 2 + usize::from(u16::from_be_bytes([jpg[at + 2], jpg[at + 3]]));
        }
        [&jpg[..at], seg, &jpg[at..]].concat()
    }

    /// `png` with an `eXIf` chunk spliced in right after its first IDAT.
    fn exif_after_idat(png: &[u8], tiff: &[u8]) -> Vec<u8> {
        let mut at = 8;
        loop {
            let len = be32(png, at).unwrap() as usize;
            let ty = &png[at + 4..at + 8];
            at += 12 + len;
            if ty == b"IDAT" {
                break;
            }
        }
        let mut chunk = u32::try_from(tiff.len()).unwrap().to_be_bytes().to_vec();
        chunk.extend_from_slice(b"eXIf");
        chunk.extend_from_slice(tiff);
        let crc = crc32fast::hash(&chunk[4..]);
        chunk.extend_from_slice(&crc.to_be_bytes());
        [&png[..at], &chunk[..], &png[at..]].concat()
    }

    #[test]
    fn dims_match_view_decoder_for_every_exif_orientation() {
        use image::ImageFormat::*;
        for format in [Png, Jpeg, WebP] {
            for orientation in 1..=8 {
                for little in [true, false] {
                    let tiff = &exif(orientation, little)[6..]; // drop "Exif\0\0"
                    let file = encode_with_exif(format, tiff, 30, 50);
                    let view = view_dims(&file);
                    let want = if orientation >= 5 {
                        d(50, 30)
                    } else {
                        d(30, 50)
                    };
                    // The decoder really rotates (the fixture exercises EXIF)…
                    assert_eq!(view, want, "{format:?} o={orientation} little={little}");
                    // …and sizes say exactly what it renders.
                    assert_eq!(
                        dims(&file),
                        view,
                        "{format:?} o={orientation} little={little}"
                    );
                }
            }
        }
    }

    #[test]
    fn dims_match_view_decoder_on_exif_placement_edge_cases() {
        use image::ImageFormat::*;
        let rot = &exif(6, true)[6..];
        let upright = &exif(1, true)[6..];
        let plain = encode(Jpeg, 30, 50);
        let cases: [(&str, Vec<u8>, Option<Dims>); 6] = [
            // zune-jpeg reads APP1s up to SOS: one after the frame header counts.
            (
                "jpeg exif after SOF",
                splice_jpeg(&plain, 0xDA, &segment(0xE1, &exif(6, true))),
                d(50, 30),
            ),
            // …and the last Exif APP1 wins.
            (
                "jpeg later upright exif",
                splice_jpeg(
                    &encode_with_exif(Jpeg, rot, 30, 50),
                    0xDA,
                    &segment(0xE1, &exif(1, true)),
                ),
                d(30, 50),
            ),
            (
                "jpeg later rotated exif",
                splice_jpeg(
                    &encode_with_exif(Jpeg, upright, 30, 50),
                    0xDA,
                    &segment(0xE1, &exif(6, false)),
                ),
                d(50, 30),
            ),
            // The png crate collects metadata before the first IDAT only.
            (
                "png eXIf after IDAT",
                exif_after_idat(&encode(Png, 30, 50), rot),
                d(30, 50),
            ),
            // A payload that keeps the JPEG-style "Exif\0\0" prefix is not
            // a TIFF header to the image crate: no rotation.
            (
                "webp prefixed EXIF",
                encode_with_exif(WebP, &exif(6, true), 30, 50),
                d(30, 50),
            ),
            (
                "png prefixed eXIf",
                encode_with_exif(Png, &exif(6, true), 30, 50),
                d(30, 50),
            ),
        ];
        for (name, file, want) in cases {
            assert_eq!(view_dims(&file), want, "{name}: /view");
            assert_eq!(dims(&file), want, "{name}: sizes");
        }
    }

    #[test]
    fn avif_without_associations_uses_first_ispe() {
        let file = avif(&[], None, &[ispe(640, 960)], None);
        assert_eq!(dims(&file), d(640, 960));
    }

    #[test]
    fn avif_skips_large_size_boxes_before_meta() {
        // `free` with a 64-bit size field ahead of meta.
        let mut free = 1u32.to_be_bytes().to_vec();
        free.extend_from_slice(b"free");
        free.extend_from_slice(&(16u64 + 100).to_be_bytes());
        free.extend_from_slice(&[0u8; 100]);
        let file = avif(&free, None, &[ispe(5, 7)], None);
        assert_eq!(dims(&file), d(5, 7));
    }

    #[test]
    fn isobmff_without_meta_is_none() {
        let mut mp4 = bx(b"ftyp", b"isom\0\0\0\0isom");
        mp4.extend(bx(b"mdat", &[0u8; 32]));
        assert_eq!(dims(&mp4), None);
    }

    // ── folder cache ──

    fn temp_dir(tag: &str) -> PathBuf {
        static SEQ: AtomicUsize = AtomicUsize::new(0);
        let dir = std::env::temp_dir().join(format!(
            "bookq-dims-{tag}-{}-{}",
            std::process::id(),
            SEQ.fetch_add(1, Ordering::Relaxed)
        ));
        std::fs::create_dir_all(&dir).unwrap();
        dir.canonicalize().unwrap()
    }

    fn fresh_cache() -> &'static SizeCache {
        Box::leak(Box::new(SizeCache::new()))
    }

    #[test]
    fn folder_sizes_align_with_names_and_memoize() {
        let root = temp_dir("folder");
        let dir = root.join("book");
        std::fs::create_dir(&dir).unwrap();
        std::fs::write(dir.join("a.png"), encode(image::ImageFormat::Png, 40, 60)).unwrap();
        std::fs::write(dir.join("b.jpg"), encode(image::ImageFormat::Jpeg, 60, 40)).unwrap();
        std::fs::write(dir.join("c.svg"), "<svg/>").unwrap();
        let names: Vec<String> = ["a.png", "b.jpg", "c.svg"].map(String::from).to_vec();
        let cache = fresh_cache();
        let long = Duration::from_secs(10);
        let first = cache.sizes(&root, &dir, 1, &names, long).unwrap();
        assert_eq!(first, vec![d(40, 60), d(60, 40), None]);
        // Memo hit: no wait, no re-read — the file is gone but the
        // answer stands for the same (mtime, names) key.
        std::fs::remove_file(dir.join("a.png")).unwrap();
        assert_eq!(
            cache.sizes(&root, &dir, 1, &names, Duration::ZERO),
            Some(first)
        );
        // A new mtime re-measures.
        let again = cache.sizes(&root, &dir, 2, &names, long).unwrap();
        assert_eq!(again, vec![None, d(60, 40), None]);
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn zero_budget_returns_partial_then_completes_in_background() {
        let root = temp_dir("budget");
        let names: Vec<String> = (0..40).map(|i| format!("p{i:02}.png")).collect();
        let png = encode(image::ImageFormat::Png, 8, 9);
        for n in &names {
            std::fs::write(root.join(n), &png).unwrap();
        }
        let cache = fresh_cache();
        let first = cache
            .sizes(&root, &root, 7, &names, Duration::ZERO)
            .unwrap();
        assert_eq!(first.len(), names.len());
        let deadline = Instant::now() + Duration::from_secs(10);
        loop {
            let now = cache
                .sizes(&root, &root, 7, &names, Duration::from_millis(50))
                .unwrap();
            if now.iter().all(|s| *s == d(8, 9)) {
                break;
            }
            assert!(
                Instant::now() < deadline,
                "background measure never finished"
            );
        }
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn symlinks_escaping_the_library_are_not_read() {
        let outside = temp_dir("outside");
        std::fs::write(
            outside.join("secret.png"),
            encode(image::ImageFormat::Png, 3, 4),
        )
        .unwrap();
        let root = temp_dir("lib");
        std::fs::write(root.join("in.png"), encode(image::ImageFormat::Png, 5, 6)).unwrap();
        std::os::unix::fs::symlink(outside.join("secret.png"), root.join("out.png")).unwrap();
        std::os::unix::fs::symlink(root.join("in.png"), root.join("alias.png")).unwrap();
        let names: Vec<String> = ["alias.png", "in.png", "out.png"]
            .map(String::from)
            .to_vec();
        let got = fresh_cache()
            .sizes(&root, &root, 1, &names, Duration::from_secs(10))
            .unwrap();
        assert_eq!(got, vec![d(5, 6), d(5, 6), None]);
        std::fs::remove_dir_all(&root).unwrap();
        std::fs::remove_dir_all(&outside).unwrap();
    }

    #[test]
    fn empty_listing_needs_no_job() {
        assert_eq!(
            fresh_cache().sizes(
                Path::new("/"),
                Path::new("/nonexistent"),
                0,
                &[],
                Duration::ZERO
            ),
            Some(Vec::new())
        );
    }
}
