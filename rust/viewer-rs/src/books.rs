//! `GET /api/v1/works` and `GET /api/v1/book` — the library as a reader sees
//! it: works, their volumes, and the pages of one volume with what each page
//! tells about itself ([`crate::pages`]).
//!
//! Measuring a volume means decoding every page of it once. That runs in the
//! background, is kept on disk, and never holds up opening the book: the
//! response lists the pages at once and says `complete: false` until the
//! facts are in.

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use axum::body::{Body, Bytes};
use axum::extract::{Query, Request, State};
use axum::http::{header, HeaderMap, HeaderValue, Method, StatusCode};
use axum::response::Response;
use serde_json::{json, Value};
use tokio::sync::Notify;

use crate::folders::{ensure_tree_and_index_wait, CacheData};
use crate::pages::{self, Facts, Measured};
use crate::thumbs::sha1hex;
use crate::works::{self, Work};
use crate::{caller, method_not_allowed, serve, state, thumbs, tree, AppState};

/// Part of the cache stamp: bump when [`crate::pages`] measures differently
/// or the previews change.
const MEASURE_VERSION: u32 = 4;
/// Width of the preview made of every page while it is decoded anyway.
const PREVIEW_WIDTH: u32 = 240;
const PREVIEW_QUALITY: u8 = 60;
/// Volumes whose previews are kept (about 2 MB each).
const PREVIEWS_KEPT: usize = 500;
const INDEX_WAIT: Duration = Duration::from_secs(20);
const MEASURE_WAIT_MAX_MS: u64 = 25_000;

/// The works of one index generation, with what the shelf needs per book.
struct Shelf {
    works: Vec<Work>,
    /// Same order as `works`.
    bodies: Vec<Value>,
    /// Book path → its place in `works`.
    book_at: HashMap<String, (usize, usize)>,
}

/// One volume being measured. `pages` fills in as workers get to them, each
/// with its preview (empty when the page could not be read).
struct Job {
    pages: Mutex<Vec<Option<(Measured, Vec<u8>)>>>,
    finished: AtomicBool,
    progress: Notify,
}

#[derive(Default)]
pub struct Books {
    shelf: Mutex<Option<(Arc<CacheData>, Arc<Shelf>)>>,
    jobs: Mutex<HashMap<String, Arc<Job>>>,
}

/// Volumes measured at the same time; each one uses a few threads itself.
static MEASURING: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(2);

fn version(path: &Path) -> Option<String> {
    let m = std::fs::metadata(path).ok()?;
    let nanos = m
        .modified()
        .ok()?
        .duration_since(std::time::UNIX_EPOCH)
        .ok()?
        .as_nanos();
    Some(format!("{:x}-{:x}", (nanos / 1_000_000) as u64, m.len()))
}

/// The version of one page's bytes. A page inside an archive changes when the
/// archive does.
fn page_version(library: &Path, part: &str, name: &str) -> String {
    let path = format!("{part}/{name}");
    match serve::resolve_archive(library, &path) {
        Some((archive, _)) => version(&archive),
        None => version(&library.join(&path)),
    }
    .unwrap_or_default()
}

impl Shelf {
    fn build(library: &Path, data: &CacheData) -> Self {
        let works = works::resolve(&data.fs, &data.tree, |path| {
            std::fs::metadata(library.join(path)).is_ok_and(|m| m.is_file() && m.len() == 0)
        });
        // Hiding works on whole top-level entries of the tree; a node's name
        // may span several folders.
        let roots: HashSet<&str> = data
            .tree
            .iter()
            .filter_map(tree::Node::as_folder)
            .map(|f| &*f.name)
            .collect();
        let root_of = |path: &str| {
            path.match_indices('/')
                .map(|(i, _)| &path[..i])
                .chain([path])
                .find(|p| roots.contains(p))
                .map(str::to_string)
        };
        let mut book_at = HashMap::new();
        let mut bodies = Vec::with_capacity(works.len());
        for (wi, w) in works.iter().enumerate() {
            let mut work_roots: Vec<String> = Vec::new();
            let mut books = Vec::with_capacity(w.books.len());
            for (bi, b) in w.books.iter().enumerate() {
                book_at.insert(b.path.clone(), (wi, bi));
                if let Some(r) = root_of(&b.path) {
                    if !work_roots.contains(&r) {
                        work_roots.push(r);
                    }
                }
                let (part, name) = b
                    .parts
                    .iter()
                    .find_map(|p| {
                        Some((
                            p.path.as_str(),
                            b.cover.strip_prefix(&p.path)?.strip_prefix('/')?,
                        ))
                    })
                    .unwrap_or(("", &b.cover));
                let mut body = json!({
                    "path": b.path,
                    "label": b.label,
                    "kind": b.kind.as_str(),
                    "pages": b.pages,
                    "cover": b.cover,
                    "v": page_version(library, part, name),
                    "added": works::arrived(library, b),
                });
                if let Some(of) = &b.of {
                    body["of"] = json!(of);
                }
                // A volume that is one folder needs no list of its parts.
                if b.parts.len() != 1 || b.parts[0].path != b.path {
                    body["parts"] = parts_json(b);
                }
                books.push(body);
            }
            bodies.push(json!({
                "id": w.id,
                "title": w.title,
                "author": w.author,
                "folder": w.folder,
                "roots": work_roots,
                "books": books,
            }));
        }
        Shelf {
            works,
            bodies,
            book_at,
        }
    }
}

fn parts_json(b: &works::Book) -> Value {
    b.parts
        .iter()
        .map(|p| json!({"path": p.path, "title": p.title, "pages": p.pages}))
        .collect()
}

impl Books {
    async fn shelf(&self, st: &AppState) -> Option<Arc<Shelf>> {
        let data = tokio::time::timeout(
            INDEX_WAIT,
            ensure_tree_and_index_wait(&st.index, &st.library),
        )
        .await
        .ok()
        .flatten()?;
        if let Some((of, shelf)) = &*self.shelf.lock().unwrap() {
            if Arc::ptr_eq(of, &data) {
                return Some(shelf.clone());
            }
        }
        let library = st.library.clone();
        let index = data.clone();
        let shelf = tokio::task::spawn_blocking(move || Arc::new(Shelf::build(&library, &index)))
            .await
            .ok()?;
        *self.shelf.lock().unwrap() = Some((data, shelf.clone()));
        Some(shelf)
    }
}

fn unavailable(what: &str) -> Response {
    let mut res = state::detail(StatusCode::SERVICE_UNAVAILABLE, what);
    res.headers_mut()
        .insert(header::RETRY_AFTER, HeaderValue::from_static("2"));
    res
}

/// 200 with a strong tag over the body, or 304.
fn tagged(body: String, headers: &HeaderMap) -> Response {
    let etag = format!("\"{}\"", &sha1hex(&body)[..24]);
    tagged_as(etag, Bytes::from(body), headers)
}

fn tagged_as(etag: String, body: Bytes, headers: &HeaderMap) -> Response {
    let unchanged = headers
        .get(header::IF_NONE_MATCH)
        .and_then(|v| v.to_str().ok())
        .is_some_and(|v| v.trim() == etag);
    let mut res = Response::new(if unchanged {
        Body::empty()
    } else {
        Body::from(body)
    });
    if unchanged {
        *res.status_mut() = StatusCode::NOT_MODIFIED;
    }
    let h = res.headers_mut();
    h.insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static("application/json"),
    );
    h.insert(
        header::CACHE_CONTROL,
        HeaderValue::from_static("private, no-cache"),
    );
    if let Ok(v) = HeaderValue::from_str(&etag) {
        h.insert(header::ETAG, v);
    }
    res
}

fn query(req: &Request<Body>) -> HashMap<String, String> {
    Query::<HashMap<String, String>>::try_from_uri(req.uri())
        .map(|q| q.0)
        .unwrap_or_default()
}

/// `GET /api/v1/works[?hidden=only]`
pub async fn works(State(st): State<AppState>, req: Request<Body>) -> Response {
    if req.method() != Method::GET {
        return method_not_allowed("GET");
    }
    if caller(&st, req.headers()).is_none() {
        return state::detail(StatusCode::UNAUTHORIZED, "authentication required");
    }
    let hidden_only = match query(&req).get("hidden").map(String::as_str) {
        None => false,
        Some("only") => true,
        Some(_) => return state::unprocessable("hidden", "enum", "expected 'only'"),
    };
    let headers = req.headers().clone();
    let Some(shelf) = st.books.shelf(&st).await else {
        return unavailable("library tree unavailable");
    };
    let store = st.visibility.clone();
    let hidden = tokio::task::spawn_blocking(move || store.read(state::GLOBAL_USER_KEY))
        .await
        .ok()
        .and_then(Result::ok);
    // Not knowing what is hidden is no reason to show it.
    let Some(hidden) = hidden else {
        return unavailable("visibility store unavailable");
    };
    let is_hidden = |w: &Work| {
        w.books
            .iter()
            .all(|b| state::covered_by_roots(&b.path, &hidden.hidden_roots))
    };
    let list: Vec<&Value> = shelf
        .works
        .iter()
        .zip(&shelf.bodies)
        .filter(|(w, _)| is_hidden(w) == hidden_only)
        .map(|(_, body)| body)
        .collect();
    let body = serde_json::to_string(&json!({"works": list})).unwrap_or_default();
    serve::maybe_gzip(&headers, tagged(body, &headers), true).await
}

struct PageRef {
    part: String,
    name: String,
    v: String,
}

/// The book a request names, its pages, and how long to wait for its facts.
struct Asked {
    shelf: Arc<Shelf>,
    at: (usize, usize),
    path: String,
    refs: Arc<Vec<PageRef>>,
    wait: Duration,
}

async fn asked(st: &AppState, req: Request<Body>) -> Result<Asked, Response> {
    if req.method() != Method::GET {
        return Err(method_not_allowed("GET"));
    }
    if caller(st, req.headers()).is_none() {
        return Err(state::detail(
            StatusCode::UNAUTHORIZED,
            "authentication required",
        ));
    }
    let q = query(&req);
    drop(req);
    let Some(path) = q.get("path").cloned() else {
        return Err(state::unprocessable("path", "missing", "Field required"));
    };
    let wait = match q.get("wait").map(|w| w.parse::<u64>()) {
        None => 0,
        Some(Ok(ms)) if ms <= MEASURE_WAIT_MAX_MS => ms,
        Some(_) => {
            return Err(state::unprocessable(
                "wait",
                "int_parsing",
                "expected milliseconds",
            ))
        }
    };
    let Some(shelf) = st.books.shelf(st).await else {
        return Err(unavailable("library tree unavailable"));
    };
    let Some(&at) = shelf.book_at.get(&path) else {
        return Err(state::detail(StatusCode::NOT_FOUND, "no such book"));
    };
    let library = st.library.clone();
    let list_from = shelf.clone();
    let listed = tokio::task::spawn_blocking(move || {
        let mut refs = Vec::new();
        for part in &list_from.works[at.0].books[at.1].parts {
            for name in serve::page_names(&library, &part.path)? {
                refs.push(PageRef {
                    v: page_version(&library, &part.path, &name),
                    part: part.path.clone(),
                    name,
                });
            }
        }
        Ok::<_, Response>(refs)
    })
    .await;
    let refs = match listed {
        Ok(Ok(refs)) if !refs.is_empty() => Arc::new(refs),
        Ok(Err(refused)) => return Err(refused),
        _ => return Err(state::detail(StatusCode::NOT_FOUND, "no such book")),
    };
    Ok(Asked {
        shelf,
        at,
        path,
        refs,
        wait: Duration::from_millis(wait),
    })
}

/// `GET /api/v1/book-previews?path=&wait=` — a small picture of every page in
/// one response: a reader who outruns the network still sees where they are.
///
/// Little-endian `u32` page count, that many `u32` byte lengths, then the
/// JPEGs back to back in page order. A page that cannot be read has length 0.
pub async fn previews(State(st): State<AppState>, req: Request<Body>) -> Response {
    let headers = req.headers().clone();
    let a = match asked(&st, req).await {
        Ok(a) => a,
        Err(refused) => return refused,
    };
    let kept = st.previews_file(&a.path);
    let (_, complete) = st.facts(&a.path, a.refs.clone(), a.wait).await;
    let stamp = stamp(&a.refs);
    let body = if complete {
        tokio::task::spawn_blocking(move || std::fs::read(kept).ok())
            .await
            .ok()
            .flatten()
            .and_then(|b| b.strip_prefix(stamp.as_bytes()).map(<[u8]>::to_vec))
    } else {
        None
    };
    let Some(body) = body else {
        let mut res = state::detail(StatusCode::ACCEPTED, "previews are being made");
        res.headers_mut()
            .insert(header::RETRY_AFTER, HeaderValue::from_static("2"));
        return res;
    };
    let etag = format!("\"p-{}\"", &sha1hex(&stamp)[..24]);
    let mut res = tagged_as(etag, Bytes::from(body), &headers);
    res.headers_mut().insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static("application/octet-stream"),
    );
    res
}

/// `GET /api/v1/book?path=&wait=`
pub async fn book(State(st): State<AppState>, req: Request<Body>) -> Response {
    let headers = req.headers().clone();
    let Asked {
        shelf,
        at: (wi, bi),
        path,
        refs,
        wait,
    } = match asked(&st, req).await {
        Ok(a) => a,
        Err(refused) => return refused,
    };
    let (facts, complete) = st.facts(&path, refs.clone(), wait).await;

    let w = &shelf.works[wi];
    let b = &w.books[bi];
    let mut counts: HashMap<&str, usize> = HashMap::new();
    for r in refs.iter() {
        *counts.entry(&r.part).or_default() += 1;
    }
    let parts: Vec<Value> = b
        .parts
        .iter()
        .map(|p| json!({"path": p.path, "title": p.title, "pages": counts.get(p.path.as_str()).unwrap_or(&0)}))
        .collect();
    let pages: Vec<Value> = refs
        .iter()
        .zip(&facts)
        .map(|(r, f)| page_json(r, f.as_ref()))
        .collect();
    let body = json!({
        "path": b.path,
        "work": w.id,
        "label": b.label,
        "kind": b.kind.as_str(),
        "complete": complete,
        "parts": parts,
        "pages": pages,
    });
    let body = serde_json::to_string(&body).unwrap_or_default();
    serve::maybe_gzip(&headers, tagged(body, &headers), true).await
}

/// Anything the page has nothing to say about is left out.
fn page_json(r: &PageRef, facts: Option<&Facts>) -> Value {
    let mut v = json!({"n": r.name, "v": r.v});
    let Some(f) = facts else { return v };
    if f.w == 0 {
        return v;
    }
    v["w"] = json!(f.w);
    v["h"] = json!(f.h);
    if f.trim.iter().any(|&t| t > 0.0) {
        v["trim"] = json!(f.trim.map(tidy));
    }
    if f.lean != 0.0 {
        v["lean"] = json!(tidy(f.lean));
    }
    if f.join != 0.0 {
        v["join"] = json!(tidy(f.join));
    }
    if !f.cuts.is_empty() {
        v["cuts"] = f.cuts.iter().map(|&c| tidy_cut(c, f)).collect();
    }
    v
}

/// Three decimals, without the tail an `f32` grows when widened.
fn tidy(v: f32) -> f64 {
    (v as f64 * 1000.0).round() / 1000.0
}

/// A thousandth of a long strip is a finger's width on screen.
fn tidy_cut(v: f32, f: &Facts) -> f64 {
    let n = if pages::is_strip(f.w, f.h) {
        100_000.0
    } else {
        1000.0
    };
    (v as f64 * n).round() / n
}

/// Names and versions of the pages, and how they were measured.
fn stamp(refs: &[PageRef]) -> String {
    let mut all = format!("m{MEASURE_VERSION}");
    for r in refs {
        all.push_str(&format!("\0{}/{}\0{}", r.part, r.name, r.v));
    }
    sha1hex(&all)
}

impl AppState {
    fn previews_file(&self, book: &str) -> PathBuf {
        self.thumb_cache
            .join("previews")
            .join(format!("{}.bin", sha1hex(book)))
    }

    /// Facts for every page, as far as they are known after `wait`.
    async fn facts(
        &self,
        book: &str,
        refs: Arc<Vec<PageRef>>,
        wait: Duration,
    ) -> (Vec<Option<Facts>>, bool) {
        let stamp = stamp(&refs);
        let kept = self
            .thumb_cache
            .join("books")
            .join(format!("{}.json", sha1hex(book)));
        if let Some(done) = load(kept.clone(), stamp.clone(), refs.len()).await {
            return (done.into_iter().map(Some).collect(), true);
        }
        let (job, mine) = {
            let mut jobs = self.books.jobs.lock().unwrap();
            match jobs.get(&stamp) {
                Some(job) => (job.clone(), false),
                None => {
                    let job = Arc::new(Job {
                        pages: Mutex::new((0..refs.len()).map(|_| None).collect()),
                        finished: AtomicBool::new(false),
                        progress: Notify::new(),
                    });
                    jobs.insert(stamp.clone(), job.clone());
                    (job, true)
                }
            }
        };
        if mine {
            let (books, job, library) = (self.books.clone(), job.clone(), self.library.clone());
            let previews = self.previews_file(book);
            tokio::spawn(async move {
                let _permit = MEASURING.acquire().await;
                let run = job.clone();
                let saved = stamp.clone();
                let _ = tokio::task::spawn_blocking(move || {
                    measure_all(&library, &refs, &run);
                    save_previews(&previews, &saved, &run);
                    save(&kept, &saved, &known(&run));
                })
                .await;
                job.finished.store(true, Ordering::Release);
                job.progress.notify_waiters();
                books.jobs.lock().unwrap().remove(&stamp);
            });
        }
        let deadline = tokio::time::Instant::now() + wait;
        loop {
            let news = job.progress.notified();
            tokio::pin!(news);
            news.as_mut().enable();
            if job.finished.load(Ordering::Acquire) {
                return (known(&job), true);
            }
            if tokio::time::timeout_at(deadline, news).await.is_err() {
                return (known(&job), false);
            }
        }
    }
}

/// What the workers have so far, with each page compared to the next.
fn known(job: &Job) -> Vec<Option<Facts>> {
    let pages = job.pages.lock().unwrap();
    (0..pages.len())
        .map(|i| {
            let (this, _) = pages[i].as_ref()?;
            let mut facts = this.facts.clone();
            if let Some(Some((next, _))) = pages.get(i + 1) {
                facts.join = pages::join(this, next);
            }
            Some(facts)
        })
        .collect()
}

fn measure_all(library: &Path, refs: &[PageRef], job: &Job) {
    let in_rar = refs.iter().any(|r| {
        serve::resolve_archive(library, &format!("{}/{}", r.part, r.name))
            .is_some_and(|(a, _)| serve::is_rar_path(&a))
    });
    // Every entry of a solid RAR unpacks all the ones before it; more hands
    // would only repeat that work side by side.
    let hands = if in_rar {
        1
    } else {
        std::thread::available_parallelism()
            .map_or(2, |n| n.get() / 2)
            .clamp(1, 6)
    };
    let next = AtomicUsize::new(0);
    std::thread::scope(|scope| {
        for _ in 0..hands {
            scope.spawn(|| loop {
                let i = next.fetch_add(1, Ordering::Relaxed);
                let Some(r) = refs.get(i) else { return };
                let measured = measure(library, r);
                job.pages.lock().unwrap()[i] = Some(measured);
            });
        }
    });
}

fn measure(library: &Path, r: &PageRef) -> (Measured, Vec<u8>) {
    let path = format!("{}/{}", r.part, r.name);
    let image = thumbs::native_decodable(&r.name)
        .then(|| thumbs::load_source_bytes(library, &path).ok().flatten())
        .flatten()
        .and_then(|(bytes, ..)| {
            // One broken page must not take the volume's facts with it.
            std::panic::catch_unwind(|| thumbs::load_oriented(&bytes))
                .ok()
                .flatten()
        });
    let Some(im) = image else {
        return (Measured::unknown(), Vec::new());
    };
    std::panic::catch_unwind(|| (pages::measure(&im), preview(&im))).unwrap_or_else(|_| {
        let mut m = Measured::unknown();
        (m.facts.w, m.facts.h) = (im.width(), im.height());
        (m, Vec::new())
    })
}

fn preview(im: &image::DynamicImage) -> Vec<u8> {
    // Averages every source pixel, which is what line art needs at this size.
    // A double page is shown as wide as two.
    let width = PREVIEW_WIDTH * if im.width() > im.height() { 2 } else { 1 };
    let (width, height) = if pages::is_strip(im.width(), im.height()) {
        // Read at full width, so that is what counts; at most a megapixel, and
        // no higher than a phone can draw in one piece.
        let aspect = im.width() as f32 / im.height() as f32;
        let width = (1e6 * aspect)
            .sqrt()
            .min(16_000.0 * aspect)
            .min(width as f32);
        (width.max(1.0) as u32, u32::MAX)
    } else {
        (width, PREVIEW_WIDTH * 4)
    };
    let small = if im.width() > width {
        &im.thumbnail(width, height)
    } else {
        im
    };
    if small.color().has_alpha() {
        let flat = image::DynamicImage::ImageRgb8(thumbs::flatten_on_white(small));
        return thumbs::jpeg_encode(&flat, PREVIEW_QUALITY).unwrap_or_default();
    }
    thumbs::jpeg_encode(small, PREVIEW_QUALITY).unwrap_or_default()
}

fn save_previews(path: &Path, stamp: &str, job: &Job) {
    let pages = job.pages.lock().unwrap();
    let of = |p: &'_ Option<(Measured, Vec<u8>)>| p.as_ref().map_or(0, |(_, jpeg)| jpeg.len());
    let mut out = Vec::with_capacity(pages.iter().map(|p| of(p) + 4).sum::<usize>() + 64);
    out.extend_from_slice(stamp.as_bytes());
    out.extend_from_slice(&(pages.len() as u32).to_le_bytes());
    for p in pages.iter() {
        out.extend_from_slice(&(of(p) as u32).to_le_bytes());
    }
    for (_, jpeg) in pages.iter().flatten() {
        out.extend_from_slice(jpeg);
    }
    drop(pages);
    thumbs::store_cached(path, &out);
    if let Some(dir) = path.parent() {
        thumbs::prune_dir_cap(dir, PREVIEWS_KEPT);
    }
}

async fn load(path: PathBuf, stamp: String, pages: usize) -> Option<Vec<Facts>> {
    tokio::task::spawn_blocking(move || {
        let mut kept: Value = serde_json::from_slice(&std::fs::read(&path).ok()?).ok()?;
        if kept["stamp"] != stamp.as_str() {
            return None;
        }
        let facts: Vec<Facts> = serde_json::from_value(kept["pages"].take()).ok()?;
        (facts.len() == pages).then_some(facts)
    })
    .await
    .ok()
    .flatten()
}

fn save(path: &Path, stamp: &str, facts: &[Option<Facts>]) {
    let facts: Vec<Facts> = facts
        .iter()
        .map(|f| f.clone().unwrap_or_default())
        .collect();
    if let Ok(body) = serde_json::to_vec(&json!({"stamp": stamp, "pages": facts})) {
        thumbs::store_cached(path, &body);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_long_strip_keeps_a_readable_width() {
        let small = |w, h| {
            let jpeg = preview(&image::DynamicImage::new_luma8(w, h));
            let im = image::load_from_memory(&jpeg).unwrap();
            (im.width(), im.height())
        };
        assert_eq!(small(1000, 1422), (240, 341));
        assert_eq!(small(2000, 1422), (480, 341));
        assert_eq!(small(836, 5680), (240, 1631));
        let (w, h) = small(836, 45_144);
        assert!(w > 130 && w * h <= 1_010_000, "{w}x{h}");
        assert!(small(100, 60_000).1 <= 16_384);
    }

    #[test]
    fn a_page_says_only_what_it_knows() {
        let r = PageRef {
            part: "潮風/第1巻".into(),
            name: "001.jpg".into(),
            v: "a-1".into(),
        };
        assert_eq!(page_json(&r, None), json!({"n": "001.jpg", "v": "a-1"}));
        assert_eq!(
            page_json(&r, Some(&Facts::default())),
            json!({"n": "001.jpg", "v": "a-1"})
        );
        let f = Facts {
            w: 1125,
            h: 1600,
            trim: [0.05, 0.0, 0.1, 0.0],
            lean: -1.1,
            join: 0.0,
            cuts: vec![0.33],
        };
        assert_eq!(
            page_json(&r, Some(&f)),
            json!({"n": "001.jpg", "v": "a-1", "w": 1125, "h": 1600,
                   "trim": [0.05, 0.0, 0.1, 0.0], "lean": -1.1, "cuts": [0.33]})
        );
    }
}
