//! `/thumb`, `/view`, `/api/v1/thumb-sprite` — M7 of #163.
//!
//! Hit-path native over the SHARED thumb-cache volume: every endpoint's
//! stat→key→sha1→ETag→`_not_modified`→dest-lookup preamble is ported, so a
//! cache hit is served byte-identically to Python (`thumbs.py`). A miss is
//! rendered in-process (`image` crate — decode, EXIF orientation, Lanczos
//! thumbnail, JPEG encode) and stored into the same cache dir with the
//! same atomic tmp+rename + oldest-mtime prune as `_store_thumb`.
//!
//! Still proxied: sources only upstream can reach (PDF pages when
//! `libpdfium` is unavailable — with the library present they render
//! in-process via `pdfium-render`, issue #402; multipart RAR sets beyond
//! store-concat — compressed members/missing volumes let upstream 7z
//! decide), formats the `image` crate can't decode that Pillow
//! might (`.tiff`, archive files used as sources — gated by
//! `NATIVE_DECODE` before the payload read) and archive entries we fail to
//! extract (unsupported compression/CRC/missing volumes — upstream decides).
//! `.avif` decodes natively since #563 (`avif-native` → mp4parse + dav1d).
//! Sprite misses compose in-process (9-cell strip + `rows` grid, same
//! `sprites/<w>/` namespace as `thumbs.py`); a sheet needing an
//! upstream-only source (PDF page, `.tiff` cell Pillow could
//! decode) proxies whole so Python renders it instead of a gray cell.
//! RAR members incl. multipart store sets read in-process via
//! `bookq_core` (bundled unrar + #403 store-concat), so `/view` on a
//! rar/cbr entry is native end to end.
//!
//! Known output deviation: the `image` JpegEncoder emits 4:4:4 (no chroma
//! subsampling), so generated files run somewhat larger than Pillow's
//! libjpeg-turbo 4:2:0 output at equal quality — same decoder-visible
//! contract (JPEG at the same dimensions/quality), bigger bytes.

use std::collections::HashMap;
use std::path::Path;

use axum::body::Body;
use axum::http::{header, HeaderMap, HeaderValue, StatusCode};
use axum::response::Response;
use image::ImageDecoder;
use sha1::{Digest, Sha1};

use crate::serve::{
    archive_not_modified, fmt_mtime, has_dot_component, http_date, is_image_entry, is_pdf_file,
    is_rar_path, is_within, not_implemented, not_modified, realpath, resolve_archive, suffix_lower,
    valid_archive_inner,
};

const CACHE_MAX_AGE: i64 = 86400;
const SPRITE_MAX_ENTRIES: usize = 9;
const SPRITE_CELL_WIDTH: i64 = 200;
const GRID_DIMS: [(i64, (i64, i64)); 3] =
    [(200, (240, 360)), (400, (480, 720)), (800, (960, 1440))];
const JPEG_QUALITY: u8 = 70;
const VIEW_JPEG_QUALITY: u8 = 85;
const VIEW_MAX_WIDTH: u32 = 2560;
const THUMB_CACHE_MAX_FILES: usize = 5000;

fn detail(status: StatusCode, msg: &str) -> Response {
    let mut res = Response::builder()
        .status(status)
        .body(Body::from(
            serde_json::to_string(&serde_json::json!({"detail": msg})).unwrap(),
        ))
        .unwrap();
    res.headers_mut().insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static("application/json"),
    );
    res
}

pub(crate) fn sha1hex(s: &str) -> String {
    format!("{:x}", Sha1::digest(s.as_bytes()))
}

/// Python `str(float)`: integral values keep a trailing `.0`.
fn py_float(v: f64) -> String {
    if v.is_finite() && v.fract() == 0.0 && v.abs() < 1e15 {
        format!("{v:.1}")
    } else {
        format!("{v}")
    }
}

/// `normalize_width` — 200|400|800, anything else → 400.
fn normalize_width(raw: Option<&String>) -> i64 {
    let Some(raw) = raw else { return 400 };
    match raw.trim().parse::<i64>() {
        Ok(w) if [200, 400, 800].contains(&w) => w,
        _ => 400,
    }
}

/// `int(mtime)` semantics: truncation toward zero (mtimes are positive).
fn fstat(path: &Path) -> Option<std::fs::Metadata> {
    std::fs::metadata(path).ok()
}

fn stat_mtime_size(path: &Path) -> Option<(f64, f64)> {
    let m = fstat(path)?;
    let mtime = m
        .modified()
        .ok()?
        .duration_since(std::time::UNIX_EPOCH)
        .ok()?
        .as_secs_f64();
    Some((mtime, m.len() as f64))
}

/// `_stat_archive_source` — inner guards → stat → pdf/image shape → key.
fn stat_archive_source(archive: &Path, inner: &str) -> Result<(f64, f64, String), Response> {
    if !valid_archive_inner(inner) {
        return Err(detail(StatusCode::BAD_REQUEST, "Invalid image path"));
    }
    let Some((mtime, size)) = stat_mtime_size(archive) else {
        return Err(detail(StatusCode::NOT_FOUND, "File not found"));
    };
    if is_pdf_file(archive) {
        let ok = inner.len() >= 6
            && inner.starts_with('p')
            && inner.ends_with(".png")
            && inner[1..inner.len() - 4]
                .chars()
                .all(|c| c.is_ascii_digit());
        if !ok {
            return Err(detail(StatusCode::NOT_FOUND, "File not found"));
        }
    } else if !is_image_entry(inner) {
        return Err(detail(StatusCode::NOT_FOUND, "File not found"));
    }
    Ok((
        mtime,
        size,
        format!(
            "{}|{inner}|{}|{}",
            archive.display(),
            py_float(mtime),
            size as u64
        ),
    ))
}

/// `_stat_source` — mtime/size/cache-key WITHOUT opening archives or
/// extracting bytes (same validation as `load_source_bytes`).
fn stat_source(library: &Path, path: &str) -> Result<(f64, f64, String), Response> {
    if let Some((archive, inner)) = resolve_archive(library, path) {
        if !is_within(library, &archive) {
            return Err(detail(StatusCode::FORBIDDEN, "Forbidden"));
        }
        let archive =
            realpath(&archive).map_err(|_| detail(StatusCode::NOT_FOUND, "File not found"))?;
        return stat_archive_source(&archive, &inner);
    }
    if path.starts_with('/') || path.ends_with('/') {
        return Err(detail(StatusCode::BAD_REQUEST, "Invalid image path"));
    }
    if path.contains('\x00') {
        return Err(detail(StatusCode::NOT_FOUND, "File not found"));
    }
    let file_path = library.join(path);
    if !is_within(library, &file_path) {
        return Err(detail(StatusCode::FORBIDDEN, "Forbidden"));
    }
    let file_path =
        realpath(&file_path).map_err(|_| detail(StatusCode::NOT_FOUND, "File not found"))?;
    if !file_path.is_file() {
        return Err(detail(StatusCode::NOT_FOUND, "File not found"));
    }
    let Some((mtime, size)) = stat_mtime_size(&file_path) else {
        return Err(detail(StatusCode::NOT_FOUND, "File not found"));
    };
    Ok((
        mtime,
        size,
        format!(
            "{}|{}|{}",
            file_path.display(),
            py_float(mtime),
            size as u64
        ),
    ))
}

/// `load_source_bytes` — source payload + (mtime, size, cache-key) for the
/// `/view` passthrough branch and the thumb/view generate paths. Returns
/// `Err` for the guard failures (400/403/404) and `Ok(None)` for "needs
/// upstream tooling" (PDF pages when `libpdfium` is unavailable — #402;
/// multipart RAR — bundled unrar can't chain volumes; archive entries we
/// can't extract — unsupported compression or CRC failure included) so
/// callers proxy instead of reproducing 501/404 semantics Python owns.
/// Single-volume RAR/CBR members read natively via `archive_read_entry`;
/// PDF pages render natively via `pdfium-render` (same PDFium engine as
/// pypdfium2) when the library is present.
pub(crate) fn load_source_bytes(
    library: &Path,
    path: &str,
) -> Result<Option<(Vec<u8>, f64, f64, String)>, Response> {
    if let Some((archive, inner)) = resolve_archive(library, path) {
        if !is_within(library, &archive) {
            return Err(detail(StatusCode::FORBIDDEN, "Forbidden"));
        }
        let archive =
            realpath(&archive).map_err(|_| detail(StatusCode::NOT_FOUND, "File not found"))?;
        if !valid_archive_inner(&inner) {
            return Err(detail(StatusCode::BAD_REQUEST, "Invalid image path"));
        }
        let Some((mtime, size)) = stat_mtime_size(&archive) else {
            return Err(detail(StatusCode::NOT_FOUND, "File not found"));
        };
        // PDF pages render in-process via pdfium-render (#402) — except
        // when `libpdfium` is unavailable. rar/cbr entries read natively
        // via `archive_read_entry` (bundled unrar + #403 multipart
        // store-concat). A native miss (`None`) answers 501 — same
        // contract as the /image path (#532: no upstream).
        if is_pdf_file(&archive) {
            let count = bookq_core::pdf_page_count(&archive);
            let Some(idx) = bookq_core::parse_pdf_page_name(&inner, count) else {
                return Err(detail(StatusCode::NOT_FOUND, "File not found"));
            };
            let key = format!(
                "{}|{inner}|{}|{}",
                archive.display(),
                py_float(mtime),
                size as u64
            );
            return match bookq_core::render_pdf_page(&archive, idx, 2.0) {
                Some(data) => Ok(Some((data, mtime, size, key))),
                // Missing libpdfium or a corrupt page answers 501 —
                // exactly like the no-upstream posture.
                None => Ok(None),
            };
        }
        if !is_image_entry(&inner) {
            return Err(detail(StatusCode::NOT_FOUND, "File not found"));
        }
        let key = format!(
            "{}|{inner}|{}|{}",
            archive.display(),
            py_float(mtime),
            size as u64
        );
        return match crate::serve::archive_read_entry(&archive, &inner) {
            Some(data) => Ok(Some((data, mtime, size, key))),
            // `None` means "unsure" — unsupported compression (bzip2/LZMA),
            // CRC failure, or an absent member. Python decides: zipfile
            // decodes what we can't, and a truly absent entry 404s there.
            None => Ok(None),
        };
    }
    if path.starts_with('/') || path.ends_with('/') {
        return Err(detail(StatusCode::BAD_REQUEST, "Invalid image path"));
    }
    if path.contains('\x00') {
        return Err(detail(StatusCode::NOT_FOUND, "File not found"));
    }
    let file_path = library.join(path);
    if !is_within(library, &file_path) {
        return Err(detail(StatusCode::FORBIDDEN, "Forbidden"));
    }
    let file_path =
        realpath(&file_path).map_err(|_| detail(StatusCode::NOT_FOUND, "File not found"))?;
    if !file_path.is_file() {
        return Err(detail(StatusCode::NOT_FOUND, "File not found"));
    }
    let Some((mtime, size)) = stat_mtime_size(&file_path) else {
        return Err(detail(StatusCode::NOT_FOUND, "File not found"));
    };
    let data =
        std::fs::read(&file_path).map_err(|_| detail(StatusCode::NOT_FOUND, "File not found"))?;
    Ok(Some((
        data,
        mtime,
        size,
        format!(
            "{}|{}|{}",
            file_path.display(),
            py_float(mtime),
            size as u64
        ),
    )))
}

/// The shared response tail for cached/loaded bytes.
fn media_response(
    body: Vec<u8>,
    media: &'static str,
    etag: &str,
    mtime: f64,
    is_svg: bool,
) -> Response {
    let mut res = Response::builder()
        .status(StatusCode::OK)
        .body(Body::from(body))
        .unwrap();
    let h = res.headers_mut();
    h.insert(header::CONTENT_TYPE, HeaderValue::from_static(media));
    h.insert(
        header::CACHE_CONTROL,
        HeaderValue::from_str(&format!("private, max-age={CACHE_MAX_AGE}")).unwrap(),
    );
    h.insert(header::ETAG, HeaderValue::from_str(etag).unwrap());
    h.insert(
        header::LAST_MODIFIED,
        HeaderValue::from_str(&http_date(mtime)).unwrap(),
    );
    h.insert(
        header::HeaderName::from_static("x-content-type-options"),
        HeaderValue::from_static("nosniff"),
    );
    if is_svg {
        h.insert(
            header::HeaderName::from_static("content-security-policy"),
            HeaderValue::from_static("default-src 'none'; sandbox"),
        );
    }
    res
}

// ── cache-miss generation (the Pillow pipeline, in-process) ──────────────────

/// Media decode 契約 (#406。正本は `api/v1-semantics.md` §7、py 側の対応物は
/// `app/thumbs.py::COMMON_NATIVE_SUFFIXES` — 両定数は手動同期で
/// `tests/test_media_decode_contract.py` が一致を検証する)。
///
/// `NATIVE_DECODE`: 有効な `image` features が decode できる拡張子 —
/// それ以外は source load の前に 501 する (`.tiff`/`.cbz` 全体を
/// 読んで `into_decoder` で失敗するのは read を二重に払う — broken-image は
/// キャッシュ不可で毎リクエスト繰り返すため)。`.avif` は #563 で
/// `avif-native` (mp4parse + dav1d) 経由の native decode に移行。
/// `DECODE_PYTHON_ONLY`: Pillow ≥13 が decode するが `image` crate
/// (bmp/gif/jpeg/png/webp/avif のみ) はしない — no-upstream で 501。
/// `DECODE_UNSUPPORTED_EXAMPLES`: 両 backend とも decode 不可の代表例 —
/// no-upstream で 501。
const NATIVE_DECODE: &[&str] = &[".jpg", ".jpeg", ".png", ".gif", ".webp", ".bmp", ".avif"];
/// Pillow-only (Pillow ≥13): no-upstream の現在は 501.
/// 代表例列挙 — Pillow は content-sniff のため decode 可能形式は他にもある
/// (tga/pcx/…) が、tree に載るのは IMAGE_EXTENSIONS のみ (spec §7 参照)。
#[cfg(test)]
const DECODE_PYTHON_ONLY: &[&str] = &[".tif", ".tiff"];
/// Neither backend decodes (representative examples): 404 on both.
#[cfg(test)]
const DECODE_UNSUPPORTED_EXAMPLES: &[&str] = &[".heic", ".heif", ".jxl"];

pub(crate) fn native_decodable(path: &str) -> bool {
    NATIVE_DECODE.contains(&suffix_lower(Path::new(path)).as_str())
}

/// Concurrent-generation cap. `spawn_blocking` defaults to 512 threads and
/// each in-flight decode holds a full-resolution buffer (an RGBA webp at
/// the /view ceiling is ~100MB), so a cold-cache 100-tile burst would OOM
/// the container — Python was implicitly capped by anyio's 40-thread pool.
static GEN_PERMITS: std::sync::LazyLock<tokio::sync::Semaphore> = std::sync::LazyLock::new(|| {
    tokio::sync::Semaphore::new(
        std::thread::available_parallelism()
            .map(|n| n.get())
            .unwrap_or(4),
    )
});

/// 1 GiB of raw pixels.
const MAX_RAW_BYTES: u64 = 1 << 30;

/// `Image.open` + `ImageOps.exif_transpose`: format-sniffed decode with
/// the EXIF orientation applied. Animated formats decode to their first
/// frame, like Pillow's thumbnail path.
pub(crate) fn load_oriented(data: &[u8]) -> Option<image::DynamicImage> {
    let mut rd = image::ImageReader::new(std::io::Cursor::new(data))
        .with_guessed_format()
        .ok()?;
    // Decode bombs: a tiny crafted PNG can declare ~100k×100k — the
    // default limits are unbounded, so a full-res RGBA buffer (~40GB)
    // would allocate before decode failed. Manga pages sit far below
    // these bounds; violations surface as decode errors → 501, not OOM.
    let mut limits = image::Limits::no_limits();
    // Strips made for scrolling are tens of thousands of pixels high; 65,535
    // is as far as a JPEG goes.
    limits.max_image_width = Some(65_535);
    limits.max_image_height = Some(65_535);
    limits.max_alloc = Some(MAX_RAW_BYTES);
    rd.limits(limits);
    let mut dec = rd.into_decoder().ok()?;
    // The limit above covers what the decoder takes for itself, not the
    // picture it hands over.
    if dec.total_bytes() > MAX_RAW_BYTES {
        return None;
    }
    let orientation = dec
        .orientation()
        .unwrap_or(image::metadata::Orientation::NoTransforms);
    let mut im = image::DynamicImage::from_decoder(dec).ok()?;
    im.apply_orientation(orientation);
    Some(im)
}

/// JPEG encode matching Pillow's mode rule: `L` stays grayscale, anything
/// else becomes RGB (alpha simply drops, like `convert("RGB")`). Borrows
/// the buffer when the image is already in the target mode — `to_rgb8`/
/// `to_luma8` would clone ~78MB at the /view ceiling for no reason.
/// NOTE: the `image` JpegEncoder emits 4:4:4 (no chroma subsampling —
/// its Component h/v are fixed 1,1), so output runs somewhat larger than
/// Pillow's libjpeg-turbo 4:2:0 at equal quality.
pub(crate) fn jpeg_encode(im: &image::DynamicImage, quality: u8) -> Option<Vec<u8>> {
    use image::{DynamicImage as D, ExtendedColorType as C};
    let mut out = Vec::new();
    let mut enc = image::codecs::jpeg::JpegEncoder::new_with_quality(&mut out, quality);
    let (w, h) = (im.width(), im.height());
    let r = match im {
        D::ImageLuma8(b) => enc.encode(b.as_raw(), w, h, C::L8),
        D::ImageRgb8(b) => enc.encode(b.as_raw(), w, h, C::Rgb8),
        D::ImageLuma16(_) => enc.encode(&im.to_luma8(), w, h, C::L8),
        _ => enc.encode(&im.to_rgb8(), w, h, C::Rgb8),
    };
    r.ok()?;
    Some(out)
}

/// Alpha composite onto white — `make_view_bytes`'s paste(rgba, mask).
pub(crate) fn flatten_on_white(im: &image::DynamicImage) -> image::RgbImage {
    fn flat(rgba: &image::RgbaImage) -> image::RgbImage {
        let mut out = image::RgbImage::new(rgba.width(), rgba.height());
        for (o, p) in out.pixels_mut().zip(rgba.pixels()) {
            let a = p[3] as u32;
            let inv = 255 - a;
            for c in 0..3 {
                o[c] = ((p[c] as u32 * a + 255 * inv) / 255) as u8;
            }
        }
        out
    }
    match im {
        image::DynamicImage::ImageRgba8(b) => flat(b),
        _ => flat(&im.to_rgba8()),
    }
}

/// `im.thumbnail((bw, bh), LANCZOS)` — fit inside the box keeping aspect,
/// never upscale. `resize` shares `thumbnail`'s fit-in-box dimensions but
/// takes a filter: `thumbnail` itself is nearest-neighbour (one source
/// pixel per target), which aliases visibly on line art — Pillow uses
/// LANCZOS, so we do too.
fn thumbnail_box(im: image::DynamicImage, bw: u32, bh: u32) -> image::DynamicImage {
    if im.width() > bw || im.height() > bh {
        im.resize(bw, bh, image::imageops::FilterType::Lanczos3)
    } else {
        im
    }
}

/// Inside (w, w*4). Of a strip longer than that the top is shown at full
/// width: shrunk whole it would be a hairline that tells nothing.
fn thumb_of(im: image::DynamicImage, w: u32) -> image::DynamicImage {
    let most = im.width().saturating_mul(4);
    let im = if im.height() > most {
        im.crop_imm(0, 0, im.width(), most)
    } else {
        im
    };
    thumbnail_box(im, w, w.saturating_mul(4))
}

/// `make_thumbnail`: shrink inside (w, w*4) keeping aspect, never upscale,
/// JPEG q70.
fn make_thumb(data: &[u8], width: i64) -> Option<Vec<u8>> {
    let w = (width as u32).max(1);
    jpeg_encode(&thumb_of(load_oriented(data)?, w), JPEG_QUALITY)
}

/// `make_view_bytes`: ≤`max_width`-wide JPEG q85; alpha flatten onto
/// white, `L` kept grayscale (same mode rules as Pillow). `?w=` fast-tier
/// requests pass their clamped width; the default is `VIEW_MAX_WIDTH`.
fn make_view(data: &[u8], max_width: u32) -> Option<Vec<u8>> {
    let im = load_oriented(data)?;
    // Pillow resizes RGBA premultiplied — compositing onto white FIRST is
    // the same linear operation (flat = premult + (1-a)·white), avoids the
    // dark halo an unmultiplied resize leaves on transparent edges, and
    // resizes a 3-channel buffer instead of 4.
    let im = if im.color().has_alpha() {
        image::DynamicImage::ImageRgb8(flatten_on_white(&im))
    } else {
        im
    };
    let im = thumbnail_box(im, max_width, max_width.saturating_mul(4));
    jpeg_encode(&im, VIEW_JPEG_QUALITY)
}

/// `_store_thumb`: uniquely-named tmp sibling + atomic rename, then the
/// bounded namespace prune. Fail-open — a store error just means the next
/// request regenerates.
pub(crate) fn store_cached(dest: &Path, bytes: &[u8]) {
    let Some(dir) = dest.parent() else { return };
    if std::fs::create_dir_all(dir).is_err() {
        return;
    }
    // pid+nanos+seq — within one process the counter guarantees uniqueness
    // even when the clock can't (coarse resolution, NTP step-back). This
    // is what Python's os.urandom(6) suffix exists for: two same-dest
    // writers must never share a tmp name or one truncates under the
    // other and publishes a torn JPEG.
    static SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let seq = SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let tmp = dir.join(format!(
        ".{}.{}.{}.{}.tmp",
        dest.file_name().and_then(|n| n.to_str()).unwrap_or("x"),
        std::process::id(),
        nanos,
        seq
    ));
    if std::fs::write(&tmp, bytes).is_err() || std::fs::rename(&tmp, dest).is_err() {
        let _ = std::fs::remove_file(&tmp);
        return;
    }
    prune_dir(dir);
}

/// `prune_cache_dir`: evict oldest-mtime files back under the cap; every
/// error swallowed (eviction must never break serving). The cap is a
/// parameter like Python's so tests can exercise eviction cheaply.
fn prune_dir(dir: &Path) {
    prune_dir_cap(dir, THUMB_CACHE_MAX_FILES);
}

pub(crate) fn prune_dir_cap(dir: &Path, cap: usize) {
    let Ok(rd) = std::fs::read_dir(dir) else {
        return;
    };
    // Count via d_type first — a full-stat walk on every miss costs
    // cap×requests metadata calls (5000×100 tiles = 500k stats) when the
    // namespace is under the cap, which is almost always.
    let mut files = Vec::new();
    for e in rd.flatten() {
        if e.file_type().map(|t| t.is_file()).unwrap_or(false) {
            files.push(e);
        }
    }
    if files.len() <= cap {
        return;
    }
    let mut entries: Vec<(std::time::SystemTime, std::path::PathBuf)> = Vec::new();
    for e in files {
        let Ok(t) = e.metadata().and_then(|m| m.modified()) else {
            continue;
        };
        entries.push((t, e.path()));
    }
    entries.sort_by_key(|(t, _)| *t);
    let excess = entries.len().saturating_sub(cap);
    for (_, p) in entries.into_iter().take(excess) {
        let _ = std::fs::remove_file(p);
    }
}

// ── /thumb/{path}?w= ──────────────────────────────────────────────────────────

/// (etag, dest) derivation shared by the stat and generate paths — a
/// format change that touched only one side would have hits and misses
/// reading different cache files (permanent double-miss).
fn thumb_etag(mtime: f64, size: f64, width: i64, digest: &str) -> String {
    format!(
        "\"{}-{}-{width}-{}\"",
        fmt_mtime(mtime),
        fmt_mtime(size),
        &digest[..16]
    )
}

fn thumb_dest(cache: &Path, digest: &str, width: i64, is_svg: bool) -> std::path::PathBuf {
    let mut dest = cache
        .join("thumbs")
        .join(width.to_string())
        .join(format!("{digest}.jpg"));
    if is_svg {
        dest.set_extension("svg");
    }
    dest
}

fn view_etag(mtime: f64, size: f64, digest: &str) -> String {
    format!(
        "\"{}-{}-view-{}\"",
        fmt_mtime(mtime),
        fmt_mtime(size),
        &digest[..16]
    )
}

/// `handle_thumb` — stat fast path + shared-cache hit; a miss renders
/// in-process (SVG sources pass their bytes through like Pillow's
/// `_make_thumb_bytes`), falling back to proxy only when the source can't
/// be reached natively (rar/pdf) or the `image` crate can't decode it.
pub fn thumb(
    library: &Path,
    cache: &Path,
    path: &str,
    w: Option<&String>,
    headers: &HeaderMap,
) -> Response {
    // Dot-prefixed components are never listable — keep `.bookq-uploads`
    // staging unreadable here too (404 so it isn't discoverable).
    if has_dot_component(path) {
        return detail(StatusCode::NOT_FOUND, "File not found");
    }
    let width = normalize_width(w);
    let (mtime, size, key) = match stat_source(library, path) {
        Ok(x) => x,
        Err(res) => return res,
    };
    let is_svg = suffix_lower(Path::new(path)) == ".svg";
    let digest = sha1hex(&key);
    let etag = thumb_etag(mtime, size, width, &digest);
    if archive_not_modified(headers, &etag, mtime) {
        return not_modified();
    }
    let dest = thumb_dest(cache, &digest, width, is_svg);
    if !dest.is_file() {
        return generate_thumb(library, cache, path, width, is_svg, headers);
    }
    let body = match std::fs::read(&dest) {
        Ok(b) => b,
        Err(_) => return not_implemented("not implemented"),
    };
    media_response(
        body,
        if is_svg {
            "image/svg+xml"
        } else {
            "image/jpeg"
        },
        &etag,
        mtime,
        is_svg,
    )
}

/// `handle_thumb`'s miss path: `load_source_bytes` → re-derive etag/dest →
/// recheck the cache (a concurrent writer may have landed it) → render →
/// `_store_thumb`. SVG sources store/served as their original bytes.
fn generate_thumb(
    library: &Path,
    cache: &Path,
    path: &str,
    width: i64,
    is_svg: bool,
    headers: &HeaderMap,
) -> Response {
    if !is_svg && !native_decodable(path) {
        return not_implemented("not implemented"); // e.g. .tiff — decode would fail after the read
    }
    let Some((data, mtime, size, key)) = (match load_source_bytes(library, path) {
        Ok(x) => x,
        Err(res) => return res,
    }) else {
        return not_implemented("not implemented");
    };
    let digest = sha1hex(&key);
    let etag = thumb_etag(mtime, size, width, &digest);
    if archive_not_modified(headers, &etag, mtime) {
        return not_modified();
    }
    let dest = thumb_dest(cache, &digest, width, is_svg);
    let body = if dest.is_file() {
        match std::fs::read(&dest) {
            Ok(b) => b,
            Err(_) => return not_implemented("not implemented"),
        }
    } else {
        let made = if is_svg {
            Some(data)
        } else {
            let Ok(_permit) = GEN_PERMITS.blocking_acquire() else {
                return not_implemented("not implemented");
            };
            make_thumb(&data, width)
        };
        let Some(body) = made else {
            return not_implemented("not implemented");
        };
        store_cached(&dest, &body);
        body
    };
    media_response(
        body,
        if is_svg {
            "image/svg+xml"
        } else {
            "image/jpeg"
        },
        &etag,
        mtime,
        is_svg,
    )
}

// ── /view/{path} ──────────────────────────────────────────────────────────────

const VIEW_PASSTHROUGH: [(&str, &str); 4] = [
    (".jpg", "image/jpeg"),
    (".jpeg", "image/jpeg"),
    (".png", "image/png"),
    (".gif", "image/gif"),
];

/// `VIEW_WIDTH_MIN`/`VIEW_WIDTH_MAX` — Python `normalize_view_width`'s
/// clamps (`app/thumbs.py`): anything outside clamps rather than 422s so
/// odd clients degrade gracefully.
const VIEW_WIDTH_MIN: i64 = 240;
const VIEW_WIDTH_MAX: i64 = 4096;

/// `normalize_view_width` — `?w=` → clamped pixel width, or None when
/// absent/invalid. None keeps the historical behaviour (passthrough /
/// 2560 cap); a valid width forces the normalized branch so readers can
/// fetch a small fast-tier rendition of any source format (#440).
fn normalize_view_width(raw: Option<&String>) -> Option<u32> {
    // Python `int(raw)`: leading/trailing whitespace and `+` accepted;
    // floats/exponents rejected. Rust i64 parse matches that surface.
    let w: i64 = raw?.trim().parse().ok()?;
    Some(w.clamp(VIEW_WIDTH_MIN, VIEW_WIDTH_MAX) as u32)
}

fn view_etag_w(mtime: f64, size: f64, wtag: &str, digest: &str) -> String {
    format!(
        "\"{}-{}-view-{wtag}-{}\"",
        fmt_mtime(mtime),
        fmt_mtime(size),
        &digest[..16]
    )
}

/// `handle_view` — passthrough types serve original bytes natively;
/// normalized types hit the shared `view/` cache; misses render
/// in-process with upstream fallback. `?w=<px>` opts into the normalized
/// branch at that width — the fast-tier rendition mobile readers use
/// while flip-through is in flight (iOS `BookqAPI.swift`; #440).
pub fn view(
    library: &Path,
    cache: &Path,
    path: &str,
    w: Option<&String>,
    headers: &HeaderMap,
) -> Response {
    if has_dot_component(path) {
        return detail(StatusCode::NOT_FOUND, "File not found");
    }
    let suffix = suffix_lower(Path::new(path));
    let width = normalize_view_width(w);
    let passthrough = VIEW_PASSTHROUGH
        .iter()
        .find(|(s, _)| *s == suffix)
        .map(|(_, m)| *m);
    let is_svg = suffix == ".svg";
    // SVG scales natively in every client — never worth a re-encode, so
    // it passes through even when ?w= asks for a size. Passthrough types
    // also pass through ONLY with no valid w — ?w= is the fast-tier opt-in.
    if is_svg || (width.is_none() && passthrough.is_some()) {
        let Some((data, mtime, size, key)) = (match load_source_bytes(library, path) {
            Ok(x) => x,
            Err(res) => return res,
        }) else {
            return not_implemented("not implemented");
        };
        let digest = sha1hex(&key);
        let etag = view_etag(mtime, size, &digest);
        if archive_not_modified(headers, &etag, mtime) {
            return not_modified();
        }
        return media_response(
            data,
            if is_svg {
                "image/svg+xml"
            } else {
                passthrough.unwrap_or("image/jpeg")
            },
            &etag,
            mtime,
            is_svg,
        );
    }
    let (mtime, size, key) = match stat_source(library, path) {
        Ok(x) => x,
        Err(res) => return res,
    };
    // Width is part of the cache identity: the same source serves the
    // 2560 default rendition and any ?w= fast-tier size side by side.
    let cache_key = match width {
        Some(w) => format!("{key}|w{w}"),
        None => key,
    };
    let wtag = width.map_or("full".to_string(), |w| w.to_string());
    let digest = sha1hex(&cache_key);
    let etag = view_etag_w(mtime, size, &wtag, &digest);
    if archive_not_modified(headers, &etag, mtime) {
        return not_modified();
    }
    let dest = cache.join("view").join(format!("{digest}.jpg"));
    if !dest.is_file() {
        return generate_view(library, cache, path, width, headers);
    }
    let body = match std::fs::read(&dest) {
        Ok(b) => b,
        Err(_) => return not_implemented("not implemented"),
    };
    media_response(body, "image/jpeg", &etag, mtime, false)
}

/// `handle_view`'s normalized-format miss path: `load_source_bytes` →
/// re-derive etag/dest → recheck the cache → `make_view_bytes` →
/// `_store_thumb`. Sources only upstream can reach (rar/pdf) and decodes
/// the `image` crate can't handle still proxy.
fn generate_view(
    library: &Path,
    cache: &Path,
    path: &str,
    width: Option<u32>,
    headers: &HeaderMap,
) -> Response {
    if !native_decodable(path) {
        return not_implemented("not implemented"); // e.g. .tiff — decode would fail after the read
    }
    let Some((data, mtime, size, key)) = (match load_source_bytes(library, path) {
        Ok(x) => x,
        Err(res) => return res,
    }) else {
        return not_implemented("not implemented");
    };
    let cache_key = match width {
        Some(w) => format!("{key}|w{w}"),
        None => key,
    };
    let wtag = width.map_or("full".to_string(), |w| w.to_string());
    let digest = sha1hex(&cache_key);
    let etag = view_etag_w(mtime, size, &wtag, &digest);
    if archive_not_modified(headers, &etag, mtime) {
        return not_modified();
    }
    let dest = cache.join("view").join(format!("{digest}.jpg"));
    let body = if dest.is_file() {
        match std::fs::read(&dest) {
            Ok(b) => b,
            Err(_) => return not_implemented("not implemented"),
        }
    } else {
        let Ok(_permit) = GEN_PERMITS.blocking_acquire() else {
            return not_implemented("not implemented");
        };
        let Some(body) = make_view(&data, width.unwrap_or(VIEW_MAX_WIDTH)) else {
            return not_implemented("not implemented");
        };
        store_cached(&dest, &body);
        body
    };
    media_response(body, "image/jpeg", &etag, mtime, false)
}

// ── /api/v1/thumb-sprite ──────────────────────────────────────────────────────

/// `_raw_query_value` — first still-percent-encoded value of `key` in a
/// raw query string (latin-1 view; comma-containing names survive because
/// the CSV split happens before decoding).
fn raw_query_value(query_string: &str, key: &str) -> Option<String> {
    let mut value = None;
    for part in query_string.split('&') {
        let Some((k, v)) = part.split_once('=') else {
            continue;
        };
        if k == key && value.is_none() {
            value = Some(v.to_string());
        }
    }
    value
}

/// Python `urllib.parse.unquote(..., errors="replace")`.
pub(crate) fn unquote(s: &str) -> String {
    percent_encoding::percent_decode_str(s)
        .decode_utf8()
        .map(|c| c.into_owned())
        .unwrap_or_else(|_| {
            percent_encoding::percent_decode_str(s)
                .decode_utf8_lossy()
                .into_owned()
        })
}

/// `_parse_sprite_rows` — "3,3,3" → per-row counts (≤3 rows, 1..9 each).
fn parse_sprite_rows(raw: Option<&String>) -> Option<Vec<i64>> {
    let raw = raw?;
    if raw.is_empty() {
        return None;
    }
    let rows: Vec<i64> = raw
        .split(',')
        .map(|x| x.parse::<i64>())
        .collect::<Result<_, _>>()
        .ok()?;
    if rows.is_empty() || rows.len() > 3 || rows.iter().any(|r| !(1..=9).contains(r)) {
        return None;
    }
    Some(rows)
}

/// `_dir_sprite_name_bad` — traversal/absolute/null → bad cell.
fn dir_sprite_name_bad(name: &str) -> bool {
    name.is_empty()
        || name.starts_with('/')
        || name.split('/').any(|p| p == "..")
        || name.contains('\x00')
}

const SPRITE_GRAY: [u8; 3] = [128, 128, 128];

/// `make_thumbnail` without the JPEG round-trip: shrink inside (w, w*4).
fn thumb_resized(data: &[u8], width: i64) -> Option<image::DynamicImage> {
    let w = (width as u32).max(1);
    Some(thumb_of(load_oriented(data)?, w))
}

/// `compose_sprite` — horizontal 9-cell strip (`sprites/<cell>/`).
/// Each slot is `cell` px wide; height is the tallest thumb (aspect kept
/// per cell, never stretched). Failed cells stay `SPRITE_GRAY`.
fn compose_strip(thumbs: &[Option<image::DynamicImage>], cell: i64) -> Option<Vec<u8>> {
    let cell_u = (cell as u32).max(1);
    let mut decoded: Vec<Option<image::RgbImage>> = Vec::with_capacity(thumbs.len());
    let mut max_h: u32 = 0;
    for t in thumbs {
        match t {
            Some(im) => {
                let rgb = im.to_rgb8();
                max_h = max_h.max(rgb.height());
                decoded.push(Some(rgb));
            }
            None => decoded.push(None),
        }
    }
    let sheet_h = if max_h > 0 { max_h } else { cell_u };
    let sheet_w = (thumbs.len() as u32).saturating_mul(cell_u);
    if sheet_w == 0 {
        return None;
    }
    let mut sheet = image::RgbImage::from_pixel(sheet_w, sheet_h, image::Rgb(SPRITE_GRAY));
    for (i, thumb) in decoded.into_iter().enumerate() {
        if let Some(rgb) = thumb {
            let x = (i as u32).saturating_mul(cell_u);
            for (dx, dy, px) in rgb.enumerate_pixels() {
                if dy < sheet_h && x + dx < sheet_w {
                    sheet.put_pixel(x + dx, dy, *px);
                }
            }
        }
    }
    jpeg_encode(&image::DynamicImage::ImageRgb8(sheet), JPEG_QUALITY)
}

/// CSS `object-fit: cover` — fill the (tw, th) box, then center-crop.
/// Pillow's `ImageOps.fit(..., LANCZOS)` equivalent for the `rows` grid.
fn cover_fit(im: &image::DynamicImage, tw: u32, th: u32) -> Option<image::RgbImage> {
    let (w, h) = (im.width().max(1), im.height().max(1));
    let scale = (tw as f32 / w as f32).max(th as f32 / h as f32);
    let nw = ((w as f32 * scale).ceil() as u32).max(tw);
    let nh = ((h as f32 * scale).ceil() as u32).max(th);
    let resized = im.resize(nw, nh, image::imageops::FilterType::Lanczos3);
    let rgb = resized.to_rgb8();
    let x = (nw.saturating_sub(tw)) / 2;
    let y = (nh.saturating_sub(th)) / 2;
    let mut out = image::RgbImage::new(tw, th);
    for (dx, dy, px) in out.enumerate_pixels_mut() {
        *px = *rgb.get_pixel(x + dx, y + dy);
    }
    Some(out)
}

/// `compose_sprite_grid` — 2D sheet matching the DOM multi-thumb grid.
/// `size` is the `w`-class sheet dims (`SPRITE_GRID_DIMS`); each row shares
/// its height equally and each cell in a row shares the row width equally.
/// Returns (jpeg, ok-count); all-fail maps to 404 like the strip path.
fn compose_grid(
    cells: &[Option<Vec<u8>>],
    rows: &[i64],
    size: (i64, i64),
) -> Option<(Vec<u8>, usize)> {
    if rows.is_empty() {
        return None;
    }
    let (sheet_w, sheet_h) = ((size.0.max(1)) as u32, (size.1.max(1)) as u32);
    let mut sheet = image::RgbImage::from_pixel(sheet_w, sheet_h, image::Rgb(SPRITE_GRAY));
    let row_h = sheet_h / (rows.len() as u32).max(1);
    let mut idx = 0usize;
    let mut ok = 0usize;
    for (r, items) in rows.iter().enumerate() {
        let items_u = (*items).max(1) as u32;
        let cw = sheet_w / items_u.max(1);
        for c in 0..*items {
            if idx >= cells.len() {
                break;
            }
            let raw = cells[idx].as_ref();
            idx += 1;
            let Some(raw) = raw else { continue };
            let Some(im) = load_oriented(raw) else {
                continue;
            };
            let Some(fitted) = cover_fit(&im, cw.max(1), row_h.max(1)) else {
                continue;
            };
            let (ox, oy) = (c.max(0) as u32 * cw, r as u32 * row_h);
            for (dx, dy, px) in fitted.enumerate_pixels() {
                if ox + dx < sheet_w && oy + dy < sheet_h {
                    sheet.put_pixel(ox + dx, oy + dy, *px);
                }
            }
            ok += 1;
        }
    }
    let bytes = jpeg_encode(&image::DynamicImage::ImageRgb8(sheet), JPEG_QUALITY)?;
    Some((bytes, ok))
}

/// Sprite archive raw reads with ONE memoized open (Python opens once).
/// `None` per cell = gray (bad name, absent member, corrupt bytes).
/// Returns `None` (→ proxy whole sheet) when a present member cannot be
/// proven identical natively (unsupported compression/CRC) or the set
/// itself needs an external 7z (multipart RAR) answer 501 instead of a
/// wrong gray cell. `.tiff` cells and other decode-unknown formats also
/// decline to 501 (#532: no upstream; `.avif` is native since #563).
fn read_archive_sprite_cells(archive: &Path, names: &[String]) -> Option<Vec<Option<Vec<u8>>>> {
    if is_rar_path(archive) && bookq_core::rar_needs_external_7z(archive) {
        return None;
    }
    // Raw membership like Python's `set(zf.namelist())`: epub uses the raw
    // names (spine order would drop valid non-spine images).
    let suffix = suffix_lower(archive);
    let available: std::collections::HashSet<String> = if suffix == ".epub" {
        match bookq_core::open_archive(archive).and_then(|oa| oa.epub_raw()) {
            Some((raw, _)) => raw.into_iter().collect(),
            None => bookq_core::zip_names(archive)
                .unwrap_or_default()
                .into_iter()
                .collect(),
        }
    } else {
        crate::serve::list_archive_entries(archive)
            .into_iter()
            .collect()
    };
    let mut out = Vec::with_capacity(names.len());
    for name in names {
        if !is_image_entry(name) || !available.contains(name) {
            out.push(None);
            continue;
        }
        // Formats `image` cannot decode (e.g. .tiff) → whole-sheet 501.
        if !native_decodable(name) && suffix_lower(Path::new(name)) != ".svg" {
            return None;
        }
        match crate::serve::archive_read_entry(archive, name) {
            Some(b) => out.push(Some(b)),
            // Present in the listing but unreadable (unsupported
            // compression, CRC, solid-RAR walk failure): Python's
            // zipfile/7z may still read it — proxy, don't paint gray.
            None => return None,
        }
    }
    Some(out)
}

/// Dir-sprite raw reads (fail-open per cell like Python).
/// Returns `None` (→ proxy whole sheet) when any cell needs upstream-only
/// tooling (PDF page render, multipart RAR member, undecodable archive
/// member) or decodes `image` doesn't cover (`.tiff`).
fn load_dir_sprite_cells(
    library: &Path,
    folder: &str,
    names: &[String],
) -> Option<Vec<Option<Vec<u8>>>> {
    let mut out = Vec::with_capacity(names.len());
    for name in names {
        if dir_sprite_name_bad(name) {
            out.push(None);
            continue;
        }
        // Same conservative gate as the archive path: a present `.tiff`
        // cell `image` can't decode must 501, not gray.
        if !native_decodable(name) && suffix_lower(Path::new(name)) != ".svg" {
            // SVG grays in Python too (Pillow has no SVG decoder), so only
            // non-SVG undecodables force the proxy.
            if is_image_entry(name) {
                return None;
            }
            out.push(None);
            continue;
        }
        match load_source_bytes(library, &format!("{folder}/{name}")) {
            Ok(Some((data, _, _, _))) => out.push(Some(data)),
            // `Ok(None)` = needs an external decoder (PDF page,
            // multipart RAR, unsupported extraction): the whole sheet
            // declines so the route answers 501.
            Ok(None) => return None,
            // `Err` = per-entry guard failure (400/403/404) → gray cell.
            Err(_) => out.push(None),
        }
    }
    Some(out)
}

/// `handle_thumb_sprite` — validation + key → hit serve; miss renders native.
pub fn thumb_sprite(
    library: &Path,
    cache: &Path,
    q: &HashMap<String, String>,
    query_string: &str,
    headers: &HeaderMap,
) -> Response {
    let folder = q.get("folder").map(|s| s.as_str()).unwrap_or("");
    let cell = SPRITE_CELL_WIDTH;
    let rows = parse_sprite_rows(q.get("rows"));
    let grid_size = GRID_DIMS
        .iter()
        .find(|(w, _)| *w == normalize_width(q.get("w")))
        .map(|(_, s)| *s)
        .unwrap_or((480, 720));

    if folder.is_empty()
        || folder.starts_with('/')
        || folder.ends_with('/')
        || folder.contains('\x00')
        || has_dot_component(folder)
    {
        return detail(StatusCode::BAD_REQUEST, "Invalid sprite folder");
    }
    if folder.split('/').any(|p| p == "..") {
        return detail(StatusCode::BAD_REQUEST, "Invalid sprite folder");
    }
    let folder_path = library.join(folder);
    if !is_within(library, &folder_path) {
        return detail(StatusCode::FORBIDDEN, "Forbidden");
    }
    let Ok(folder_path) = realpath(&folder_path) else {
        return detail(StatusCode::NOT_FOUND, "File not found");
    };
    let is_archive = folder_path.is_file() && crate::serve::is_archive_file(&folder_path);
    let is_dir = folder_path.is_dir();
    if !folder_path.exists() {
        return detail(StatusCode::NOT_FOUND, "File not found");
    }
    if !is_archive && !is_dir {
        return detail(StatusCode::BAD_REQUEST, "Not an archive or directory");
    }

    let Some(raw_names) = raw_query_value(query_string, "names") else {
        return detail(StatusCode::BAD_REQUEST, "Missing names");
    };
    let names: Vec<String> = raw_names
        .split(',')
        .map(unquote)
        .filter(|n| !n.is_empty())
        .take(SPRITE_MAX_ENTRIES)
        .collect();
    if names.is_empty() {
        return detail(StatusCode::BAD_REQUEST, "Missing names");
    }

    let names_part = names.join("\x00");
    let rows_part = rows.as_ref().map(|r| {
        format!(
            "{}@{}x{}",
            r.iter()
                .map(|v| v.to_string())
                .collect::<Vec<_>>()
                .join("-"),
            grid_size.0,
            grid_size.1
        )
    });
    let rows_part = rows_part.as_deref().unwrap_or("");

    let (key, etag_mtime, etag_size) = if is_archive {
        let Some((mtime, size)) = stat_mtime_size(&folder_path) else {
            return detail(StatusCode::NOT_FOUND, "File not found");
        };
        (
            format!(
                "{}|{}|{}|{names_part}|{cell}|{rows_part}",
                folder_path.display(),
                py_float(mtime),
                size as u64
            ),
            mtime,
            size,
        )
    } else {
        // `_stat_dir_sprite_entries`: per-name stat keys, `bad:`/`miss:`
        // placeholders, max mtime.
        let mut keys: Vec<String> = Vec::new();
        let mut max_mtime = 0.0f64;
        for name in &names {
            if dir_sprite_name_bad(name) {
                keys.push(format!("bad:{name}"));
                continue;
            }
            match stat_source(library, &format!("{folder}/{name}")) {
                Ok((mtime, _size, skey)) => {
                    max_mtime = max_mtime.max(mtime);
                    keys.push(skey);
                }
                Err(_) => keys.push(format!("miss:{name}")),
            }
        }
        let entries_part = keys.join("\x00");
        (
            format!(
                "dir|{}|{names_part}|{entries_part}|{cell}|{rows_part}",
                folder_path.display()
            ),
            max_mtime.max(0.0),
            keys.len() as f64,
        )
    };

    let digest = sha1hex(&key);
    let etag = format!(
        "\"{}-{}-{cell}-s{}\"",
        fmt_mtime(etag_mtime),
        fmt_mtime(etag_size),
        &digest[..16]
    );
    if archive_not_modified(headers, &etag, etag_mtime) {
        return not_modified();
    }
    let dest = cache
        .join("sprites")
        .join(cell.to_string())
        .join(format!("{digest}.jpg"));
    if dest.is_file() {
        let body = match std::fs::read(&dest) {
            Ok(b) => b,
            Err(_) => return not_implemented("not implemented"),
        };
        return media_response(body, "image/jpeg", &etag, etag_mtime, false);
    }
    // ── miss: render in-process, same namespace/key as `thumbs.py` ──────
    let cells: Vec<Option<Vec<u8>>> = if is_archive {
        match read_archive_sprite_cells(&folder_path, &names) {
            Some(c) => c,
            None => return not_implemented("not implemented"),
        }
    } else {
        match load_dir_sprite_cells(library, folder, &names) {
            Some(c) => c,
            None => return not_implemented("not implemented"),
        }
    };
    if cells.iter().all(|c| c.is_none()) {
        return detail(StatusCode::NOT_FOUND, "File not found");
    }
    // A racing writer may have landed the sheet while sources loaded.
    if dest.is_file() {
        let body = match std::fs::read(&dest) {
            Ok(b) => b,
            Err(_) => return not_implemented("not implemented"),
        };
        return media_response(body, "image/jpeg", &etag, etag_mtime, false);
    }
    let Ok(_permit) = GEN_PERMITS.blocking_acquire() else {
        return not_implemented("not implemented");
    };
    let body: Vec<u8> = if let Some(r) = rows.as_ref() {
        match compose_grid(&cells, r, grid_size) {
            Some((sheet, 0)) => {
                let _ = sheet;
                return detail(StatusCode::NOT_FOUND, "File not found");
            }
            Some((sheet, _)) => sheet,
            None => return detail(StatusCode::NOT_FOUND, "File not found"),
        }
    } else {
        let mut thumbs: Vec<Option<image::DynamicImage>> = Vec::with_capacity(cells.len());
        let mut failed = 0usize;
        for raw in &cells {
            match raw {
                Some(b) => match thumb_resized(b, cell) {
                    Some(im) => thumbs.push(Some(im)),
                    None => {
                        thumbs.push(None);
                        failed += 1;
                    }
                },
                None => {
                    thumbs.push(None);
                    failed += 1;
                }
            }
        }
        if failed == cells.len() {
            return detail(StatusCode::NOT_FOUND, "File not found");
        }
        match compose_strip(&thumbs, cell) {
            Some(sheet) => sheet,
            None => return not_implemented("not implemented"),
        }
    };
    store_cached(&dest, &body);
    // A racing writer may have replaced dest mid-render; serve our bytes
    // (same key → same sheet geometry, pixel-approx contract).
    media_response(body, "image/jpeg", &etag, etag_mtime, false)
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use std::io::Cursor;

    fn png_rgb(w: u32, h: u32, px: [u8; 3]) -> Vec<u8> {
        let mut im = image::RgbImage::new(w, h);
        for p in im.pixels_mut() {
            *p = image::Rgb(px);
        }
        let mut out = Vec::new();
        image::DynamicImage::ImageRgb8(im)
            .write_to(&mut Cursor::new(&mut out), image::ImageFormat::Png)
            .unwrap();
        out
    }

    fn jpeg_dims(data: &[u8]) -> (u32, u32) {
        let d = image::load_from_memory(data).unwrap();
        (d.width(), d.height())
    }

    /// `make_thumb` shrinks inside (w, w*4) keeping aspect and emits JPEG.
    #[test]
    fn thumb_shrinks_to_width() {
        let src = png_rgb(1200, 900, [10, 200, 30]);
        let jpg = make_thumb(&src, 200).unwrap();
        assert_eq!(&jpg[..2], b"\xff\xd8");
        assert_eq!(jpeg_dims(&jpg), (200, 150));
    }

    /// A page made for scrolling, longer than 32,768 pixels.
    #[test]
    fn a_long_strip_can_be_shown() {
        let mut im = image::GrayImage::new(418, 45_144);
        im.put_pixel(0, 45_143, image::Luma([255]));
        let mut png = std::io::Cursor::new(Vec::new());
        image::DynamicImage::ImageLuma8(im)
            .write_to(&mut png, image::ImageFormat::Png)
            .unwrap();
        let png = png.into_inner();
        assert_eq!(load_oriented(&png).unwrap().height(), 45_144);
        assert_eq!(jpeg_dims(&make_thumb(&png, 200).unwrap()), (200, 800));
        // All of it, for whoever reads it in one piece.
        let (w, h) = jpeg_dims(&make_view(&png, VIEW_MAX_WIDTH).unwrap());
        assert!(h == 10_240 && w == 95, "{w}x{h}");
    }

    /// A small file that claims a gigantic picture is refused before any of
    /// it is allocated.
    #[test]
    fn a_decode_bomb_is_refused() {
        let mut png = png_rgb(1, 1, [0; 3]);
        png[16..20].copy_from_slice(&60_000u32.to_be_bytes());
        png[20..24].copy_from_slice(&60_000u32.to_be_bytes());
        let crc = crc32fast::hash(&png[12..29]);
        png[29..33].copy_from_slice(&crc.to_be_bytes());
        assert!(load_oriented(&png).is_none());
    }

    /// Small sources never upscale (Pillow `thumbnail` semantics).
    #[test]
    fn thumb_never_upscales() {
        let src = png_rgb(50, 40, [0, 0, 0]);
        let jpg = make_thumb(&src, 800).unwrap();
        assert_eq!(jpeg_dims(&jpg), (50, 40));
    }

    /// Undecodable bytes → None (caller proxies so Pillow can still 404).
    #[test]
    fn thumb_garbage_is_none() {
        assert!(make_thumb(b"not an image", 400).is_none());
    }

    /// `make_view` caps at 2560 wide and flattens alpha onto white.
    #[test]
    fn view_caps_and_flattens() {
        // 4000x3000 half-transparent red → ≤2560 wide, white-blended pixels.
        let mut im = image::RgbaImage::new(4000, 3000);
        for p in im.pixels_mut() {
            *p = image::Rgba([255, 0, 0, 128]);
        }
        let mut src = Vec::new();
        image::DynamicImage::ImageRgba8(im)
            .write_to(&mut Cursor::new(&mut src), image::ImageFormat::Png)
            .unwrap();
        let jpg = make_view(&src, VIEW_MAX_WIDTH).unwrap();
        let (w, h) = jpeg_dims(&jpg);
        assert_eq!((w, h), (2560, 1920));
        let decoded = image::load_from_memory(&jpg).unwrap().to_rgb8();
        let px = decoded.get_pixel(10, 10);
        // 255*0.5 red + 255*0.5 white → ~(255, 127, 127); jpeg chroma
        // subsampling can move G/B by a couple of LSBs.
        assert!((251..=255).contains(&px[0]));
        assert!((123..=131).contains(&px[1]));
        assert!((px[1] as i16 - px[2] as i16).abs() <= 2);
    }

    /// Lanczos, not nearest: a 1px checkerboard downscaled 2x must average
    /// to mid-grey — nearest sampling would alias to pure black/white.
    #[test]
    fn thumb_downscale_averages_not_samples() {
        let mut im = image::RgbImage::new(400, 400);
        for (x, y, p) in im.enumerate_pixels_mut() {
            *p = if (x + y) % 2 == 0 {
                image::Rgb([0, 0, 0])
            } else {
                image::Rgb([255, 255, 255])
            };
        }
        let mut src = Vec::new();
        image::DynamicImage::ImageRgb8(im)
            .write_to(&mut Cursor::new(&mut src), image::ImageFormat::Png)
            .unwrap();
        let jpg = make_thumb(&src, 200).unwrap();
        let decoded = image::load_from_memory(&jpg).unwrap().to_rgb8();
        let mean: u32 = decoded.pixels().map(|p| p[0] as u32).sum::<u32>()
            / (decoded.width() * decoded.height());
        assert!((100..=155).contains(&mean), "mean {mean} — not averaged");
    }

    /// `_store_thumb` + `prune_cache_dir`: atomic land, oldest-mtime evict.
    #[test]
    fn store_and_prune() {
        let dir = std::env::temp_dir().join(format!("bq-thumb-{}", std::process::id()));
        let ns = dir.join("thumbs/400");
        std::fs::create_dir_all(&ns).unwrap();
        let dest = ns.join("abc.jpg");
        store_cached(&dest, b"jpeg-bytes");
        assert_eq!(std::fs::read(&dest).unwrap(), b"jpeg-bytes");
        // Seed 6 old-mtime files (the fresh abc.jpg is newest) → prune to
        // 4 evicts the three oldest seeded names.
        let base = std::time::SystemTime::now() - std::time::Duration::from_secs(100_000);
        for i in 0..6 {
            let p = ns.join(format!("f{i}.jpg"));
            std::fs::write(&p, b"x").unwrap();
            set_mtime(&p, base + std::time::Duration::from_secs(i));
        }
        prune_dir_cap(&ns, 4);
        assert!(!ns.join("f0.jpg").exists());
        assert!(!ns.join("f1.jpg").exists());
        assert!(!ns.join("f2.jpg").exists());
        assert!(ns.join("f3.jpg").is_file());
        std::fs::remove_dir_all(&dir).ok();
    }

    fn set_mtime(p: &Path, t: std::time::SystemTime) {
        std::fs::File::options()
            .write(true)
            .open(p)
            .unwrap()
            .set_times(std::fs::FileTimes::new().set_modified(t))
            .unwrap();
    }

    // ── generate-path regressions (load → 304 → render → store) ─────────────

    fn tmp_dirs(tag: &str) -> (std::path::PathBuf, std::path::PathBuf) {
        let base = std::env::temp_dir().join(format!(
            "bq-gen-{tag}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let dl = base.join("dl");
        let cache = base.join("cache");
        std::fs::create_dir_all(&dl).unwrap();
        std::fs::create_dir_all(&cache).unwrap();
        // canonicalize: /var → /private/var on macOS, or is_within 403s.
        (dl.canonicalize().unwrap(), cache.canonicalize().unwrap())
    }

    fn status(r: &Response) -> StatusCode {
        r.status()
    }

    /// `/thumb` miss → render → land under thumbs/<w>/<digest>.jpg → a
    /// repeat request with If-None-Match answers 304.
    #[test]
    fn thumb_generate_caches_and_304s() {
        let (dl, cache) = tmp_dirs("t1");
        std::fs::write(dl.join("a.png"), png_rgb(800, 600, [9, 9, 9])).unwrap();
        let h = HeaderMap::new();
        let res = thumb(&dl, &cache, "a.png", None, &h);
        let r = res;
        assert_eq!(r.status(), StatusCode::OK);
        let etag = r
            .headers()
            .get(header::ETAG)
            .unwrap()
            .to_str()
            .unwrap()
            .to_string();
        let stored: Vec<_> = std::fs::read_dir(cache.join("thumbs/400"))
            .unwrap()
            .flatten()
            .collect();
        assert_eq!(stored.len(), 1);
        assert_eq!(stored[0].file_name().to_str().unwrap().len(), 44); // 40-hex + .jpg
        let mut h2 = HeaderMap::new();
        h2.insert(header::IF_NONE_MATCH, etag.parse().unwrap());
        assert_eq!(
            status(&thumb(&dl, &cache, "a.png", None, &h2)),
            StatusCode::NOT_MODIFIED
        );
        std::fs::remove_dir_all(dl.parent().unwrap()).ok();
    }

    /// SVG misses store the ORIGINAL bytes under a `.svg` dest (Pillow
    /// passthrough), not a re-rendered jpeg.
    #[test]
    fn thumb_svg_passthrough_stores_svg() {
        let (dl, cache) = tmp_dirs("t2");
        std::fs::write(dl.join("i.svg"), b"<svg xmlns=\"x\"/>").unwrap();
        let h = HeaderMap::new();
        let res = thumb(&dl, &cache, "i.svg", None, &h);
        let r = res;
        assert_eq!(r.status(), StatusCode::OK);
        assert_eq!(r.headers()[header::CONTENT_TYPE], "image/svg+xml");
        let stored: Vec<_> = std::fs::read_dir(cache.join("thumbs/400"))
            .unwrap()
            .flatten()
            .collect();
        assert!(stored[0].file_name().to_str().unwrap().ends_with(".svg"));
        std::fs::remove_dir_all(dl.parent().unwrap()).ok();
    }

    /// Extensions `image` can't decode answer 501 BEFORE the payload read
    /// (`.tiff`), while a decodable-but-broken name (`.avif` — native since
    /// #563) reaches the decoder and still 501s on the decode failure.
    #[test]
    fn thumb_undecodable_answers_501() {
        let (dl, cache) = tmp_dirs("t3");
        std::fs::write(dl.join("v.tiff"), b"garbage").unwrap();
        std::fs::write(dl.join("v.avif"), b"garbage").unwrap();
        std::fs::write(dl.join("x.png"), b"garbage").unwrap();
        let h = HeaderMap::new();
        assert_eq!(
            thumb(&dl, &cache, "v.tiff", None, &h).status(),
            StatusCode::NOT_IMPLEMENTED
        );
        assert_eq!(
            thumb(&dl, &cache, "v.avif", None, &h).status(),
            StatusCode::NOT_IMPLEMENTED
        );
        assert_eq!(
            thumb(&dl, &cache, "x.png", None, &h).status(),
            StatusCode::NOT_IMPLEMENTED
        );
        std::fs::remove_dir_all(dl.parent().unwrap()).ok();
    }

    /// Decode 契約 (#406, #563): gate 真理値表 — 共通集合のみ native、
    /// Python-only (tiff) と両側 unsupported (heic/heif/jxl) は 501.
    /// `NATIVE_DECODE` に形式を足したら `DECODE_*` と spec §7 も同時更新すること.
    #[test]
    fn decode_gate_truth_table() {
        for ext in [".jpg", ".jpeg", ".png", ".gif", ".webp", ".bmp", ".avif"] {
            assert!(native_decodable(&format!("p{ext}")), "{ext} native");
            assert!(
                !DECODE_PYTHON_ONLY.contains(&ext),
                "{ext} must not be python-only"
            );
            assert!(
                !DECODE_UNSUPPORTED_EXAMPLES.contains(&ext),
                "{ext} must not be unsupported"
            );
        }
        for ext in DECODE_PYTHON_ONLY {
            assert!(!native_decodable(&format!("p{ext}")), "{ext} proxies");
        }
        for ext in DECODE_UNSUPPORTED_EXAMPLES {
            assert!(!native_decodable(&format!("p{ext}")), "{ext} proxies");
        }
        // Case-insensitive: suffix_lower 前提.
        assert!(native_decodable("p.AVIF"));
        assert!(native_decodable("p.PNG"));
    }

    /// Python-only と両側 unsupported の拡張子は /thumb・/view ともに
    /// payload を読む前に 501 (#532: strangler proxy 撤去後は upstream が
    /// 決めない)。
    #[test]
    fn thumb_view_python_only_and_unsupported_501() {
        let (dl, cache) = tmp_dirs("t5");
        std::fs::write(dl.join("a.tiff"), b"garbage").unwrap();
        std::fs::write(dl.join("b.heic"), b"garbage").unwrap();
        std::fs::write(dl.join("c.jxl"), b"garbage").unwrap();
        let h = HeaderMap::new();
        for name in ["a.tiff", "b.heic", "c.jxl"] {
            assert_eq!(
                thumb(&dl, &cache, name, None, &h).status(),
                StatusCode::NOT_IMPLEMENTED,
                "{name} thumb"
            );
            assert_eq!(
                view(&dl, &cache, name, None, &h).status(),
                StatusCode::NOT_IMPLEMENTED,
                "{name} view"
            );
        }
        std::fs::remove_dir_all(dl.parent().unwrap()).ok();
    }

    /// #563: genuine AVIF decodes natively (mp4parse + dav1d via
    /// `avif-native`) — /thumb and /view both answer 200 + image/jpeg and
    /// cache the rendition. Fixture is a real Pillow-encoded 48x64 AVIF
    /// (tests/fixtures/ok-48x64.avif), not a renamed raster.
    #[test]
    fn avif_decodes_natively() {
        let (dl, cache) = tmp_dirs("av1");
        std::fs::write(
            dl.join("p.avif"),
            include_bytes!("../tests/fixtures/ok-48x64.avif"),
        )
        .unwrap();
        let h = HeaderMap::new();
        for res in [
            thumb(&dl, &cache, "p.avif", None, &h),
            view(&dl, &cache, "p.avif", None, &h),
        ] {
            assert_eq!(res.status(), StatusCode::OK);
            assert_eq!(res.headers()[header::CONTENT_TYPE], "image/jpeg");
        }
        std::fs::remove_dir_all(dl.parent().unwrap()).ok();
    }

    /// Every NATIVE_DECODE format really decodes end-to-end (#563): thumb
    /// → 200 JPEG; view honours each contract shape — original bytes for
    /// passthrough types (jpg/jpeg/png/gif), normalized JPEG for
    /// webp/bmp/avif, and `?w=` always normalizes to JPEG. Sources are
    /// encoded in-test by the same `image` build (avif has no encoder —
    /// the committed fixture stands in).
    #[test]
    fn native_formats_decode_end_to_end() {
        let (dl, cache) = tmp_dirs("nf");
        let h = HeaderMap::new();
        let w400 = "400".to_string();
        let mut im = image::RgbImage::new(48, 64);
        for p in im.pixels_mut() {
            *p = image::Rgb([12, 34, 56]);
        }
        let src = image::DynamicImage::ImageRgb8(im);
        // (name, encode format — None uses the AVIF fixture, /view no-w mime)
        let cases: &[(&str, Option<image::ImageFormat>, &str)] = &[
            ("p.jpg", Some(image::ImageFormat::Jpeg), "image/jpeg"),
            ("p.jpeg", Some(image::ImageFormat::Jpeg), "image/jpeg"),
            ("p.png", Some(image::ImageFormat::Png), "image/png"),
            ("p.gif", Some(image::ImageFormat::Gif), "image/gif"),
            ("p.webp", Some(image::ImageFormat::WebP), "image/jpeg"),
            ("p.bmp", Some(image::ImageFormat::Bmp), "image/jpeg"),
            ("p.avif", None, "image/jpeg"),
        ];
        for (name, fmt, view_mime) in cases {
            let bytes = match fmt {
                Some(f) => {
                    let mut out = Vec::new();
                    src.write_to(&mut Cursor::new(&mut out), *f)
                        .unwrap_or_else(|e| panic!("encode {name}: {e}"));
                    out
                }
                None => include_bytes!("../tests/fixtures/ok-48x64.avif").to_vec(),
            };
            std::fs::write(dl.join(name), &bytes).unwrap();
            for (res, want) in [
                (thumb(&dl, &cache, name, None, &h), "image/jpeg"),
                (view(&dl, &cache, name, None, &h), *view_mime),
                (view(&dl, &cache, name, Some(&w400), &h), "image/jpeg"),
            ] {
                assert_eq!(res.status(), StatusCode::OK, "{name}");
                assert_eq!(res.headers()[header::CONTENT_TYPE], want, "{name}");
            }
        }
        std::fs::remove_dir_all(dl.parent().unwrap()).ok();
    }

    /// #563: an AVIF member inside a zip decodes through the same path as
    /// a directory file — /thumb and /view answer 200 JPEG.
    #[test]
    fn archive_avif_member_decodes() {
        let (dl, cache) = tmp_dirs("a1");
        let entries: Vec<(&str, Vec<u8>)> = vec![(
            "p.avif",
            include_bytes!("../tests/fixtures/ok-48x64.avif").to_vec(),
        )];
        write_zip(&dl.join("book.zip"), &entries);
        let h = HeaderMap::new();
        for res in [
            thumb(&dl, &cache, "book.zip/p.avif", None, &h),
            view(&dl, &cache, "book.zip/p.avif", None, &h),
        ] {
            assert_eq!(res.status(), StatusCode::OK);
            assert_eq!(res.headers()[header::CONTENT_TYPE], "image/jpeg");
        }
        std::fs::remove_dir_all(dl.parent().unwrap()).ok();
    }

    /// An archive member we can't extract (unsupported compression, CRC
    /// failure, absent) answers 501 — there is no upstream zipfile/rarfile
    /// left to decide (#532).
    #[test]
    fn thumb_missing_archive_member_501() {
        let (dl, cache) = tmp_dirs("t4");
        std::fs::write(dl.join("book.cbz"), b"not a zip").unwrap();
        let h = HeaderMap::new();
        assert_eq!(
            thumb(&dl, &cache, "book.cbz/x.png", None, &h).status(),
            StatusCode::NOT_IMPLEMENTED
        );
        std::fs::remove_dir_all(dl.parent().unwrap()).ok();
    }

    /// `/view` normalized miss → jpeg under `view/` with the shared etag.
    #[test]
    fn view_generate_caches_jpeg() {
        let (dl, cache) = tmp_dirs("v1");
        let mut src = Vec::new();
        image::DynamicImage::ImageRgb8(image::RgbImage::from_pixel(64, 64, image::Rgb([1, 2, 3])))
            .write_to(&mut Cursor::new(&mut src), image::ImageFormat::Bmp)
            .unwrap();
        std::fs::write(dl.join("c.bmp"), src).unwrap();
        let h = HeaderMap::new();
        let res = view(&dl, &cache, "c.bmp", None, &h);
        let r = res;
        assert_eq!(r.status(), StatusCode::OK);
        assert_eq!(r.headers()[header::CONTENT_TYPE], "image/jpeg");
        assert_eq!(std::fs::read_dir(cache.join("view")).unwrap().count(), 1);
        std::fs::remove_dir_all(dl.parent().unwrap()).ok();
    }

    // ── #440: `/view?w=` fast-tier parity with `app/thumbs.py` ──────────

    fn body_vec(r: Response) -> (StatusCode, HeaderMap, Vec<u8>) {
        use http_body_util::BodyExt;
        let status = r.status();
        let headers = r.headers().clone();
        let bytes = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
            .block_on(r.into_body().collect())
            .unwrap()
            .to_bytes()
            .to_vec();
        (status, headers, bytes)
    }

    fn jpg_rgb(w: u32, h: u32, px: [u8; 3]) -> Vec<u8> {
        let mut out = Vec::new();
        image::DynamicImage::ImageRgb8(image::RgbImage::from_pixel(w, h, image::Rgb(px)))
            .write_to(&mut Cursor::new(&mut out), image::ImageFormat::Jpeg)
            .unwrap();
        out
    }

    /// `normalize_view_width` — Python's `int()`-then-clamp contract:
    /// absent/invalid → None, valid ints clamp into [240, 4096].
    #[test]
    fn view_width_normalizes_like_python() {
        let s = |v: &str| Some(v.to_string());
        assert_eq!(normalize_view_width(None), None);
        assert_eq!(normalize_view_width(s("400").as_ref()), Some(400));
        assert_eq!(normalize_view_width(s(" 400 ").as_ref()), Some(400)); // int() strips ws
        assert_eq!(normalize_view_width(s("+400").as_ref()), Some(400));
        assert_eq!(normalize_view_width(s("100").as_ref()), Some(240));
        assert_eq!(normalize_view_width(s("9999").as_ref()), Some(4096));
        for bad in ["", "abc", "400.5", "4e2", "0x10", "1_0"] {
            assert_eq!(
                normalize_view_width(s(bad).as_ref()),
                None,
                "{bad:?} invalid"
            );
        }
    }

    /// `?w=<valid>` forces the normalized branch even on passthrough
    /// formats: a JPEG source comes back re-encoded at the requested
    /// width with the width-tagged etag and a w-keyed cache file.
    #[test]
    fn view_w_forces_normalized_jpeg() {
        let (dl, cache) = tmp_dirs("vw1");
        std::fs::write(dl.join("p.jpg"), jpg_rgb(1200, 800, [30, 60, 90])).unwrap();
        let h = HeaderMap::new();
        let w400 = "400".to_string();
        let (status, headers, body) = body_vec(view(&dl, &cache, "p.jpg", Some(&w400), &h));
        assert_eq!(status, StatusCode::OK);
        assert_eq!(headers[header::CONTENT_TYPE], "image/jpeg");
        let etag = headers[header::ETAG].to_str().unwrap();
        assert!(
            etag.contains("-view-400-"),
            "etag {etag} carries the width tag"
        );
        assert_eq!(jpeg_dims(&body), (400, 267));
        std::fs::remove_dir_all(dl.parent().unwrap()).ok();
    }

    /// Absent or invalid `?w=` keeps passthrough formats on the
    /// original-bytes path — the untagged etag and byte-identical body.
    #[test]
    fn view_invalid_w_stays_passthrough() {
        let (dl, cache) = tmp_dirs("vw2");
        let src = jpg_rgb(1200, 800, [30, 60, 90]);
        std::fs::write(dl.join("p.jpg"), &src).unwrap();
        let (bad1, bad2) = ("abc".to_string(), "400.5".to_string());
        for w in [None, Some(&bad1), Some(&bad2)] {
            let (_status, headers, body) =
                body_vec(view(&dl, &cache, "p.jpg", w, &HeaderMap::new()));
            assert_eq!(headers[header::CONTENT_TYPE], "image/jpeg");
            let etag = headers[header::ETAG].to_str().unwrap();
            assert!(
                !etag.contains("-view-400-") && etag.matches('-').count() == 3,
                "passthrough etag {etag} has no width tag"
            );
            assert_eq!(body, src);
            assert!(
                !cache.join("view").exists(),
                "no rendition cached for {w:?}"
            );
        }
        std::fs::remove_dir_all(dl.parent().unwrap()).ok();
    }

    /// SVG passes through even with a valid `?w=` — it scales client-side.
    #[test]
    fn view_svg_passes_through_with_w() {
        let (dl, cache) = tmp_dirs("vw3");
        let svg = b"<svg xmlns=\"x\"/>";
        std::fs::write(dl.join("i.svg"), svg).unwrap();
        let w800 = "800".to_string();
        let (_status, headers, body) =
            body_vec(view(&dl, &cache, "i.svg", Some(&w800), &HeaderMap::new()));
        assert_eq!(headers[header::CONTENT_TYPE], "image/svg+xml");
        assert_eq!(body, svg);
        assert!(!cache.join("view").exists());
        std::fs::remove_dir_all(dl.parent().unwrap()).ok();
    }

    /// Each width is its own cache identity + etag, and the w-tagged etag
    /// answers If-None-Match with 304 — matching Python's `|w<width>`
    /// cache-key suffix and `-view-<wtag>-` etag segment.
    #[test]
    fn view_w_keys_cache_and_etag() {
        let (dl, cache) = tmp_dirs("vw4");
        std::fs::write(dl.join("p.png"), png_rgb(900, 600, [7, 7, 7])).unwrap();
        let (w400, w800) = ("400".to_string(), "800".to_string());
        let mut etags = Vec::new();
        for w in [&w400, &w800] {
            let r = view(&dl, &cache, "p.png", Some(w), &HeaderMap::new());
            etags.push(r.headers()[header::ETAG].to_str().unwrap().to_string());
        }
        assert_ne!(etags[0], etags[1], "widths must not share an etag");
        assert!(etags[0].contains("-view-400-") && etags[1].contains("-view-800-"));
        assert_eq!(
            std::fs::read_dir(cache.join("view")).unwrap().count(),
            2,
            "each width lands its own cache file"
        );
        // Conditional re-request on the w400 rendition → 304.
        let mut h = HeaderMap::new();
        h.insert(header::IF_NONE_MATCH, etags[0].parse().unwrap());
        let r = view(&dl, &cache, "p.png", Some(&w400), &h);
        assert_eq!(r.status(), StatusCode::NOT_MODIFIED);
        std::fs::remove_dir_all(dl.parent().unwrap()).ok();
    }

    /// Clamped widths tag the etag with the CLAMPED value (Python clamps
    /// before keying, so `w=100` and `w=240` share one rendition).
    #[test]
    fn view_w_clamps_before_keying() {
        let (dl, cache) = tmp_dirs("vw5");
        std::fs::write(dl.join("p.png"), png_rgb(900, 600, [7, 7, 7])).unwrap();
        let (w100, w240) = ("100".to_string(), "240".to_string());
        let r100 = view(&dl, &cache, "p.png", Some(&w100), &HeaderMap::new());
        let e100 = r100.headers()[header::ETAG].to_str().unwrap().to_string();
        assert!(
            e100.contains("-view-240-"),
            "etag {e100} carries the clamped width"
        );
        let r240 = view(&dl, &cache, "p.png", Some(&w240), &HeaderMap::new());
        assert_eq!(
            r240.headers()[header::ETAG].to_str().unwrap(),
            e100,
            "clamped inputs share the rendition"
        );
        assert_eq!(std::fs::read_dir(cache.join("view")).unwrap().count(), 1);
        std::fs::remove_dir_all(dl.parent().unwrap()).ok();
    }

    /// `make_view` honours a requested width: same 4x-height box, same
    /// q85 jpeg — only the bounding width changes.
    #[test]
    fn make_view_renders_requested_width() {
        let src = png_rgb(1200, 800, [11, 22, 33]);
        assert_eq!(jpeg_dims(&make_view(&src, 400).unwrap()), (400, 267));
        // Never upscale, same as Pillow `thumbnail`.
        assert_eq!(jpeg_dims(&make_view(&src, 4096).unwrap()), (1200, 800));
    }

    /// Premultiplied resize: a transparent→opaque boundary must composite
    /// to Pillow's (255,127,127), not the (191,127,127) dark halo an
    /// unmultiplied resize produces.
    #[test]
    fn view_alpha_premultiplies_before_resize() {
        let mut im = image::RgbaImage::new(4000, 20);
        for (x, _, p) in im.enumerate_pixels_mut() {
            *p = if x < 2000 {
                image::Rgba([0, 0, 0, 0])
            } else {
                image::Rgba([255, 0, 0, 255])
            };
        }
        let mut src = Vec::new();
        image::DynamicImage::ImageRgba8(im)
            .write_to(&mut Cursor::new(&mut src), image::ImageFormat::Png)
            .unwrap();
        let jpg = make_view(&src, VIEW_MAX_WIDTH).unwrap();
        let dec = image::load_from_memory(&jpg).unwrap().to_rgb8();
        // Lanczos ringing makes any single edge pixel unreliable — compare
        // the MEAN over the boundary band: flatten-first keeps red ~255,
        // unmultiplied-then-flatten drops it to ~191.
        let (w, h) = (dec.width(), dec.height());
        let (x0, x1) = (w * 19 / 40, w * 21 / 40);
        let mut sum = 0u64;
        for y in 0..h {
            for x in x0..x1 {
                sum += dec.get_pixel(x, y)[0] as u64;
            }
        }
        let mean_r = sum / ((x1 - x0) as u64 * h as u64);
        assert!(mean_r > 215, "boundary mean R {mean_r} — not premultiplied");
    }

    // ── sprite regressions (#404: 9-cell strip + rows grid, native miss) ──

    fn sprite_q(pairs: &[(&str, &str)]) -> HashMap<String, String> {
        pairs
            .iter()
            .map(|(k, v)| (k.to_string(), v.to_string()))
            .collect()
    }

    fn sprite_body(r: Response) -> Vec<u8> {
        use http_body_util::BodyExt;
        assert_eq!(r.status(), StatusCode::OK);
        let bytes = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
            .block_on(r.into_body().collect())
            .unwrap()
            .to_bytes()
            .to_vec();
        assert_eq!(&bytes[..2], b"\xff\xd8");
        bytes
    }

    pub(crate) fn write_zip<N: AsRef<[u8]>>(path: &Path, entries: &[(N, Vec<u8>)]) {
        // Minimal stored (no compression) ZIP — enough for the ported
        // central-directory reader; avoids a `zip` dev-dependency.
        use std::io::Write;
        let mut out = Vec::new();
        let mut central = Vec::new();
        let mut offsets: Vec<u64> = Vec::new();
        for (name, data) in entries {
            offsets.push(out.len() as u64);
            let crc = crc32fast::hash(data);
            let name = name.as_ref();
            let nlen = name.len() as u16;
            out.extend_from_slice(b"PK\x03\x04");
            out.extend_from_slice(&20u16.to_le_bytes()); // version needed
            out.extend_from_slice(&0u16.to_le_bytes()); // flags (UTF-8 off → cp437 names)
            out.extend_from_slice(&0u16.to_le_bytes()); // method: stored
            out.extend_from_slice(&0u16.to_le_bytes()); // time
            out.extend_from_slice(&0u16.to_le_bytes()); // date
            out.extend_from_slice(&crc.to_le_bytes());
            out.extend_from_slice(&(data.len() as u32).to_le_bytes());
            out.extend_from_slice(&(data.len() as u32).to_le_bytes());
            out.extend_from_slice(&nlen.to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes()); // extra len
            out.extend_from_slice(name);
            out.extend_from_slice(data);
        }
        let cd_start = out.len() as u64;
        let mut cd_len = 0u64;
        for ((name, data), off) in entries.iter().zip(offsets.iter()) {
            let crc = crc32fast::hash(&data);
            let name = name.as_ref();
            let nlen = name.len() as u16;
            let before = central.len();
            central.extend_from_slice(b"PK\x01\x02");
            central.extend_from_slice(&20u16.to_le_bytes()); // version made by
            central.extend_from_slice(&20u16.to_le_bytes()); // version needed
            central.extend_from_slice(&0u16.to_le_bytes()); // flags
            central.extend_from_slice(&0u16.to_le_bytes()); // method
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&crc.to_le_bytes());
            central.extend_from_slice(&(data.len() as u32).to_le_bytes());
            central.extend_from_slice(&(data.len() as u32).to_le_bytes());
            central.extend_from_slice(&nlen.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u16.to_le_bytes());
            central.extend_from_slice(&0u32.to_le_bytes()); // external attrs
            central.extend_from_slice(&(*off as u32).to_le_bytes());
            central.extend_from_slice(name);
            cd_len += (central.len() - before) as u64;
        }
        out.extend_from_slice(&central);
        out.extend_from_slice(b"PK\x05\x06");
        out.extend_from_slice(&0u16.to_le_bytes()); // disk no
        out.extend_from_slice(&0u16.to_le_bytes()); // cd disk
        out.extend_from_slice(&(entries.len() as u16).to_le_bytes());
        out.extend_from_slice(&(entries.len() as u16).to_le_bytes());
        out.extend_from_slice(&(cd_len as u32).to_le_bytes());
        out.extend_from_slice(&(cd_start as u32).to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes()); // comment len
        let mut f = std::fs::File::create(path).unwrap();
        f.write_all(&out).unwrap();
    }

    /// 9-cell strip: 3× 400x300 PNG → 600x150 JPEG (same as Python).
    #[test]
    fn sprite_strip_dims_match_python() {
        let (dl, cache) = tmp_dirs("s1");
        std::fs::write(dl.join("r.png"), png_rgb(400, 300, [255, 0, 0])).unwrap();
        std::fs::write(dl.join("g.png"), png_rgb(400, 300, [0, 255, 0])).unwrap();
        std::fs::write(dl.join("b.png"), png_rgb(400, 300, [0, 0, 255])).unwrap();
        let q = sprite_q(&[("folder", "."), ("names", "r.png,g.png,b.png")]);
        let out = thumb_sprite(
            &dl,
            &cache,
            &q,
            "names=r.png,g.png,b.png",
            &HeaderMap::new(),
        );
        let body = sprite_body(out);
        assert_eq!(jpeg_dims(&body), (600, 150));
        // `sprites/200/` namespace shared with `thumbs.py`.
        assert_eq!(
            std::fs::read_dir(cache.join("sprites/200"))
                .unwrap()
                .count(),
            1
        );
        std::fs::remove_dir_all(dl.parent().unwrap()).ok();
    }

    /// `rows=2,2` grid at w=400 → 480x720; w=200 → 240x360.
    #[test]
    fn sprite_grid_dims_follow_w_class() {
        for (w, expect) in [("400", (480, 720)), ("200", (240, 360))] {
            let (dl, cache) = tmp_dirs(&format!("sg{w}"));
            for (n, px) in [
                ("r.png", [255, 0, 0]),
                ("g.png", [0, 255, 0]),
                ("b.png", [0, 0, 255]),
                ("p.png", [255, 0, 255]),
            ] {
                std::fs::write(dl.join(n), png_rgb(400, 300, px)).unwrap();
            }
            let qs = format!("folder=.&names=r.png,g.png,b.png,p.png&rows=2,2&w={w}");
            let q = sprite_q(&[
                ("folder", "."),
                ("names", "r.png,g.png,b.png,p.png"),
                ("rows", "2,2"),
                ("w", w),
            ]);
            let out = thumb_sprite(&dl, &cache, &q, &qs, &HeaderMap::new());
            let body = sprite_body(out);
            let (sw, sh) = expect;
            assert_eq!((sw, sh), jpeg_dims(&body), "w={w}");
            // Row-major cell colors: r,g on row 0; b,p on row 1. Dims-only
            // asserts let compose_grid coordinate mutants survive (#582).
            let (cw, rh) = (sw / 2, sh / 2);
            assert_cell_color(sprite_px(&body, cw / 2, rh / 2), [255, 0, 0], "cell r");
            assert_cell_color(sprite_px(&body, cw + cw / 2, rh / 2), [0, 255, 0], "cell g");
            assert_cell_color(sprite_px(&body, cw / 2, rh + rh / 2), [0, 0, 255], "cell b");
            assert_cell_color(
                sprite_px(&body, cw + cw / 2, rh + rh / 2),
                [255, 0, 255],
                "cell p",
            );
            std::fs::remove_dir_all(dl.parent().unwrap()).ok();
        }
    }

    /// Archive folder composes natively; one bad entry grays, all-bad 404s.
    #[test]
    fn sprite_archive_native_and_fail_open() {
        let (dl, cache) = tmp_dirs("s2");
        let entries = [
            ("r.png", png_rgb(400, 300, [255, 0, 0])),
            ("g.png", png_rgb(400, 300, [0, 255, 0])),
        ];
        let refs: Vec<(&str, Vec<u8>)> = entries.iter().map(|(n, b)| (*n, b.clone())).collect();
        write_zip(&dl.join("work.zip"), &refs);
        let q = sprite_q(&[("folder", "work.zip"), ("names", "r.png,nope.png")]);
        let body = sprite_body(thumb_sprite(
            &dl,
            &cache,
            &q,
            "names=r.png,nope.png",
            &HeaderMap::new(),
        ));
        assert_eq!(jpeg_dims(&body), (400, 150));
        // Decoded cell keeps its color; the missing entry stays gray.
        assert_cell_color(sprite_px(&body, 100, 75), [255, 0, 0], "r.png cell");
        // Gray cell: right slot center is ~(128,128,128) ± JPEG tolerance.
        let dec = image::load_from_memory(&body).unwrap().to_rgb8();
        let px = dec.get_pixel(300, 75);
        assert!(
            px.0.iter().all(|v| (110..=146).contains(v)),
            "gray cell {px:?}"
        );
        let qbad = sprite_q(&[("folder", "work.zip"), ("names", "nope.png,nada.png")]);
        assert_eq!(
            status(&thumb_sprite(
                &dl,
                &cache,
                &qbad,
                "names=nope.png,nada.png",
                &HeaderMap::new()
            )),
            StatusCode::NOT_FOUND
        );
        std::fs::remove_dir_all(dl.parent().unwrap()).ok();
    }

    /// #563: an AVIF cell composes natively in both sprite paths —
    /// before, `.avif` was upstream-only and the whole sheet 501'd.
    #[test]
    fn sprite_avif_cell_composes() {
        let (dl, cache) = tmp_dirs("s4");
        std::fs::write(
            dl.join("p.avif"),
            include_bytes!("../tests/fixtures/ok-48x64.avif"),
        )
        .unwrap();
        std::fs::write(dl.join("r.png"), png_rgb(400, 300, [255, 0, 0])).unwrap();
        let q = sprite_q(&[("folder", "."), ("names", "r.png,p.avif")]);
        let out = thumb_sprite(&dl, &cache, &q, "names=r.png,p.avif", &HeaderMap::new());
        assert_eq!(status(&out), StatusCode::OK);
        let body = sprite_body(out);
        assert_eq!(jpeg_dims(&body), (400, 150));
        // The fixture is solid (200,61,59) at 48x64 — never upscaled, so
        // the thumb occupies only x∈[200,248), y∈[0,64) of its 200px
        // slot; everything else stays SPRITE_GRAY.
        assert_cell_color(sprite_px(&body, 224, 30), [200, 61, 59], "avif cell");
        assert_gray_cell(sprite_px(&body, 300, 30), "avif cell right of thumb");
        assert_gray_cell(sprite_px(&body, 224, 120), "avif cell below thumb");
        assert_cell_color(sprite_px(&body, 100, 75), [255, 0, 0], "png cell");
        std::fs::remove_dir_all(dl.parent().unwrap()).ok();
    }

    /// #563: same for an AVIF member inside a zip archive cell.
    #[test]
    fn sprite_archive_avif_cell_composes() {
        let (dl, cache) = tmp_dirs("s5");
        let entries: Vec<(&str, Vec<u8>)> = vec![
            (
                "p.avif",
                include_bytes!("../tests/fixtures/ok-48x64.avif").to_vec(),
            ),
            ("r.png", png_rgb(400, 300, [255, 0, 0])),
        ];
        write_zip(&dl.join("work.zip"), &entries);
        let q = sprite_q(&[("folder", "work.zip"), ("names", "p.avif,r.png")]);
        let out = thumb_sprite(&dl, &cache, &q, "names=p.avif,r.png", &HeaderMap::new());
        assert_eq!(status(&out), StatusCode::OK);
        let body = sprite_body(out);
        assert_eq!(jpeg_dims(&body), (400, 150));
        // avif thumb is 48x64 at the slot's top-left; the rest is gray.
        assert_cell_color(sprite_px(&body, 24, 30), [200, 61, 59], "avif cell");
        assert_gray_cell(sprite_px(&body, 100, 30), "avif cell right of thumb");
        assert_gray_cell(sprite_px(&body, 24, 120), "avif cell below thumb");
        assert_cell_color(sprite_px(&body, 300, 75), [255, 0, 0], "png cell");
        std::fs::remove_dir_all(dl.parent().unwrap()).ok();
    }

    /// Grid with only bad cells 404s; invalid `rows` falls back to strip.
    #[test]
    fn sprite_grid_all_bad_404s_and_bad_rows_falls_back() {
        let (dl, cache) = tmp_dirs("s3");
        std::fs::create_dir_all(dl.join("plain")).unwrap();
        std::fs::write(dl.join("plain/big.png"), png_rgb(400, 300, [9, 9, 9])).unwrap();
        let qbad = sprite_q(&[("folder", "plain"), ("names", "nope.png"), ("rows", "1")]);
        assert_eq!(
            status(&thumb_sprite(
                &dl,
                &cache,
                &qbad,
                "names=nope.png&rows=1",
                &HeaderMap::new()
            )),
            StatusCode::NOT_FOUND
        );
        std::fs::write(dl.join("r.png"), png_rgb(400, 300, [255, 0, 0])).unwrap();
        std::fs::write(dl.join("g.png"), png_rgb(400, 300, [0, 255, 0])).unwrap();
        let q = sprite_q(&[("folder", "."), ("names", "r.png,g.png"), ("rows", "x")]);
        let body = sprite_body(thumb_sprite(
            &dl,
            &cache,
            &q,
            "names=r.png,g.png&rows=x",
            &HeaderMap::new(),
        ));
        assert_eq!(jpeg_dims(&body), (400, 150));
        std::fs::remove_dir_all(dl.parent().unwrap()).ok();
    }

    // ── #582: mutation-survivor coverage ──────────────────────────────

    /// Sprite JPEG pixel probe — callers pick cell-interior coordinates.
    fn sprite_px(body: &[u8], x: u32, y: u32) -> [u8; 3] {
        let d = image::load_from_memory(body).unwrap().to_rgb8();
        let p = d.get_pixel(x, y).0;
        [p[0], p[1], p[2]]
    }

    /// ±40 per channel: uniform fills survive JPEG q75 easily, and the
    /// test colors differ by ≥127 so cells still discriminate.
    fn assert_cell_color(px: [u8; 3], want: [u8; 3], what: &str) {
        for (got, exp) in px.iter().zip(want.iter()) {
            assert!(
                (*got as i32 - *exp as i32).abs() <= 40,
                "{what}: got {px:?}, want ~{want:?}"
            );
        }
    }

    /// SPRITE_GRAY fallback cell (JPEG drift around 128).
    fn assert_gray_cell(px: [u8; 3], what: &str) {
        assert!(
            px.iter().all(|v| (110..=146).contains(v)),
            "{what}: got {px:?}, want SPRITE_GRAY ~128"
        );
    }

    /// Left/right two-tone PNG — `cover_fit` crop asserts need a
    /// non-uniform source; solid fills hide crop-offset mutants.
    fn png_split_lr(w: u32, h: u32, split: u32, left: [u8; 3], right: [u8; 3]) -> Vec<u8> {
        let mut im = image::RgbImage::new(w, h);
        for (x, _, p) in im.enumerate_pixels_mut() {
            *p = image::Rgb(if x < split { left } else { right });
        }
        let mut out = Vec::new();
        image::DynamicImage::ImageRgb8(im)
            .write_to(&mut Cursor::new(&mut out), image::ImageFormat::Png)
            .unwrap();
        out
    }

    /// Strip cells land left→right in `names` order, each keeping its
    /// source color — dims-only asserts let `compose_strip` coordinate
    /// mutants survive.
    #[test]
    fn sprite_strip_cells_keep_their_colors() {
        let (dl, cache) = tmp_dirs("sc1");
        std::fs::write(dl.join("r.png"), png_rgb(400, 300, [255, 0, 0])).unwrap();
        std::fs::write(dl.join("g.png"), png_rgb(400, 300, [0, 255, 0])).unwrap();
        std::fs::write(dl.join("b.png"), png_rgb(400, 300, [0, 0, 255])).unwrap();
        let q = sprite_q(&[("folder", "."), ("names", "r.png,g.png,b.png")]);
        let body = sprite_body(thumb_sprite(
            &dl,
            &cache,
            &q,
            "names=r.png,g.png,b.png",
            &HeaderMap::new(),
        ));
        assert_eq!(jpeg_dims(&body), (600, 150));
        // 200px slots, 150px tall: sample each cell center.
        assert_cell_color(sprite_px(&body, 100, 75), [255, 0, 0], "cell0 red");
        assert_cell_color(sprite_px(&body, 300, 75), [0, 255, 0], "cell1 green");
        assert_cell_color(sprite_px(&body, 500, 75), [0, 0, 255], "cell2 blue");
        std::fs::remove_dir_all(dl.parent().unwrap()).ok();
    }

    /// `cover_fit` center-crops: a left/right split source must show red
    /// left-of-center and blue right-of-center inside each grid cell.
    /// rows="2" → one row, two 240x720 cells on a 480x720 sheet.
    #[test]
    fn sprite_grid_center_crops_cells() {
        let (dl, cache) = tmp_dirs("sgc");
        // 400x300 split at x=200 → cover_fit scales to 960x720 and crops
        // x∈[360,600); the source boundary lands at cell dx=120.
        std::fs::write(
            dl.join("split.png"),
            png_split_lr(400, 300, 200, [255, 0, 0], [0, 0, 255]),
        )
        .unwrap();
        let q = sprite_q(&[
            ("folder", "."),
            ("names", "split.png,split.png"),
            ("rows", "2"),
        ]);
        let body = sprite_body(thumb_sprite(
            &dl,
            &cache,
            &q,
            "names=split.png,split.png&rows=2",
            &HeaderMap::new(),
        ));
        assert_eq!(jpeg_dims(&body), (480, 720));
        // Both cells: dx=60 → source x≈175 (red), dx=180 → ≈225 (blue).
        for (x0, tag) in [(0u32, "cell0"), (240u32, "cell1")] {
            assert_cell_color(sprite_px(&body, x0 + 60, 360), [255, 0, 0], tag);
            assert_cell_color(sprite_px(&body, x0 + 180, 360), [0, 0, 255], tag);
        }
        std::fs::remove_dir_all(dl.parent().unwrap()).ok();
    }

    /// `.svg` cells gray like Python (no rasterizer) — the `!= ".svg"`
    /// exemption must not flip to `==`, which would 501 the whole sheet.
    #[test]
    fn sprite_svg_cell_grays_in_dir_and_archive() {
        let svg = b"<svg xmlns=\"http://www.w3.org/2000/svg\"/>".to_vec();
        for (tag, archive) in [("dir", false), ("zip", true)] {
            let (dl, cache) = tmp_dirs(&format!("ssvg{tag}"));
            std::fs::write(dl.join("r.png"), png_rgb(400, 300, [255, 0, 0])).unwrap();
            let (folder, names) = if archive {
                let entries: Vec<(&str, Vec<u8>)> = vec![
                    ("r.png", png_rgb(400, 300, [255, 0, 0])),
                    ("icon.svg", svg.clone()),
                ];
                write_zip(&dl.join("work.zip"), &entries);
                ("work.zip", "r.png,icon.svg")
            } else {
                std::fs::write(dl.join("icon.svg"), &svg).unwrap();
                (".", "r.png,icon.svg")
            };
            let q = sprite_q(&[("folder", folder), ("names", names)]);
            let body = sprite_body(thumb_sprite(
                &dl,
                &cache,
                &q,
                &format!("names={names}"),
                &HeaderMap::new(),
            ));
            assert_eq!(jpeg_dims(&body), (400, 150), "{tag}");
            assert_cell_color(sprite_px(&body, 100, 75), [255, 0, 0], tag);
            assert_gray_cell(sprite_px(&body, 300, 75), tag);
            std::fs::remove_dir_all(dl.parent().unwrap()).ok();
        }
    }

    /// Present-but-corrupt cells count toward the all-fail 404 — the
    /// `failed` tally mutants (`*=`/`-=`) would paint an all-gray sheet.
    #[test]
    fn sprite_strip_corrupt_cells_count_toward_404() {
        let (dl, cache) = tmp_dirs("scc");
        std::fs::write(dl.join("bad1.png"), b"not a png").unwrap();
        std::fs::write(dl.join("bad2.png"), b"still not").unwrap();
        let q = sprite_q(&[("folder", "."), ("names", "bad1.png,bad2.png")]);
        assert_eq!(
            status(&thumb_sprite(
                &dl,
                &cache,
                &q,
                "names=bad1.png,bad2.png",
                &HeaderMap::new()
            )),
            StatusCode::NOT_FOUND
        );
        // Mixed: one good + one corrupt → 200, corrupt slot stays gray.
        std::fs::write(dl.join("r.png"), png_rgb(400, 300, [255, 0, 0])).unwrap();
        let q2 = sprite_q(&[("folder", "."), ("names", "r.png,bad1.png")]);
        let body = sprite_body(thumb_sprite(
            &dl,
            &cache,
            &q2,
            "names=r.png,bad1.png",
            &HeaderMap::new(),
        ));
        assert_cell_color(sprite_px(&body, 100, 75), [255, 0, 0], "good cell");
        assert_gray_cell(sprite_px(&body, 300, 75), "corrupt cell");
        std::fs::remove_dir_all(dl.parent().unwrap()).ok();
    }

    /// Folder/names validation matrix — every `||`→`&&` weakening must
    /// still 400 (or 404 for a missing path), not fall through to 403.
    #[test]
    fn sprite_folder_validation_matrix() {
        let (dl, cache) = tmp_dirs("sval");
        std::fs::write(dl.join("plain.txt"), b"x").unwrap();
        for (folder, qs, want) in [
            ("", "names=a.png", StatusCode::BAD_REQUEST),
            ("/abs", "names=a.png", StatusCode::BAD_REQUEST),
            ("trail/", "names=a.png", StatusCode::BAD_REQUEST),
            ("a\0b", "names=a.png", StatusCode::BAD_REQUEST),
            ("a/../b", "names=a.png", StatusCode::BAD_REQUEST),
            (".hidden", "names=a.png", StatusCode::BAD_REQUEST),
            ("..", "names=a.png", StatusCode::BAD_REQUEST),
            // Exists but is neither archive nor directory.
            ("plain.txt", "names=a.png", StatusCode::BAD_REQUEST),
            ("nope", "names=a.png", StatusCode::NOT_FOUND),
            // `names` is read from the raw query string, not the map.
            (".", "folder=.", StatusCode::BAD_REQUEST),
            (".", "names=", StatusCode::BAD_REQUEST),
        ] {
            let q = sprite_q(&[("folder", folder)]);
            assert_eq!(
                status(&thumb_sprite(&dl, &cache, &q, qs, &HeaderMap::new())),
                want,
                "folder={folder:?} qs={qs:?}"
            );
        }
        std::fs::remove_dir_all(dl.parent().unwrap()).ok();
    }

    /// Out-of-range `rows` falls back to the strip path — the
    /// `1..=9`/`len ≤ 3` bounds mutants must not accept them as grids.
    #[test]
    fn sprite_rows_out_of_range_falls_back_to_strip() {
        let (dl, cache) = tmp_dirs("srows");
        std::fs::write(dl.join("r.png"), png_rgb(400, 300, [255, 0, 0])).unwrap();
        std::fs::write(dl.join("g.png"), png_rgb(400, 300, [0, 255, 0])).unwrap();
        for rows in ["0", "10", "1,1,1,1", "2,0"] {
            let q = sprite_q(&[("folder", "."), ("names", "r.png,g.png"), ("rows", rows)]);
            let body = sprite_body(thumb_sprite(
                &dl,
                &cache,
                &q,
                &format!("names=r.png,g.png&rows={rows}"),
                &HeaderMap::new(),
            ));
            assert_eq!(jpeg_dims(&body), (400, 150), "rows={rows}");
        }
        std::fs::remove_dir_all(dl.parent().unwrap()).ok();
    }

    /// `flatten_on_white` blends by the actual alpha — α=128-only coverage
    /// let `255-a`→`255+a` and `/255`→`*255` mutants survive (#582).
    #[test]
    fn flatten_on_white_blends_by_alpha() {
        let mut im = image::RgbaImage::new(4, 1);
        for (p, v) in im.pixels_mut().zip([
            [200u8, 100, 50, 64],
            [10, 20, 30, 128],
            [255, 0, 0, 255],
            [0, 0, 0, 0],
        ]) {
            *p = image::Rgba(v);
        }
        let flat = flatten_on_white(&image::DynamicImage::ImageRgba8(im));
        let got: Vec<[u8; 3]> = flat.pixels().map(|p| [p[0], p[1], p[2]]).collect();
        // (p*a + 255*(255-a))/255, computed independently of the impl.
        assert_eq!(got[0], [241, 216, 203]); // a=64
        assert_eq!(got[1], [132, 137, 142]); // a=128
        assert_eq!(got[2], [255, 0, 0]); // a=255 → passthrough
        assert_eq!(got[3], [255, 255, 255]); // a=0 → white
    }

    /// `jpeg_encode` keeps L-mode sources grayscale — the Luma8/Luma16
    /// arms must not fall through to the RGB encoder.
    #[test]
    fn jpeg_encode_luma_stays_grayscale() {
        let l8 =
            image::DynamicImage::ImageLuma8(image::GrayImage::from_pixel(8, 8, image::Luma([77])));
        let jpg = jpeg_encode(&l8, 75).unwrap();
        assert_eq!(
            image::load_from_memory(&jpg).unwrap().color(),
            image::ColorType::L8
        );
        let l16buf: image::ImageBuffer<image::Luma<u16>, Vec<u16>> =
            image::ImageBuffer::from_pixel(8, 8, image::Luma([30000u16]));
        let l16 = image::DynamicImage::ImageLuma16(l16buf);
        let jpg16 = jpeg_encode(&l16, 75).unwrap();
        assert_eq!(jpeg_dims(&jpg16), (8, 8));
        assert_eq!(
            image::load_from_memory(&jpg16).unwrap().color(),
            image::ColorType::L8
        );
    }

    /// `thumbnail_box` passes through when the image already fits the
    /// box — an exact-fit source must not be re-resampled.
    #[test]
    fn thumbnail_box_exact_fit_passthrough() {
        let im = image::DynamicImage::ImageRgb8(image::RgbImage::from_pixel(
            200,
            100,
            image::Rgb([1, 2, 3]),
        ));
        let out = thumbnail_box(im, 200, 800);
        assert_eq!((out.width(), out.height()), (200, 100));
    }
}
