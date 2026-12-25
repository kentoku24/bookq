//! `GET /api/v1/works` and `GET /api/v1/book` — the library as a reader sees
//! it: works, their volumes, and the pages of one volume with what each page
//! tells about itself ([`crate::pages`]).
//!
//! Measuring a volume means decoding every page of it once. That runs in the
//! background, is kept on disk, and never holds up opening the book: the
//! response lists the pages at once and says `complete: false` until the
//! facts are in. The volume somebody is waiting for goes first ([`Line`]).

use std::borrow::Cow;
use std::cmp::Reverse;
use std::collections::{HashMap, HashSet, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use axum::body::{Body, Bytes};
use axum::extract::{Query, Request, State};
use axum::http::{header, HeaderMap, HeaderValue, Method, StatusCode};
use axum::response::Response;
use serde_json::{json, Value};
use tokio::sync::{Notify, Semaphore};

use crate::folders::{ensure_tree_and_index_wait, CacheData, IndexState};
use crate::pages::{self, Facts, Measured};
use crate::thumbs::sha1hex;
use crate::works::{self, Book, Work};
use crate::{caller, method_not_allowed, serve, state, thumbs, tree, AppState};

/// Part of the cache stamp: bump when [`crate::pages`] measures differently
/// or the previews change.
const MEASURE_VERSION: u32 = 5;
/// Width of the preview made of every page while it is decoded anyway.
const PREVIEW_WIDTH: u32 = 240;
const PREVIEW_QUALITY: u8 = 60;
/// Volumes whose previews are kept (about 2 MB each).
const PREVIEWS_KEPT: usize = 500;
/// Volumes measured at the same time; each one uses a few threads itself.
const AT_ONCE: usize = 2;
/// Volumes that are answered from memory because the disk would not take them.
const UNSAVED_KEPT: usize = 8;
/// How long a volume with pages that could not be read is left alone. Every request
/// in between is answered with what there is.
const UNREAD_KEPT: Duration = Duration::from_secs(60);
const INDEX_WAIT: Duration = Duration::from_secs(20);
const MEASURE_WAIT_MAX_MS: u64 = 25_000;

/// The works of one index generation, with what the shelf needs per book.
struct Shelf {
    works: Vec<Work>,
    /// Same order as `works`.
    bodies: Vec<Value>,
    /// The top-level entries each work lies in; same order again.
    roots: Vec<Vec<String>>,
    /// Book path → its place in `works`.
    book_at: HashMap<String, (usize, usize)>,
    /// Every folder of the tree, and whether it lists pages itself.
    folders: HashMap<String, bool>,
    /// What could not be read when the index was made.
    unread: HashSet<PathBuf>,
    /// Whether the library was there. If not, nothing is known of the age of its files.
    is_whole: bool,
}

/// What is known of a page once somebody has looked at it.
struct Seen {
    measured: Measured,
    /// Empty when there is nothing to show.
    preview: Vec<u8>,
    /// Its bytes were not to be had. That may pass.
    is_unread: bool,
}

/// One volume to be measured. `pages` fills in as workers get to them.
struct Job {
    stamp: String,
    refs: Arc<Vec<PageRef>>,
    facts_file: PathBuf,
    previews_file: PathBuf,
    pages: Mutex<Vec<Option<Seen>>>,
    /// When to do it over because some pages could not be read.
    again: Mutex<Option<Instant>>,
    finished: AtomicBool,
    progress: Notify,
}

/// Does a job, and says whether the disk took what came of it.
type Task = Box<dyn FnOnce(&Job) -> bool + Send>;

/// Who waits for a job; the last of these goes first.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
enum Waiting {
    /// Nobody: a client went through its list.
    Nobody,
    /// Somebody wants the small pictures. The app also asks for those of every
    /// volume it keeps, so this must not hold up a reader.
    ForPreviews,
    /// Somebody wants to read it.
    ForFacts,
}

/// The jobs nobody has begun yet, in the order they came.
struct Line<T> {
    jobs: Vec<(String, (Waiting, u64), T)>,
    asked: u64,
}

impl<T> Default for Line<T> {
    fn default() -> Self {
        Self {
            jobs: Vec::new(),
            asked: 0,
        }
    }
}

impl<T> Line<T> {
    fn join(&mut self, key: &str, job: T) {
        self.jobs.push((key.to_string(), (Waiting::Nobody, 0), job));
    }

    /// Somebody asks for a job, perhaps again. Those begun already are not here.
    fn ask(&mut self, key: &str, waiting: Waiting) {
        if waiting == Waiting::Nobody {
            return;
        }
        self.asked += 1;
        if let Some((_, rank, _)) = self.jobs.iter_mut().find(|(k, ..)| k == key) {
            *rank = (waiting, self.asked).max(*rank);
        }
    }

    /// The one asked for last among those waited for, else the oldest.
    fn next(&mut self) -> Option<T> {
        let first = (0..self.jobs.len()).min_by_key(|&i| Reverse(self.jobs[i].1))?;
        Some(self.jobs.remove(first).2)
    }
}

#[derive(Default)]
struct Jobs {
    /// Those in line, those being done, and the `unsaved` ones, by stamp.
    all: HashMap<String, Arc<Job>>,
    line: Line<(Arc<Job>, Task)>,
    /// Done, but the disk would not take the result, or some pages could not be read.
    /// Doing them over with every request would not help; the oldest makes room.
    unsaved: VecDeque<String>,
}

impl Jobs {
    fn get(&mut self, stamp: &str) -> Option<Arc<Job>> {
        let job = self.all.get(stamp)?.clone();
        let again = *job.again.lock().unwrap();
        if again.is_some_and(|at| at <= Instant::now()) {
            self.all.remove(stamp);
            self.unsaved.retain(|s| s != stamp);
            return None;
        }
        Some(job)
    }
}

pub struct Books {
    shelf: Mutex<Option<(Arc<CacheData>, Arc<Shelf>)>>,
    jobs: Mutex<Jobs>,
    turns: Semaphore,
}

impl Default for Books {
    fn default() -> Self {
        Self {
            shelf: Mutex::default(),
            jobs: Mutex::default(),
            turns: Semaphore::new(AT_ONCE),
        }
    }
}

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
        let was_there = is_there(library);
        let unread: HashSet<PathBuf> = data.unread.iter().cloned().collect();
        let works = works::resolve(&data.fs, &data.tree, |path| {
            let file = library.join(path);
            // Left out, it would be a book that has never been.
            unread.contains(&file)
                || std::fs::metadata(file).is_ok_and(|m| m.is_file() && m.len() == 0)
        });
        // Hiding works on whole top-level entries of the tree; a node's name
        // may span several folders.
        let roots: HashSet<&str> = data
            .tree
            .iter()
            .filter_map(tree::Node::as_folder)
            .map(|f| &*f.name)
            .collect();
        let roots: Vec<Vec<String>> = works.iter().map(|w| roots_of(&w.books, &roots)).collect();
        let mut folders = HashMap::new();
        collect_folders(&data.tree, "", &mut folders);
        let mut book_at = HashMap::new();
        let mut bodies = Vec::with_capacity(works.len());
        for (wi, w) in works.iter().enumerate() {
            let mut books = Vec::with_capacity(w.books.len());
            for (bi, b) in w.books.iter().enumerate() {
                book_at.insert(b.path.clone(), (wi, bi));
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
                if b.parts.len() != 1 || listed_at(&folders, &b.parts[0].path) != b.path {
                    let parts = b.parts.iter().map(|p| part_json(&folders, p, p.pages));
                    body["parts"] = parts.collect();
                }
                books.push(body);
            }
            bodies.push(json!({
                "id": w.id,
                "title": w.title,
                "author": w.author,
                "folder": w.folder,
                "roots": roots[wi],
                "books": books,
            }));
        }
        Shelf {
            works,
            bodies,
            roots,
            book_at,
            folders,
            unread,
            is_whole: was_there && is_there(library),
        }
    }

    /// The works without their hidden volumes, or with nothing else. A work is
    /// told by all of its volumes, so that hiding some changes neither its id
    /// nor its title. Which copy of a volume is read is decided among those
    /// that are listed.
    fn list(&self, hidden: &[String], only_hidden: bool) -> Vec<Cow<'_, Value>> {
        let hidden: HashSet<&str> = hidden.iter().map(String::as_str).collect();
        let is_listed = |b: &Book| {
            let is_hidden = |p: &works::Part| on_the_way(&p.path).any(|p| hidden.contains(p));
            b.parts.iter().all(is_hidden) == only_hidden
        };
        let mut list = Vec::new();
        for (i, w) in self.works.iter().enumerate() {
            let listed = w.books.iter().filter(|b| is_listed(b)).count();
            if listed == 0 {
                continue;
            }
            if listed == w.books.len() && !only_hidden {
                list.push(Cow::Borrowed(&self.bodies[i]));
                continue;
            }
            let mut some = w.clone();
            some.books.retain(is_listed);
            works::settle(&mut some);
            let own = self.roots[i].iter().map(String::as_str).collect();
            let roots = if only_hidden { &hidden } else { &own };
            let mut body = self.bodies[i].clone();
            body["books"] = some.books.iter().map(|b| self.placed(b)).collect();
            body["roots"] = json!(roots_of(&some.books, roots));
            list.push(Cow::Owned(body));
        }
        list
    }

    /// A book of the shelf, placed anew among fewer others.
    fn placed(&self, b: &Book) -> Value {
        let (wi, bi) = self.book_at[&b.path];
        let mut body = self.bodies[wi]["books"][bi].clone();
        body["label"] = json!(b.label);
        body["kind"] = json!(b.kind.as_str());
        if let Some(body) = body.as_object_mut() {
            body.remove("of");
            body.extend(b.of.as_ref().map(|of| ("of".to_string(), json!(of))));
        }
        body
    }
}

/// The folders `path` lies in, outermost first, and itself.
fn on_the_way(path: &str) -> impl Iterator<Item = &str> {
    let above = path.match_indices('/').map(|(i, _)| &path[..i]);
    above.chain([path])
}

/// Those of `roots` that `books` lie in. A volume may be spread over several: in
/// a library of nothing else its chapters are what lies at the top.
fn roots_of<'a>(books: impl IntoIterator<Item = &'a Book>, roots: &HashSet<&str>) -> Vec<String> {
    let mut found: Vec<String> = Vec::new();
    for part in books.into_iter().flat_map(|b| &b.parts) {
        for root in on_the_way(&part.path).filter(|p| roots.contains(p)) {
            if !found.iter().any(|f| f == root) {
                found.push(root.to_string());
            }
        }
    }
    found
}

/// Whether the library is there to have lost anything: a mount point is empty while its
/// drive is away.
fn is_there(library: &Path) -> bool {
    let is_visible = |e: std::fs::DirEntry| !e.file_name().as_encoded_bytes().starts_with(b".");
    std::fs::read_dir(library).is_ok_and(|all| all.flatten().any(is_visible))
}

fn collect_folders(nodes: &[tree::Node], parent: &str, out: &mut HashMap<String, bool>) {
    for f in nodes.iter().filter_map(tree::Node::as_folder) {
        let path = match parent {
            "" => f.name.to_string(),
            _ => format!("{parent}/{}", f.name),
        };
        collect_folders(&f.children, &path, out);
        let has_pages = f.children.iter().any(|c| !c.is_folder());
        out.insert(path, has_pages);
    }
}

/// The folder under which the tree lists the pages of a part: `第1巻` for those in
/// `第1巻/scan`, when that is all there is. Whoever browses the tree keeps the place
/// in a book there, so that is the path clients are told.
fn listed_at<'a>(folders: &HashMap<String, bool>, part: &'a str) -> &'a str {
    if folders.contains_key(part) {
        return part;
    }
    let outer = on_the_way(part).filter(|p| folders.get(*p) == Some(&true));
    outer.last().unwrap_or(part)
}

fn part_json(folders: &HashMap<String, bool>, p: &works::Part, pages: usize) -> Value {
    json!({"path": listed_at(folders, &p.path), "title": p.title, "pages": pages})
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
        let kept = self.shelf.lock().unwrap().clone();
        if let Some((_, shelf)) = kept.filter(|(of, _)| Arc::ptr_eq(of, &data)) {
            // The index stays the same when the library is back.
            let library = st.library.clone();
            let is_back = move || is_there(&library);
            if shelf.is_whole || !tokio::task::spawn_blocking(is_back).await.ok()? {
                return Some(shelf);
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

/// The answer for what is in a file that could not be read for the index. Its
/// chapters are not known before that is made again, and a place in it goes by them.
fn unread(index: &Arc<IndexState>, library: &Path, file: &Path) -> Response {
    if !serve::is_closed(file) {
        index.schedule_refresh(library);
    }
    unavailable("a chapter cannot be read just now")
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
    let list = shelf.list(&hidden.hidden_roots, hidden_only);
    let body = serde_json::to_string(&json!({"works": list})).unwrap_or_default();
    serve::maybe_gzip(&headers, tagged(body, &headers), true).await
}

struct PageRef {
    part: String,
    name: String,
    v: String,
}

impl PageRef {
    fn path(&self) -> String {
        format!("{}/{}", self.part, self.name)
    }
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
    let library = st.library.clone();
    let Some(&at) = shelf.book_at.get(&path) else {
        // What is in a file is not listed while that cannot be read.
        let mut around = on_the_way(&path).map(|p| library.join(p));
        let Some(file) = around.find(|p| shelf.unread.contains(p)) else {
            return Err(state::detail(StatusCode::NOT_FOUND, "no such book"));
        };
        let index = st.index.clone();
        let refused = tokio::task::spawn_blocking(move || unread(&index, &library, &file)).await;
        return Err(refused.unwrap_or_else(|_| unavailable("library tree unavailable")));
    };
    let (index, list_from) = (st.index.clone(), shelf.clone());
    let listed = tokio::task::spawn_blocking(move || {
        let mut refs = Vec::new();
        let mut is_gone = false;
        let parts = &list_from.works[at.0].books[at.1].parts;
        let folders: HashSet<&str> = parts.iter().map(|p| p.path.as_str()).collect();
        for part in parts {
            let file = library.join(&part.path);
            if part.pages == 0 && list_from.unread.contains(&file) {
                return Err(unread(&index, &library, &file));
            }
            let ask = || serve::page_names(&library, &part.path);
            let mut names = ask();
            let is_nothing = match &names {
                Ok(names) => names.is_empty(),
                Err(refused) => refused.status() == StatusCode::NOT_FOUND,
            };
            if is_nothing {
                // Without it the place of whoever is in it would be lost.
                if serve::is_closed(&serve::file_of(&library, &part.path)) {
                    return Err(unavailable("a chapter cannot be read just now"));
                }
                // It may have been closed only when it was asked for.
                names = ask();
            }
            let names = match names {
                Ok(names) if !names.is_empty() || part.pages == 0 => names,
                Err(refused) if refused.status() != StatusCode::NOT_FOUND => {
                    return Err(refused);
                }
                // Renamed, deleted or emptied since the index was made. The others are
                // still there to be read.
                _ => {
                    is_gone = true;
                    continue;
                }
            };
            // An archive lists what is in its folders, too, and those are parts of
            // their own.
            let is_own = |name: &String| {
                let mut above = name.match_indices('/').map(|(i, _)| &name[..i]);
                !above.any(|dir| folders.contains(&*format!("{}/{dir}", part.path)))
            };
            for name in names.into_iter().filter(is_own) {
                refs.push(PageRef {
                    v: page_version(&library, &part.path, &name),
                    part: part.path.clone(),
                    name,
                });
            }
        }
        // When nothing is left it may be the library that is away, and the shelf
        // would be made anew without it.
        let is_gone = is_gone && (!refs.is_empty() || is_there(&library));
        Ok::<_, Response>((refs, is_gone))
    })
    .await;
    if matches!(&listed, Ok(Ok((_, true)))) {
        st.index.schedule_refresh(&st.library);
    }
    let refs = match listed {
        Ok(Ok((refs, _))) if !refs.is_empty() => Arc::new(refs),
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
    let stamp = stamp(&a.refs);
    // Looked for before the file: a job that ends in between has written it.
    let running = st.books.job(&stamp);
    let (file, of) = (st.previews_file(&a.path), stamp.clone());
    let kept = tokio::task::spawn_blocking(move || read_previews(&file, &of))
        .await
        .ok()
        .flatten();
    let mut tag = stamp.clone();
    let body = match kept {
        Some(body) => Some(body),
        // Only so many are kept. What is known about the pages outlives them, so
        // `book` goes on answering while they are made again.
        None => {
            let waiting = match a.wait {
                Duration::ZERO => Waiting::Nobody,
                _ => Waiting::ForPreviews,
            };
            let job = st.measured(&a.path, &stamp, &a.refs, running, waiting);
            let done = job.done_within(a.wait).await;
            // The same pages may give more another time.
            if job.again.lock().unwrap().is_some() {
                tag.push_str(&format!(" without {:?}", job.unread()));
            }
            // From memory: the disk may be full.
            done.then(|| pack(&job)).flatten()
        }
    };
    let Some(body) = body else {
        let mut res = state::detail(StatusCode::ACCEPTED, "previews are being made");
        res.headers_mut()
            .insert(header::RETRY_AFTER, HeaderValue::from_static("2"));
        return res;
    };
    let etag = format!("\"p-{}\"", &sha1hex(&tag)[..24]);
    let mut res = tagged_as(etag, body, &headers);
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
        .filter_map(|p| Some(part_json(&shelf.folders, p, *counts.get(&*p.path)?)))
        .collect();
    let pages: Vec<Value> = refs
        .iter()
        .zip(&facts)
        .map(|(r, f)| {
            let mut page = page_json(r, f.as_ref());
            // The path of the part and this are that of the page.
            let within = &r.part[listed_at(&shelf.folders, &r.part).len()..];
            page["n"] = json!(format!("{within}/{}", r.name)[1..]);
            page
        })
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

    fn facts_file(&self, book: &str) -> PathBuf {
        self.thumb_cache
            .join("books")
            .join(format!("{}.json", sha1hex(book)))
    }

    /// Facts for every page, as far as they are known after `wait`.
    async fn facts(
        &self,
        book: &str,
        refs: Arc<Vec<PageRef>>,
        wait: Duration,
    ) -> (Vec<Option<Facts>>, bool) {
        let stamp = stamp(&refs);
        // Looked for before the file: a job that ends in between has written it.
        let running = self.books.job(&stamp);
        let (file, of, pages) = (self.facts_file(book), stamp.clone(), refs.len());
        let kept = tokio::task::spawn_blocking(move || read_facts(&file, &of, pages));
        if let Some(done) = kept.await.ok().flatten() {
            return (done.into_iter().map(Some).collect(), true);
        }
        let waiting = match wait {
            Duration::ZERO => Waiting::Nobody,
            _ => Waiting::ForFacts,
        };
        let job = self.measured(book, &stamp, &refs, running, waiting);
        let done = job.done_within(wait).await;
        let facts = known(&job);
        let complete = done && facts.iter().all(Option::is_some);
        (facts, complete)
    }

    /// The job that measures these pages: the one there is, or a new one.
    fn measured(
        &self,
        book: &str,
        stamp: &str,
        refs: &Arc<Vec<PageRef>>,
        running: Option<Arc<Job>>,
        waiting: Waiting,
    ) -> Arc<Job> {
        if let Some(job) = running {
            self.books.jobs.lock().unwrap().line.ask(stamp, waiting);
            return job;
        }
        let job = Job {
            stamp: stamp.to_string(),
            refs: refs.clone(),
            facts_file: self.facts_file(book),
            previews_file: self.previews_file(book),
            pages: Mutex::new((0..refs.len()).map(|_| None).collect()),
            again: Mutex::default(),
            finished: AtomicBool::new(false),
            progress: Notify::new(),
        };
        let library = self.library.clone();
        let task = Box::new(move |job: &Job| job.run(&library));
        self.books.enlist(job, waiting, task)
    }
}

impl Books {
    fn job(&self, stamp: &str) -> Option<Arc<Job>> {
        self.jobs.lock().unwrap().get(stamp)
    }

    /// Put a job in line, unless it is there already. Nothing about it hangs on
    /// the request, which may be cancelled at any time.
    fn enlist(self: &Arc<Self>, job: Job, waiting: Waiting, task: Task) -> Arc<Job> {
        let mut jobs = self.jobs.lock().unwrap();
        if let Some(there) = jobs.get(&job.stamp) {
            jobs.line.ask(&there.stamp, waiting);
            return there;
        }
        let job = Arc::new(job);
        jobs.all.insert(job.stamp.clone(), job.clone());
        jobs.line.join(&job.stamp, (job.clone(), task));
        jobs.line.ask(&job.stamp, waiting);
        drop(jobs);
        let books = self.clone();
        tokio::spawn(async move {
            let _turn = books.turns.acquire().await;
            // Not always the job this was started for: whoever is first by now.
            let Some((job, task)) = books.jobs.lock().unwrap().line.next() else {
                return;
            };
            let doing = job.clone();
            let done = tokio::task::spawn_blocking(move || task(&doing)).await;
            books.finish(&job, matches!(done, Ok(false)));
        });
        job
    }

    fn finish(&self, job: &Job, is_unsaved: bool) {
        let mut jobs = self.jobs.lock().unwrap();
        if is_unsaved {
            jobs.unsaved.push_back(job.stamp.clone());
        } else {
            jobs.all.remove(&job.stamp);
        }
        if jobs.unsaved.len() > UNSAVED_KEPT {
            if let Some(oldest) = jobs.unsaved.pop_front() {
                jobs.all.remove(&oldest);
            }
        }
        drop(jobs);
        job.finished.store(true, Ordering::Release);
        job.progress.notify_waiters();
    }
}

impl Job {
    /// Measure every page and write down what was found; false if that failed.
    fn run(&self, library: &Path) -> bool {
        let all: Vec<usize> = (0..self.refs.len()).collect();
        measure_all(library, self, &all);
        let is_whole = self.look_again(library);
        // What is on disk may be better than what could be read just now.
        if self.pages.lock().unwrap().iter().any(Option::is_none) {
            return true;
        }
        if !is_whole {
            *self.again.lock().unwrap() = Some(Instant::now() + UNREAD_KEPT);
            return false;
        }
        save_previews(self);
        // A page that is broken for this server may have been read by the last one.
        let is_known = || read_facts(&self.facts_file, &self.stamp, self.refs.len()).is_some();
        if self.unread().is_empty() || !is_known() {
            save(&self.facts_file, &self.stamp, &known(self));
        }
        read_previews(&self.previews_file, &self.stamp).is_some()
            && read_facts(&self.facts_file, &self.stamp, self.refs.len()).is_some()
    }

    fn unread(&self) -> Vec<usize> {
        let pages = self.pages.lock().unwrap();
        let is_unread = |p: &Option<Seen>| p.as_ref().is_some_and(|p| p.is_unread);
        (0..pages.len()).filter(|&i| is_unread(&pages[i])).collect()
    }

    /// Try the pages once more that could not be read. False when some still cannot
    /// and it is not they that are broken.
    fn look_again(&self, library: &Path) -> bool {
        let files = |unread: &[usize]| -> HashSet<PathBuf> {
            let of = |i: &usize| serve::file_of(library, &self.refs[*i].path());
            unread.iter().map(of).collect()
        };
        let can_be_read = |files: &HashSet<PathBuf>| files.iter().all(|f| serve::reads_through(f));
        let unread = self.unread();
        let suspects = files(&unread);
        // An archive is kept open, and that may have gone bad with its share.
        for file in &suspects {
            bookq_core::invalidate_open_archive(file);
        }
        if !can_be_read(&suspects) {
            return false;
        }
        measure_all(library, self, &unread);
        // A page of an archive that can be read before and after is broken. An image
        // of its own can only be one that lies elsewhere, and is not shown for that.
        let unread = self.unread();
        let home = library.canonicalize();
        let is_final = |i: &usize| {
            let path = self.refs[*i].path();
            serve::resolve_archive(library, &path).is_some()
                || match (&home, library.join(path).canonicalize()) {
                    (Ok(home), Ok(file)) => !file.starts_with(home),
                    _ => false,
                }
        };
        unread.iter().all(is_final) && can_be_read(&files(&unread))
    }

    async fn done_within(&self, wait: Duration) -> bool {
        let deadline = tokio::time::Instant::now() + wait;
        loop {
            let news = self.progress.notified();
            tokio::pin!(news);
            news.as_mut().enable();
            if self.finished.load(Ordering::Acquire) {
                return true;
            }
            if tokio::time::timeout_at(deadline, news).await.is_err() {
                return false;
            }
        }
    }
}

/// What the workers have so far, with each page compared to the next.
fn known(job: &Job) -> Vec<Option<Facts>> {
    let pages = job.pages.lock().unwrap();
    (0..pages.len())
        .map(|i| {
            let this = &pages[i].as_ref()?.measured;
            let mut facts = this.facts.clone();
            if let Some(Some(next)) = pages.get(i + 1) {
                facts.join = pages::join(this, &next.measured);
            }
            Some(facts)
        })
        .collect()
}

/// Measure the pages of a job that `which` names.
fn measure_all(library: &Path, job: &Job, which: &[usize]) {
    let in_rar = which.iter().any(|&i| {
        serve::resolve_archive(library, &job.refs[i].path())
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
                let nth = next.fetch_add(1, Ordering::Relaxed);
                let Some(&i) = which.get(nth) else { return };
                let seen = measure(library, &job.refs[i]);
                if seen.is_none() {
                    next.store(which.len(), Ordering::Relaxed);
                }
                job.pages.lock().unwrap()[i] = seen;
            });
        }
    });
}

/// `None` when it is not the page that was asked about: it has changed since,
/// or the library is out of reach.
fn measure(library: &Path, r: &PageRef) -> Option<Seen> {
    let can_be_shown = thumbs::native_decodable(&r.name);
    let source = can_be_shown
        .then(|| thumbs::load_source_bytes(library, &r.path()).ok().flatten())
        .flatten();
    if page_version(library, &r.part, &r.name) != r.v {
        return None;
    }
    let is_unread = can_be_shown && source.is_none();
    let seen = |measured: Measured, preview: Vec<u8>| Seen {
        measured,
        preview,
        is_unread,
    };
    let image = source.and_then(|(bytes, ..)| {
        // One broken page must not take the volume's facts with it.
        std::panic::catch_unwind(|| thumbs::load_oriented(&bytes).map(on_paper))
            .ok()
            .flatten()
    });
    let Some(im) = image else {
        return Some(seen(Measured::unknown(), Vec::new()));
    };
    let measured = std::panic::catch_unwind(|| (pages::measure(&im), preview(&im)));
    let (measured, preview) = measured.unwrap_or_else(|_| {
        let mut m = Measured::unknown();
        (m.facts.w, m.facts.h) = (im.width(), im.height());
        (m, Vec::new())
    });
    Some(seen(measured, preview))
}

/// The page as it is seen. Whatever colour a transparent pixel has, often
/// black, nobody is ever shown it.
fn on_paper(im: image::DynamicImage) -> image::DynamicImage {
    if let image::DynamicImage::ImageLumaA8(grey) = &im {
        // Scans are large; in colour they would take three times the memory.
        let mut out = image::GrayImage::new(grey.width(), grey.height());
        for (o, p) in out.pixels_mut().zip(grey.pixels()) {
            let (l, a) = (p[0] as u32, p[1] as u32);
            o[0] = ((l * a + 255 * (255 - a)) / 255) as u8;
        }
        return image::DynamicImage::ImageLuma8(out);
    }
    if im.color().has_alpha() {
        return image::DynamicImage::ImageRgb8(thumbs::flatten_on_white(&im));
    }
    im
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
    thumbs::jpeg_encode(small, PREVIEW_QUALITY).unwrap_or_default()
}

/// All previews as they are sent, or `None` when the job broke off.
fn pack(job: &Job) -> Option<Bytes> {
    let pages = job.pages.lock().unwrap();
    let jpegs: Option<Vec<&[u8]>> = pages
        .iter()
        .map(|p| p.as_ref().map(|p| &p.preview[..]))
        .collect();
    let jpegs = jpegs?;
    let mut out = Vec::with_capacity(jpegs.iter().map(|j| j.len() + 4).sum::<usize>() + 4);
    out.extend_from_slice(&(jpegs.len() as u32).to_le_bytes());
    for jpeg in &jpegs {
        out.extend_from_slice(&(jpeg.len() as u32).to_le_bytes());
    }
    for jpeg in jpegs {
        out.extend_from_slice(jpeg);
    }
    Some(out.into())
}

fn save_previews(job: &Job) {
    let Some(pack) = pack(job) else { return };
    let path = &job.previews_file;
    thumbs::store_cached(path, &[job.stamp.as_bytes(), &pack].concat());
    if let Some(dir) = path.parent() {
        thumbs::prune_dir_cap(dir, PREVIEWS_KEPT);
    }
}

fn read_previews(path: &Path, stamp: &str) -> Option<Bytes> {
    let kept = Bytes::from(std::fs::read(path).ok()?);
    kept.starts_with(stamp.as_bytes())
        .then(|| kept.slice(stamp.len()..))
}

fn read_facts(path: &Path, stamp: &str, pages: usize) -> Option<Vec<Facts>> {
    let mut kept: Value = serde_json::from_slice(&std::fs::read(path).ok()?).ok()?;
    if kept["stamp"] != stamp {
        return None;
    }
    let facts: Vec<Facts> = serde_json::from_value(kept["pages"].take()).ok()?;
    (facts.len() == pages).then_some(facts)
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

    // ── the line ──────────────────────────────────────────────────────────────

    #[test]
    fn whoever_is_waited_for_goes_first() {
        use Waiting::*;
        let mut line = Line::default();
        for job in ["a", "b", "c", "d", "e", "f"] {
            line.join(job, job);
        }
        line.ask("d", ForFacts);
        line.ask("b", ForFacts);
        // Kept for later, asked for all at once.
        for job in ["f", "a", "c"] {
            line.ask(job, ForPreviews);
        }
        // Going through a list again moves nothing.
        line.ask("e", Nobody);
        line.ask("gone", ForFacts);
        assert_eq!(line.next(), Some("b"));
        // Asked for again, whoever came in between.
        line.ask("a", ForPreviews);
        line.ask("d", ForPreviews);
        line.join("g", "g");
        assert_eq!(line.next(), Some("d"), "its reader is still there");
        let rest: Vec<&str> = std::iter::from_fn(|| line.next()).collect();
        assert_eq!(rest, ["a", "c", "f", "e", "g"]);
    }

    fn job(stamp: &str) -> Job {
        Job {
            stamp: stamp.into(),
            refs: Arc::default(),
            facts_file: PathBuf::new(),
            previews_file: PathBuf::new(),
            pages: Mutex::default(),
            again: Mutex::default(),
            finished: AtomicBool::new(false),
            progress: Notify::new(),
        }
    }

    const LONG: Duration = Duration::from_secs(20);

    async fn all_turns_are_back(books: &Books) {
        let all = books.turns.acquire_many(AT_ONCE as u32);
        assert!(tokio::time::timeout(LONG, all).await.is_ok());
        assert_eq!(books.turns.available_permits(), AT_ONCE);
    }

    #[tokio::test]
    async fn a_reader_does_not_wait_behind_a_download() {
        let books = Arc::new(Books::default());
        let done: Arc<Mutex<Vec<String>>> = Arc::default();
        let ask = |stamp: &str, waiting| {
            let done = done.clone();
            let note = move |job: &Job| {
                done.lock().unwrap().push(job.stamp.clone());
                true
            };
            books.enlist(job(stamp), waiting, Box::new(note))
        };
        let mut held = books.turns.acquire_many(AT_ONCE as u32).await.unwrap();
        let kept: Vec<_> = (0..20)
            .map(|i| ask(&format!("kept {i:02}"), Waiting::Nobody))
            .collect();
        // As the app does: for the list at once, then to wait.
        ask("read", Waiting::Nobody);
        ask("read", Waiting::ForFacts);
        for i in [7, 3] {
            ask(&format!("kept {i:02}"), Waiting::ForPreviews);
        }
        // One turn, so that they come one after the other.
        drop(held.split(1));
        for job in &kept {
            assert!(job.done_within(LONG).await);
        }
        let done = done.lock().unwrap().clone();
        assert_eq!(
            done[..5],
            ["read", "kept 03", "kept 07", "kept 00", "kept 01"]
        );
        assert_eq!(done.len(), 21, "each once: {done:?}");
        assert!(books.jobs.lock().unwrap().all.is_empty());
        drop(held);
        all_turns_are_back(&books).await;
    }

    #[tokio::test]
    async fn a_job_that_breaks_off_holds_nobody_up() {
        let books = Arc::new(Books::default());
        let bad: Vec<_> = (0..5)
            .map(|i| {
                let task = Box::new(|_: &Job| panic!("on purpose"));
                books.enlist(job(&format!("bad {i}")), Waiting::ForFacts, task)
            })
            .collect();
        let good = books.enlist(job("good"), Waiting::Nobody, Box::new(|_| true));
        for job in bad.iter().chain([&good]) {
            assert!(job.done_within(LONG).await, "{}", job.stamp);
        }
        all_turns_are_back(&books).await;
        assert!(
            books.jobs.lock().unwrap().all.is_empty(),
            "to be tried again"
        );
    }

    #[tokio::test]
    async fn only_so_much_is_kept_in_memory_when_the_disk_is_full() {
        let books = Arc::new(Books::default());
        for i in 0..UNSAVED_KEPT + 3 {
            let job = books.enlist(job(&i.to_string()), Waiting::Nobody, Box::new(|_| false));
            assert!(job.done_within(LONG).await);
        }
        let jobs = books.jobs.lock().unwrap();
        assert_eq!(jobs.all.len(), UNSAVED_KEPT);
        assert!(!jobs.all.contains_key("2") && jobs.all.contains_key("3"));
    }

    // ── over a library ────────────────────────────────────────────────────────

    /// A folder of its own for each test, by its real name.
    fn scratch() -> PathBuf {
        static N: AtomicUsize = AtomicUsize::new(0);
        let n = N.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!("bookq-books-{}-{n}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir.canonicalize().unwrap()
    }

    fn small_page() -> Vec<u8> {
        let mut page = std::io::Cursor::new(Vec::new());
        image::GrayImage::from_fn(60, 85, |x, y| image::Luma([(x * y % 251) as u8]))
            .write_to(&mut page, image::ImageFormat::Png)
            .unwrap();
        page.into_inner()
    }

    /// A server over a library of folders with so many small pages each.
    fn server(folders: &[(&str, usize)]) -> AppState {
        let dir = scratch();
        let page = small_page();
        for (folder, pages) in folders {
            let folder = dir.join("lib").join(folder);
            std::fs::create_dir_all(&folder).unwrap();
            for i in 1..=*pages {
                std::fs::write(folder.join(format!("{i:03}.png")), &page).unwrap();
            }
        }
        state::tests::vis_state(&dir)
    }

    async fn get(st: &AppState, what: &str, path: &str, wait: u64) -> (StatusCode, Bytes) {
        let path: String = path.bytes().map(|b| format!("%{b:02X}")).collect();
        let req = Request::builder()
            .uri(format!("/api/v1/{what}?path={path}&wait={wait}"))
            .body(Body::empty())
            .unwrap();
        let res = match what {
            "book" => book(State(st.clone()), req).await,
            _ => previews(State(st.clone()), req).await,
        };
        let status = res.status();
        let body = axum::body::to_bytes(res.into_body(), usize::MAX).await;
        (status, body.unwrap())
    }

    async fn is_complete(st: &AppState, path: &str, wait: u64) -> bool {
        let (status, body) = get(st, "book", path, wait).await;
        assert_eq!(status, StatusCode::OK);
        serde_json::from_slice::<Value>(&body).unwrap()["complete"] == true
    }

    #[tokio::test]
    async fn previews_that_are_gone_are_made_again() {
        let st = server(&[("潮風 第1巻", 3), ("潮風 第2巻", 3)]);
        let path = "潮風 第1巻";
        assert!(is_complete(&st, path, 20_000).await);
        let (status, first) = get(&st, "book-previews", path, 0).await;
        assert_eq!(status, StatusCode::OK);
        let file = st.previews_file(path);
        let count = || st.books.jobs.lock().unwrap().all.len();

        for of_another_state in [false, true] {
            if of_another_state {
                std::fs::write(&file, [b'x'; 90]).unwrap();
            } else {
                std::fs::remove_file(&file).unwrap();
            }
            // A client that goes through its list has nothing measured.
            assert!(is_complete(&st, path, 0).await);
            assert!(is_complete(&st, path, 20_000).await);
            assert_eq!(count(), 0);

            let held = st.books.turns.acquire_many(AT_ONCE as u32).await.unwrap();
            for _ in 0..3 {
                let (status, _) = get(&st, "book-previews", path, 0).await;
                assert_eq!(status, StatusCode::ACCEPTED);
            }
            assert_eq!(count(), 1);
            assert!(is_complete(&st, path, 0).await, "all is known meanwhile");
            drop(held);
            let (status, again) = get(&st, "book-previews", path, 20_000).await;
            assert_eq!((status, &again), (StatusCode::OK, &first));
            all_turns_are_back(&st.books).await;
            assert_eq!(count(), 0);
            let (status, again) = get(&st, "book-previews", path, 0).await;
            assert_eq!((status, &again), (StatusCode::OK, &first), "from disk");
        }
    }

    #[tokio::test]
    async fn what_is_known_survives_a_library_that_is_away() {
        let st = server(&[("潮風 第1巻", 3), ("潮風 第2巻", 3)]);
        let path = "潮風 第1巻";
        assert!(is_complete(&st, path, 20_000).await);
        let (_, facts) = get(&st, "book", path, 0).await;
        let (_, first) = get(&st, "book-previews", path, 0).await;
        std::fs::remove_file(st.previews_file(path)).unwrap();

        let held = st.books.turns.acquire_many(AT_ONCE as u32).await.unwrap();
        let (status, _) = get(&st, "book-previews", path, 0).await;
        assert_eq!(status, StatusCode::ACCEPTED);
        let away = st.library.with_extension("away");
        std::fs::rename(&st.library, &away).unwrap();
        drop(held);
        all_turns_are_back(&st.books).await;
        std::fs::rename(&away, &st.library).unwrap();

        assert_eq!(get(&st, "book", path, 0).await.1, facts);
        let (status, again) = get(&st, "book-previews", path, 20_000).await;
        assert_eq!((status, again), (StatusCode::OK, first));
    }

    #[tokio::test]
    async fn a_job_for_pages_that_have_changed_writes_nothing() {
        let st = server(&[("潮風 第1巻", 3), ("潮風 第2巻", 3)]);
        let path = "潮風 第1巻";
        let held = st.books.turns.acquire_many(AT_ONCE as u32).await.unwrap();
        assert!(!is_complete(&st, path, 0).await);
        let old = st.books.jobs.lock().unwrap().all.values().next().cloned();
        let page = st.library.join(path).join("002.png");
        image::GrayImage::new(70, 90).save(page).unwrap();
        drop(held);
        let old = old.unwrap();
        assert!(old.done_within(LONG).await);
        assert!(!old.facts_file.exists() && !old.previews_file.exists());
        assert!(is_complete(&st, path, 20_000).await, "the pages of today");
    }

    #[tokio::test]
    async fn a_request_says_how_much_its_volume_is_waited_for() {
        let names = ["潮風 第1巻", "潮風 第2巻", "潮風 第3巻", "潮風 第4巻"];
        let st = server(&names.map(|n| (n, 2)));
        let held = st.books.turns.acquire_many(AT_ONCE as u32).await.unwrap();
        for path in names {
            assert!(!is_complete(&st, path, 0).await);
        }
        // Each is in line already, and then somebody waits for it.
        get(&st, "book", names[2], 1).await;
        get(&st, "book-previews", names[3], 1).await;
        get(&st, "book-previews", names[1], 0).await;
        let mut order = Vec::new();
        while let Some((job, _)) = st.books.jobs.lock().unwrap().line.next() {
            order.push(job.refs[0].part.clone());
        }
        assert_eq!(order, [names[2], names[3], names[0], names[1]]);

        // Those that come with somebody waiting for them.
        st.books.jobs.lock().unwrap().all.clear();
        get(&st, "book", names[0], 0).await;
        get(&st, "book-previews", names[1], 1).await;
        get(&st, "book", names[2], 1).await;
        let mut order = Vec::new();
        while let Some((job, _)) = st.books.jobs.lock().unwrap().line.next() {
            order.push(job.refs[0].part.clone());
        }
        assert_eq!(order, [names[2], names[1], names[0]]);
        drop(held);
    }

    #[tokio::test]
    async fn a_full_disk_has_nothing_measured_over_and_over() {
        let st = server(&[("潮風 第1巻", 3)]);
        // No folder can be made where a file is.
        std::fs::create_dir_all(&st.thumb_cache).unwrap();
        for dir in ["previews", "books"] {
            std::fs::write(st.thumb_cache.join(dir), b"").unwrap();
        }
        let path = "潮風 第1巻";
        let (status, first) = get(&st, "book-previews", path, 20_000).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(first[..4], 3u32.to_le_bytes());
        all_turns_are_back(&st.books).await;
        let held = st.books.turns.acquire_many(AT_ONCE as u32).await.unwrap();
        // Nobody could measure anything now.
        let (status, again) = get(&st, "book-previews", path, 0).await;
        assert_eq!((status, again), (StatusCode::OK, first));
        assert!(is_complete(&st, path, 0).await);
        drop(held);
    }

    #[tokio::test]
    async fn a_request_that_is_given_up_stops_nothing() {
        let st = server(&[("潮風 第1巻", 3)]);
        let path = "潮風 第1巻";
        let held = st.books.turns.acquire_many(AT_ONCE as u32).await.unwrap();
        for what in ["book", "book-previews"] {
            let request = get(&st, what, path, 20_000);
            let given_up = tokio::time::timeout(Duration::from_millis(300), request).await;
            assert!(given_up.is_err());
        }
        drop(held);
        all_turns_are_back(&st.books).await;
        let held = st.books.turns.acquire_many(AT_ONCE as u32).await.unwrap();
        assert!(is_complete(&st, path, 0).await);
        assert_eq!(get(&st, "book-previews", path, 0).await.0, StatusCode::OK);
        drop(held);
    }

    async fn listed(st: &AppState, query: &str) -> Vec<Value> {
        let req = Request::builder()
            .uri(format!("/api/v1/works{query}"))
            .body(Body::empty())
            .unwrap();
        let res = works(State(st.clone()), req).await;
        assert_eq!(res.status(), StatusCode::OK);
        let body = axum::body::to_bytes(res.into_body(), usize::MAX).await;
        let mut body: Value = serde_json::from_slice(&body.unwrap()).unwrap();
        serde_json::from_value(body["works"].take()).unwrap()
    }

    #[tokio::test]
    async fn a_hidden_volume_is_not_on_the_shelf_and_can_be_brought_back() {
        let mut st = server(&[
            ("潮風 第1巻", 3),
            ("潮風 第2巻", 3),
            ("潮風 第2巻 dup", 3),
            ("潮風 第3巻", 3),
            ("森 第1巻", 3),
        ]);
        let hide = |root, hidden| {
            let store = &st.visibility;
            store.set_hidden(state::GLOBAL_USER_KEY, root, hidden)
        };
        let books = |w: &Value| -> Vec<[String; 4]> {
            let text = |v: &Value| v.as_str().unwrap_or("").to_string();
            let all = w["books"].as_array().unwrap().iter();
            all.map(|b| ["path", "label", "kind", "of"].map(|k| text(&b[k])))
                .collect()
        };
        let row = |all: [&str; 4]| all.map(str::to_string);
        let before = listed(&st, "").await;
        let all = before.iter().find(|w| w["title"] == "潮風").unwrap();
        assert_eq!(
            books(all)[3],
            row(["潮風 第2巻 dup", "第2巻 dup", "alternate", "潮風 第2巻"])
        );
        assert!(listed(&st, "?hidden=only").await.is_empty());

        hide("潮風 第2巻", true).unwrap();
        let shown = listed(&st, "").await;
        assert_eq!(shown.len(), 2);
        let some = shown.iter().find(|w| w["title"] == "潮風").unwrap();
        assert_eq!(some["id"], all["id"]);
        assert_eq!(
            some["roots"],
            json!(["潮風 第1巻", "潮風 第2巻 dup", "潮風 第3巻"])
        );
        assert_eq!(
            books(some),
            [
                row(["潮風 第1巻", "第1巻", "volume", ""]),
                row(["潮風 第2巻 dup", "第2巻 dup", "volume", ""]),
                row(["潮風 第3巻", "第3巻", "volume", ""]),
            ],
            "the copy is read in its place"
        );
        let hidden = listed(&st, "?hidden=only").await;
        assert_eq!(hidden.len(), 1);
        assert_eq!(hidden[0]["id"], all["id"]);
        assert_eq!(hidden[0]["title"], "潮風");
        assert_eq!(hidden[0]["roots"], json!(["潮風 第2巻"]));
        assert_eq!(
            books(&hidden[0]),
            [row(["潮風 第2巻", "第2巻", "volume", ""])]
        );
        let (status, body) = get(&st, "book", "潮風 第2巻", 0).await;
        assert_eq!(status, StatusCode::OK, "whoever knows the path may read it");
        let body: Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(body["work"], all["id"]);

        hide("潮風 第2巻", false).unwrap();
        assert_eq!(listed(&st, "").await, before);

        st.visibility = Arc::new(state::VisibilityStore::new(Path::new("/dev/null/no")));
        for query in ["", "?hidden=only"] {
            let uri = format!("/api/v1/works{query}");
            let req = Request::builder().uri(uri).body(Body::empty()).unwrap();
            let res = works(State(st.clone()), req).await;
            assert_eq!(res.status(), StatusCode::SERVICE_UNAVAILABLE);
        }
    }

    #[tokio::test]
    async fn whatever_is_hidden_every_volume_is_in_one_of_the_lists() {
        let roots = [
            ("潮風 8", 4),
            ("潮風 9", 4),
            // By itself it might be called that.
            ("潮風 10 雨宿り", 4),
            // The first one, as long as there is a second.
            ("森の時計", 4),
            ("森の時計 2", 4),
            ("森の時計 3", 4),
            ("鏡の川 第1巻", 4),
            ("鏡の川 第2巻", 4),
            ("鏡の川 第2巻 dup", 4),
            ("鏡の川 第1-2巻", 8),
            ("灯りの坂", 4),
        ];
        let st = server(&roots);
        let shelf = st.books.shelf(&st).await.unwrap();
        type Told = Vec<(String, String, Vec<String>, Vec<(String, bool)>)>;
        let told = |list: Vec<Cow<'_, Value>>| -> Told {
            let text = |v: &Value| v.as_str().unwrap().to_string();
            list.iter()
                .map(|w| {
                    let books = w["books"].as_array().unwrap();
                    let is_read = |b: &&Value| b["kind"] != "alternate";
                    assert!(books.iter().any(|b| is_read(&b)), "{w}");
                    for of in books.iter().filter_map(|b| b.get("of")) {
                        let stands = |b: &&Value| b["path"] == *of && is_read(b);
                        assert!(books.iter().any(|b| stands(&b)), "{of} in {w}");
                    }
                    let roots = w["roots"].as_array().unwrap().iter().map(text);
                    let books = books.iter().map(|b| (text(&b["path"]), is_read(&b)));
                    let books = books.collect();
                    (text(&w["id"]), text(&w["title"]), roots.collect(), books)
                })
                .collect()
        };
        let all = told(shelf.list(&[], false));
        let titles: Vec<&str> = all.iter().map(|w| &*w.1).collect();
        assert_eq!(titles, ["森の時計", "潮風", "灯りの坂", "鏡の川"]);
        for set in 0..1usize << roots.len() {
            let is_in = |i: &usize| set >> i & 1 == 1;
            let hidden: Vec<String> = (0..roots.len())
                .filter(is_in)
                .map(|i| roots[i].0.to_string())
                .collect();
            for only_hidden in [false, true] {
                let list = told(shelf.list(&hidden, only_hidden));
                let mut paths: Vec<&str> = Vec::new();
                for (id, title, roots, books) in &list {
                    let whole = all.iter().find(|w| w.0 == *id).unwrap();
                    assert_eq!(title, &whole.1, "{hidden:?}");
                    let own: Vec<&String> = books.iter().map(|b| &b.0).collect();
                    assert!(roots.iter().all(|r| own.contains(&r)), "{hidden:?}");
                    assert_eq!(roots.len(), own.len());
                    // What is read in both is read in the same order.
                    let read = |of: &[(String, bool)], too: &[(String, bool)]| -> Vec<String> {
                        let both = of.iter().filter(|b| b.1 && too.contains(b));
                        both.map(|b| b.0.clone()).collect()
                    };
                    assert_eq!(read(books, &whole.3), read(&whole.3, books), "{hidden:?}");
                    paths.extend(own.iter().map(|p| p.as_str()));
                }
                paths.sort_unstable();
                let mut wanted: Vec<&str> = (0..roots.len())
                    .filter(|i| is_in(i) == only_hidden)
                    .map(|i| roots[i].0)
                    .collect();
                wanted.sort_unstable();
                assert_eq!(paths, wanted, "{hidden:?}");
                let mut ids: Vec<&String> = list.iter().map(|w| &w.0).collect();
                ids.sort_unstable();
                ids.dedup();
                assert_eq!(ids.len(), list.len(), "{hidden:?}");
            }
        }
    }

    #[tokio::test]
    async fn a_library_of_one_volume_is_hidden_by_its_chapters() {
        let chapters = ["潮風/第1巻/第1話", "潮風/第1巻/第2話"];
        let st = server(&chapters.map(|c| (c, 3)));
        let shelf = st.books.shelf(&st).await.unwrap();
        let hidden = |n: usize| chapters[..n].iter().map(|c| c.to_string()).collect();
        let list = |hidden: Vec<String>, only| {
            let list = shelf.list(&hidden, only).into_iter();
            list.map(|w| (w["books"][0]["pages"].clone(), w["roots"].clone()))
                .collect::<Vec<_>>()
        };
        let whole = vec![(json!(6), json!(chapters))];
        assert_eq!(list(hidden(0), false), whole);
        // `book` opens all of it, so it is there or not.
        assert_eq!(list(hidden(1), false), whole);
        assert_eq!(list(hidden(1), true), []);
        assert_eq!(list(hidden(2), false), []);
        assert_eq!(list(hidden(2), true), whole);
    }

    async fn opened(st: &AppState, path: &str) -> Value {
        let (status, body) = get(st, "book", path, 20_000).await;
        assert_eq!(status, StatusCode::OK, "{path}");
        serde_json::from_slice(&body).unwrap()
    }

    /// Whoever browses the tree remembers the place in a book by the folder that
    /// lists its pages, and whoever goes by volumes by `parts`: the same strings.
    #[tokio::test]
    async fn the_place_in_a_book_is_known_by_the_same_path_in_the_tree() {
        let st = server(&[
            ("潮風/第1巻", 3),
            ("潮風/第2巻/scan", 3),
            ("潮風/第3巻/第1話", 2),
            ("潮風/第3巻/第2話/scan/web", 2),
            ("潮風/第3巻/おまけ", 1),
        ]);
        let zip = |name: &str, pages: &[&str]| {
            let pages: Vec<_> = pages.iter().map(|p| (*p, small_page())).collect();
            crate::thumbs::tests::write_zip(&st.library.join(name), &pages);
        };
        zip("坂 第1巻.zip", &["1.png", "2.png", "10.png"]);
        zip("坂 第2巻.zip", &["坂 第2巻/1.png", "坂 第2巻/2.png"]);
        zip("坂 第3巻.zip", &["坂/scan/1.png", "坂/scan/2.png"]);
        zip("坂 第4巻.zip", &["ch1/1.png", "ch1/2.png", "ch2/1.png"]);
        zip("坂 第5巻.zip", &["000.png", "ch1/1.png", "ch2/1.png"]);
        zip("坂 第6巻.zip", &["ch1/1.png", "ch2/1.png", "あとがき.png"]);
        // Its loose page can be read in its place only if all is one part.
        let mixed = "坂 第7巻.zip";
        zip(mixed, &["ch1/1.png", "ch1a.png", "ch2/1.png"]);

        let works = listed(&st, "").await;
        let mut in_tree = HashMap::new();
        fn walk(nodes: &[tree::Node], parent: &str, out: &mut HashMap<String, Vec<String>>) {
            for f in nodes.iter().filter_map(tree::Node::as_folder) {
                let path = format!("{parent}{}", f.name);
                walk(&f.children, &format!("{path}/"), out);
                let pages = f.children.iter().filter(|c| !c.is_folder());
                let pages: Vec<_> = pages.map(|p| format!("{path}/{}", p.name())).collect();
                if !pages.is_empty() {
                    out.insert(path, pages);
                }
            }
        }
        walk(&st.index.current().await.unwrap().tree, "", &mut in_tree);
        in_tree.retain(|path, _| !path.starts_with(mixed));

        let mut in_books = HashMap::new();
        for of_shelf in works.iter().flat_map(|w| w["books"].as_array().unwrap()) {
            let path = of_shelf["path"].as_str().unwrap();
            let book = opened(&st, path).await;
            let itself = json!([{"path": path, "title": book["parts"][0]["title"],
                                 "pages": of_shelf["pages"]}]);
            let parts = of_shelf.get("parts").unwrap_or(&itself);
            assert_eq!(&book["parts"], parts, "{path}");
            let pages = book["pages"].as_array().unwrap();
            assert_eq!(pages.len(), of_shelf["pages"], "{path}");
            assert!(
                pages.iter().all(|p| p["w"] == 60),
                "{path}: each can be read"
            );

            let mut rest = pages.iter().map(|p| p["n"].as_str().unwrap());
            let mut all = Vec::new();
            for part in parts.as_array().unwrap() {
                let folder = part["path"].as_str().unwrap();
                let own = rest.by_ref().take(part["pages"].as_u64().unwrap() as usize);
                let own: Vec<_> = own.map(|n| format!("{folder}/{n}")).collect();
                all.extend(own.clone());
                assert_eq!(in_books.insert(folder.to_string(), own), None, "{folder}");
            }
            assert_eq!(rest.next(), None, "{path}");
            let cover = of_shelf["cover"].as_str().unwrap();
            let at = all.iter().position(|p| p == cover).expect(cover);
            assert_eq!(pages[at]["v"], of_shelf["v"], "{path}");
        }
        assert_eq!(
            in_books.remove(mixed).unwrap(),
            ["ch1/1.png", "ch1a.png", "ch2/1.png"].map(|n| format!("{mixed}/{n}"))
        );
        assert_eq!(in_books, in_tree);
    }

    #[tokio::test]
    async fn a_chapter_that_is_gone_does_not_close_the_volume() {
        let st = server(&[
            ("潮風/第1巻/第1話", 3),
            ("潮風/第1巻/第2話", 3),
            ("潮風/第1巻/第3話", 2),
            ("潮風/第2巻", 3),
        ]);
        let volume = "潮風/第1巻";
        assert_eq!(
            opened(&st, volume).await["parts"][1]["path"],
            "潮風/第1巻/第2話"
        );
        let chapters = |book: &Value| -> Vec<String> {
            let parts = book["parts"].as_array().unwrap().iter();
            parts
                .map(|p| format!("{} {}", p["title"], p["pages"]))
                .collect()
        };
        let shelf_is = |want: &'static [&'static str]| {
            let st = st.clone();
            async move {
                for _ in 0..400 {
                    let works = listed(&st, "").await;
                    if chapters(&works[0]["books"][0]) == want {
                        return true;
                    }
                    tokio::time::sleep(Duration::from_millis(50)).await;
                }
                false
            }
        };
        let of_shelf = st.library.join(volume);
        std::fs::remove_dir_all(of_shelf.join("第2話")).unwrap();
        let left = opened(&st, volume).await;
        assert_eq!(chapters(&left), ["\"第1話\" 3", "\"第3話\" 2"]);
        assert_eq!(left["pages"].as_array().unwrap().len(), 5);
        assert_eq!(left["complete"], true);
        let (status, _) = get(&st, "book-previews", volume, 20_000).await;
        assert_eq!(status, StatusCode::OK);
        // Asking was enough for the shelf to learn of it.
        assert!(shelf_is(&["\"第1話\" 3", "\"第3話\" 2"]).await);

        std::fs::rename(of_shelf.join("第3話"), of_shelf.join("第4話")).unwrap();
        assert_eq!(chapters(&opened(&st, volume).await), ["\"第1話\" 3"]);
        assert!(shelf_is(&["\"第1話\" 3", "\"第4話\" 2"]).await);

        // All of it goes by another name now, and nobody asks for more than this.
        std::fs::rename(&of_shelf, st.library.join("潮風/第01巻")).unwrap();
        for what in ["book", "book-previews"] {
            let (status, _) = get(&st, what, volume, 0).await;
            assert_eq!(status, StatusCode::NOT_FOUND, "{what}");
        }
        let mut found = Value::Null;
        for _ in 0..400 {
            found = listed(&st, "").await[0]["books"][0]["path"].clone();
            if found != volume {
                break;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        assert_eq!(found, "潮風/第01巻");

        // The only one is taken out, and its folder stays behind.
        std::fs::create_dir(st.library.join("坂")).unwrap();
        std::fs::rename(st.library.join("潮風/第01巻"), st.library.join("坂/第1巻")).unwrap();
        let (status, _) = get(&st, "book", "潮風/第01巻", 0).await;
        assert_eq!(status, StatusCode::NOT_FOUND);
        for _ in 0..400 {
            found = listed(&st, "").await[0]["books"][0]["path"].clone();
            if found == "坂/第1巻" {
                return;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        panic!("still {found}");
    }

    /// Whether `path` can be read by nobody now; root reads everything.
    fn close(path: &Path) -> bool {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(path, PermissionsExt::from_mode(0o000)).unwrap();
        std::fs::File::open(path).is_err()
    }

    fn open(path: &Path) {
        use std::os::unix::fs::PermissionsExt;
        let mode = if path.is_dir() { 0o755 } else { 0o644 };
        std::fs::set_permissions(path, PermissionsExt::from_mode(mode)).unwrap();
    }

    /// The time a volume with unread pages is left alone is over.
    fn time_passes(st: &AppState) {
        for job in st.books.jobs.lock().unwrap().all.values() {
            let mut again = job.again.lock().unwrap();
            *again = again.map(|_| Instant::now());
        }
    }

    #[tokio::test]
    async fn a_page_that_cannot_be_read_for_a_while_is_looked_at_again() {
        let st = server(&[("潮風 第1巻", 3), ("潮風 第2巻", 3)]);
        let volume = "潮風 第1巻";
        let widths = |book: &Value| -> Vec<Value> {
            let pages = book["pages"].as_array().unwrap().iter();
            pages.map(|p| p["w"].clone()).collect()
        };
        let page = st.library.join(volume).join("002.png");
        listed(&st, "").await;
        if !close(&page) {
            return;
        }
        let book = opened(&st, volume).await;
        assert_eq!(widths(&book), [json!(60), Value::Null, json!(60)]);
        assert_eq!(book["complete"], true, "or whoever reads it asks for ever");
        let (status, gap) = get(&st, "book-previews", volume, 20_000).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(gap[8..12], [0; 4], "no picture of the second page");
        assert!(!st.facts_file(volume).exists() && !st.previews_file(volume).exists());

        open(&page);
        // Not with every request.
        assert_eq!(opened(&st, volume).await, book);
        time_passes(&st);
        let whole = opened(&st, volume).await;
        assert_eq!(widths(&whole), [60, 60, 60].map(|w| json!(w)));
        let (_, previews) = get(&st, "book-previews", volume, 20_000).await;
        assert!(previews.len() > gap.len());
        assert!(st.facts_file(volume).exists() && st.previews_file(volume).exists());
        all_turns_are_back(&st.books).await;
        assert!(st.books.jobs.lock().unwrap().all.is_empty());

        // What is known stays known when the small pictures are made again.
        std::fs::remove_file(st.previews_file(volume)).unwrap();
        close(&page);
        let (status, _) = get(&st, "book-previews", volume, 20_000).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(opened(&st, volume).await, whole);
        open(&page);
        time_passes(&st);
        let (_, again) = get(&st, "book-previews", volume, 20_000).await;
        assert_eq!(again, previews);
        assert_eq!(opened(&st, volume).await, whole);
    }

    #[tokio::test]
    async fn pictures_with_a_gap_go_by_another_tag() {
        let st = server(&[("潮風 第1巻", 3), ("潮風 第2巻", 3)]);
        let volume = "潮風 第1巻";
        let tag = || async {
            let path: String = volume.bytes().map(|b| format!("%{b:02X}")).collect();
            let uri = format!("/api/v1/book-previews?path={path}&wait=20000");
            let req = Request::builder().uri(uri).body(Body::empty()).unwrap();
            let res = previews(State(st.clone()), req).await;
            assert_eq!(res.status(), StatusCode::OK);
            res.headers()[header::ETAG].clone()
        };
        let page = st.library.join(volume).join("002.png");
        listed(&st, "").await;
        let is_closed = close(&page);
        let gap = tag().await;
        open(&page);
        time_passes(&st);
        let whole = tag().await;
        assert_eq!(gap != whole, is_closed);
        assert_eq!(tag().await, whole, "from disk");
    }

    #[tokio::test]
    async fn a_page_that_is_broken_is_not_looked_at_over_and_over() {
        let st = server(&[("潮風 第1巻", 3), ("潮風 第2巻", 3)]);
        std::fs::write(st.library.join("潮風 第1巻/002.png"), b"no picture").unwrap();
        let archive = st.library.join("潮風 第3巻.zip");
        let pages: Vec<_> = ["1.png", "2.png"].map(|n| (n, small_page())).into();
        crate::thumbs::tests::write_zip(&archive, &pages);
        // One bit of the first page: its checksum is wrong for good.
        let mut bytes = std::fs::read(&archive).unwrap();
        bytes[60] ^= 1;
        std::fs::write(&archive, bytes).unwrap();
        for (volume, broken) in [("潮風 第1巻", 1), ("潮風 第3巻.zip", 0)] {
            let book = opened(&st, volume).await;
            assert_eq!(book["complete"], true);
            for (i, page) in book["pages"].as_array().unwrap().iter().enumerate() {
                assert_eq!(page.get("w").is_none(), i == broken, "{volume} {i}");
            }
            assert!(st.facts_file(volume).exists(), "{volume}");
        }
        all_turns_are_back(&st.books).await;
        assert!(st.books.jobs.lock().unwrap().all.is_empty());
    }

    #[tokio::test]
    async fn a_chapter_that_cannot_be_read_for_a_while_is_not_empty() {
        let st = server(&[
            ("潮風/第1巻/第1話", 3),
            ("潮風/第1巻/第2話", 3),
            ("潮風/第2巻", 3),
        ]);
        let volumes = [("坂 第1巻.zip", ""), ("坂 第2巻.zip", "scan/")];
        for (volume, inside) in volumes {
            let pages = ["1.png", "2.png"].map(|n| format!("{inside}{n}"));
            let pages: Vec<_> = pages.iter().map(|n| (&**n, small_page())).collect();
            crate::thumbs::tests::write_zip(&st.library.join(volume), &pages);
        }
        listed(&st, "").await;
        for (volume, closed, pages) in [
            ("潮風/第1巻", "潮風/第1巻/第2話", 6),
            ("潮風/第1巻", "潮風/第1巻", 6),
            (volumes[0].0, volumes[0].0, 2),
            (volumes[1].0, volumes[1].0, 2),
        ] {
            let file = st.library.join(closed);
            // Only what is not remembered has to be read.
            tree::invalidate_archive_listing(&file);
            if !close(&file) {
                return;
            }
            for what in ["book", "book-previews"] {
                let (status, _) = get(&st, what, volume, 0).await;
                assert_eq!(status, StatusCode::SERVICE_UNAVAILABLE, "{closed} {what}");
            }
            open(&file);
            let book = opened(&st, volume).await;
            assert_eq!(book["pages"].as_array().unwrap().len(), pages, "{closed}");
            assert_eq!(book["complete"], true, "{closed}");
        }
        // For one that is broken for good nobody has to ask again.
        std::fs::write(st.library.join(volumes[0].0), b"no archive").unwrap();
        let (status, _) = get(&st, "book", volumes[0].0, 0).await;
        assert_eq!(status, StatusCode::NOT_FOUND);
    }

    #[tokio::test]
    async fn an_index_made_meanwhile_does_not_lose_the_chapter() {
        let chapter = "潮風/第1巻/第2話";
        let st = server(&[("潮風/第1巻/第1話", 3), (chapter, 3), ("潮風/第2巻", 3)]);
        listed(&st, "").await;
        let folder = st.library.join(chapter);
        if !close(&folder) {
            return;
        }
        crate::folders::force_rebuild_detailed(&st.index, &st.library).await;
        let (status, _) = get(&st, "book", "潮風/第1巻", 0).await;
        assert_eq!(status, StatusCode::SERVICE_UNAVAILABLE);
        open(&folder);
        let book = opened(&st, "潮風/第1巻").await;
        assert_eq!(book["pages"].as_array().unwrap().len(), 6);
    }

    #[tokio::test]
    async fn a_book_that_nothing_is_known_of_comes_back_whole() {
        // Nothing else in the work can be read, or tells that it is one.
        for (names, closed) in [
            (&["潮風/第1巻.zip", "潮風/第2巻.zip"][..], &["潮風"][..]),
            (&["短編.zip"], &["短編.zip"]),
            (&["坂 第1巻.zip", "坂 おまけ.zip"], &["坂 おまけ.zip"]),
            (
                &["森 第1巻.zip", "森 第2巻.zip"],
                &["森 第1巻.zip", "森 第2巻.zip"],
            ),
            (&["谷 第1巻.zip", "谷 第2巻.zip"], &["谷 第2巻.zip"]),
        ] {
            let st = server(&[("他 第1巻", 1)]);
            for name in names {
                let file = st.library.join(name);
                std::fs::create_dir_all(file.parent().unwrap()).unwrap();
                let pages = [("第1話/1.png", small_page()), ("第2話/1.png", small_page())];
                crate::thumbs::tests::write_zip(&file, &pages);
            }
            let volume = names.last().unwrap();
            let before = listed(&st, "").await;
            let parts = opened(&st, volume).await["parts"].clone();
            assert_eq!(parts.as_array().unwrap().len(), 2, "{volume}");
            for name in names {
                tree::invalidate_archive_listing(&st.library.join(name));
            }
            for name in closed {
                if !close(&st.library.join(name)) {
                    return;
                }
            }
            crate::folders::force_rebuild_detailed(&st.index, &st.library).await;
            let (status, _) = get(&st, "book", volume, 0).await;
            assert_eq!(status, StatusCode::SERVICE_UNAVAILABLE, "{volume}");
            for name in closed {
                open(&st.library.join(name));
            }
            // Whoever asks again gets all of it or is told to wait.
            let mut answer = get(&st, "book", volume, 20_000).await;
            for _ in 0..400 {
                if answer.0 != StatusCode::SERVICE_UNAVAILABLE {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
                answer = get(&st, "book", volume, 20_000).await;
            }
            assert_eq!(answer.0, StatusCode::OK, "{volume}");
            let book: Value = serde_json::from_slice(&answer.1).unwrap();
            assert_eq!(book["parts"], parts, "{volume}");
            assert_eq!(listed(&st, "").await, before, "{volume}");
        }
    }

    #[tokio::test]
    async fn a_page_from_elsewhere_is_not_waited_for() {
        let st = server(&[("潮風 第1巻", 3)]);
        let elsewhere = scratch().join("page.png");
        std::fs::create_dir_all(elsewhere.parent().unwrap()).unwrap();
        std::fs::write(&elsewhere, small_page()).unwrap();
        let page = st.library.join("潮風 第1巻/002.png");
        std::fs::remove_file(&page).unwrap();
        std::os::unix::fs::symlink(&elsewhere, &page).unwrap();
        listed(&st, "").await;
        let book = opened(&st, "潮風 第1巻").await;
        assert_eq!(book["pages"][1].get("w"), None);
        assert!(st.facts_file("潮風 第1巻").exists());
    }

    #[tokio::test]
    async fn a_file_that_is_gone_is_not_waited_for() {
        let st = server(&[("潮風 第1巻", 1)]);
        let page = [("1.png", small_page())];
        for name in ["坂 第1巻.zip", "坂 第2巻.zip"] {
            crate::thumbs::tests::write_zip(&st.library.join(name), &page);
        }
        for name in ["森 第1巻.pdf", "森 第2巻.pdf"] {
            let page = b"1 0 obj << /Type /Page >> endobj";
            std::fs::write(st.library.join(name), page).unwrap();
        }
        listed(&st, "").await;
        for name in ["坂 第2巻.zip", "森 第2巻.pdf"] {
            std::fs::remove_file(st.library.join(name)).unwrap();
            let (status, _) = get(&st, "book", name, 0).await;
            assert_eq!(status, StatusCode::NOT_FOUND, "{name}");
        }
    }

    #[tokio::test]
    async fn what_is_known_is_not_replaced_by_less() {
        let st = server(&[("潮風 第1巻", 1)]);
        // Without a renderer nothing is seen of it, though the file can be read.
        let volume = "坂 第1巻.pdf";
        std::fs::write(st.library.join(volume), b"1 0 obj << /Type /Page >> endobj").unwrap();
        let book = opened(&st, volume).await;
        if book["pages"][0].get("w").is_some() {
            return;
        }
        let file = st.facts_file(volume);
        let mut facts: Value = serde_json::from_slice(&std::fs::read(&file).unwrap()).unwrap();
        (facts["pages"][0]["w"], facts["pages"][0]["h"]) = (json!(1000), json!(1400));
        std::fs::write(&file, facts.to_string()).unwrap();
        std::fs::remove_file(st.previews_file(volume)).unwrap();
        let (status, _) = get(&st, "book-previews", volume, 20_000).await;
        assert_eq!(status, StatusCode::OK);
        assert_eq!(opened(&st, volume).await["pages"][0]["w"], 1000);
    }

    #[test]
    fn a_library_is_there_when_something_is_left_in_it() {
        let library = scratch().join("lib");
        assert!(!is_there(&library), "no library at all");
        // A mount point, with what macOS leaves in it.
        std::fs::create_dir_all(&library).unwrap();
        std::fs::write(library.join(".DS_Store"), "").unwrap();
        assert!(!is_there(&library));
        // The last volume was taken out of it.
        std::fs::create_dir(library.join("潮風")).unwrap();
        assert!(is_there(&library));
    }

    #[tokio::test]
    async fn a_library_that_is_away_is_not_forgotten() {
        let st = server(&[("潮風/第1巻/第1話", 2), ("潮風/第1巻/第2話", 2), ("坂", 2)]);
        let shelf = listed(&st, "").await;
        assert_eq!(shelf.len(), 2);
        let away = st.library.with_extension("away");
        std::fs::rename(&st.library, &away).unwrap();
        // An empty mount point.
        std::fs::create_dir(&st.library).unwrap();
        for path in ["潮風/第1巻", "坂"] {
            let (status, _) = get(&st, "book", path, 0).await;
            assert_eq!(status, StatusCode::NOT_FOUND);
        }
        tokio::time::sleep(Duration::from_millis(300)).await;
        std::fs::remove_dir(&st.library).unwrap();
        std::fs::rename(&away, &st.library).unwrap();
        assert_eq!(listed(&st, "").await, shelf);
        opened(&st, "潮風/第1巻").await;
    }

    /// Asks until the shelf is `shelf`: an index is made while others read.
    async fn shelf_becomes(st: &AppState, shelf: &[Value]) {
        for _ in 0..500 {
            if listed(st, "").await == shelf {
                return;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        assert_eq!(listed(st, "").await, shelf);
    }

    #[tokio::test]
    async fn a_library_that_is_away_does_not_empty_the_shelf() {
        let st = server(&[("潮風/第1巻", 2), ("坂", 2)]);
        let volume = "森 第1巻.zip";
        let page = [("1.png", small_page())];
        crate::thumbs::tests::write_zip(&st.library.join(volume), &page);
        std::fs::write(st.library.join("谷.zip"), "").unwrap();
        let shelf = listed(&st, "").await;
        assert_eq!(shelf.len(), 4);
        let away = st.library.with_extension("away");
        // What an indexer or somebody else leaves in the folder is no book.
        let leaves = |with: &[&str]| {
            std::fs::rename(&st.library, &away).unwrap();
            std::fs::create_dir(&st.library).unwrap();
            for name in with {
                std::fs::write(st.library.join(name), "").unwrap();
            }
        };
        let returns = || {
            std::fs::remove_dir_all(&st.library).unwrap();
            std::fs::rename(&away, &st.library).unwrap();
        };
        // The drive is failing: first one file cannot be read, then nothing is left.
        tree::invalidate_archive_listing(&st.library.join(volume));
        if !close(&st.library.join(volume)) {
            return;
        }
        crate::folders::force_rebuild_detailed(&st.index, &st.library).await;
        let without = listed(&st, "").await;
        assert_eq!(without.len(), 4);
        for left in [&[][..], &["@eaDir", "README.txt"]] {
            leaves(left);
            for _ in 0..3 {
                get(&st, "book", volume, 0).await;
                tokio::time::sleep(Duration::from_millis(100)).await;
                assert_eq!(listed(&st, "").await, without);
            }
            returns();
        }
        open(&st.library.join(volume));
        shelf_becomes(&st, &shelf).await;

        // It is away when the server starts. How old a file is cannot be told then.
        crate::folders::restart(&st.index).await;
        leaves(&[]);
        let volumes = |shelf: &[Value]| -> Vec<(Value, Value)> {
            let books = shelf.iter().flat_map(|w| w["books"].as_array().unwrap());
            books
                .map(|b| (b["path"].clone(), b["pages"].clone()))
                .collect()
        };
        let known: Vec<_> = volumes(&shelf).into_iter().filter(|v| v.1 != 0).collect();
        for _ in 0..3 {
            assert_eq!(volumes(&listed(&st, "").await), known);
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
        returns();
        shelf_becomes(&st, &shelf).await;

        // Whoever has it looked through meanwhile is told what is there.
        for path in [None, Some("潮風/第1巻")] {
            leaves(&[]);
            crate::folders::force_rebuild_detailed(&st.index, &st.library).await;
            if let Some(path) = path {
                crate::folders::refresh_path(&st.index, &st.library, path).await;
            }
            for _ in 0..2 {
                assert!(listed(&st, "").await.is_empty());
                // Also when it starts again meanwhile.
                crate::folders::restart(&st.index).await;
            }
            returns();
            shelf_becomes(&st, &shelf).await;
        }
    }

    #[tokio::test]
    async fn a_closed_archive_that_is_deleted_is_gone() {
        for others in [&[][..], &[("潮風/第1巻", 2)]] {
            let st = server(others);
            std::fs::create_dir_all(&st.library).unwrap();
            let archive = "坂.zip";
            let pages = ["第1巻/1.png", "第2巻/1.png"].map(|n| (n, small_page()));
            crate::thumbs::tests::write_zip(&st.library.join(archive), &pages);
            if !close(&st.library.join(archive)) {
                return;
            }
            assert_eq!(listed(&st, "").await.len(), others.len() + 1);
            for path in [archive, "坂.zip/第2巻"] {
                let (status, _) = get(&st, "book", path, 0).await;
                assert_eq!(status, StatusCode::SERVICE_UNAVAILABLE, "{path}");
            }
            std::fs::remove_file(st.library.join(archive)).unwrap();
            crate::folders::refresh_path(&st.index, &st.library, archive).await;
            for path in [archive, "坂.zip/第2巻"] {
                let (status, _) = get(&st, "book", path, 0).await;
                assert_eq!(status, StatusCode::NOT_FOUND, "{path}");
            }
            assert_eq!(listed(&st, "").await.len(), others.len());
        }
    }

    #[tokio::test]
    async fn what_cannot_be_read_is_known_after_a_restart() {
        let st = server(&[("潮風/第1巻", 2)]);
        let alone = "短編.zip";
        let page = [("1.png", small_page())];
        crate::thumbs::tests::write_zip(&st.library.join(alone), &page);
        listed(&st, "").await;
        tree::invalidate_archive_listing(&st.library.join(alone));
        if !close(&st.library.join(alone)) {
            return;
        }
        crate::folders::force_rebuild_detailed(&st.index, &st.library).await;
        let shelf = listed(&st, "").await;
        assert_eq!(shelf.len(), 2);
        for what in ["works", "book"] {
            // The first who asks gets what was saved.
            crate::folders::restart(&st.index).await;
            if what == "works" {
                assert_eq!(listed(&st, "").await, shelf);
            } else {
                let (status, _) = get(&st, what, alone, 0).await;
                assert_eq!(status, StatusCode::SERVICE_UNAVAILABLE);
            }
        }
    }

    #[tokio::test]
    async fn a_volume_in_an_archive_that_cannot_be_read_is_waited_for() {
        let st = server(&[("潮風/第1巻", 2)]);
        let archive = "坂.zip";
        let pages = ["第1巻/1.png", "第2巻/1.png"].map(|n| (n, small_page()));
        crate::thumbs::tests::write_zip(&st.library.join(archive), &pages);
        let shelf = listed(&st, "").await;
        let volume = "坂.zip/第2巻";
        let book = opened(&st, volume).await;
        tree::invalidate_archive_listing(&st.library.join(archive));
        if !close(&st.library.join(archive)) {
            return;
        }
        crate::folders::force_rebuild_detailed(&st.index, &st.library).await;
        for what in ["book", "book-previews"] {
            let (status, _) = get(&st, what, volume, 0).await;
            assert_eq!(status, StatusCode::SERVICE_UNAVAILABLE, "{what}");
            for other in ["坂.zip2/第2巻", "坂", "潮風/第2巻"] {
                let (status, _) = get(&st, what, other, 0).await;
                assert_eq!(status, StatusCode::NOT_FOUND, "{what} {other}");
            }
        }
        open(&st.library.join(archive));
        // Asking for it is enough to have it back.
        let mut status = StatusCode::SERVICE_UNAVAILABLE;
        for _ in 0..500 {
            status = get(&st, "book", volume, 20_000).await.0;
            if status != StatusCode::SERVICE_UNAVAILABLE {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
        assert_eq!(status, StatusCode::OK);
        assert_eq!(opened(&st, volume).await, book);
        assert_eq!(listed(&st, "").await, shelf);
        let (status, _) = get(&st, "book", "坂.zip/第3巻", 0).await;
        assert_eq!(status, StatusCode::NOT_FOUND);
    }

    /// `潮風` in Shift JIS, which nothing in the archive says, was read as this.
    #[tokio::test]
    async fn a_position_under_the_old_name_of_a_folder_is_one_under_the_new() {
        let st = server(&[("棚", 1)]);
        let (raw, old) = (b"\x92\xaa\x95\x97".as_slice(), "Æ¬òù");
        for zip in ["棚/潮風 第1巻.zip", "b.zip"] {
            let page = [raw, b"/001.png"].concat();
            crate::thumbs::tests::write_zip(&st.library.join(zip), &[(page, small_page())]);
        }
        let store = &st.position_store;
        let kept = || {
            let all = store.list_positions("u", None).unwrap().into_iter();
            let mut all: Vec<_> = all.map(|r| (r.folder, r.page)).collect();
            all.sort();
            all
        };
        for (page, zip) in [(1, "棚/潮風 第1巻.zip"), (2, "b.zip")] {
            store
                .put_v1("u", &format!("{zip}/{old}"), page, 9, 100)
                .unwrap();
        }
        store.put_v1("u", "棚", 3, 9, 100).unwrap();
        let now = |folder: &str| serve::folder_now(&st.library, folder);
        assert_eq!(store.rename(now).unwrap(), 2);
        let volume = "棚/潮風 第1巻.zip/潮風".to_string();
        let others = [("b.zip/潮風".to_string(), 2), ("棚".to_string(), 3)];
        let with = |page| [others.to_vec(), vec![(volume.clone(), page)]].concat();
        assert_eq!(kept(), with(1));
        // A page that is still open goes on writing the old one.
        let body = json!({"page": 5, "total": 9, "ts": 200}).to_string();
        let of_old = format!("棚/潮風 第1巻.zip/{old}");
        let put = state::put_position(store.clone(), &st.library, "u", &of_old, body.as_bytes());
        assert_eq!(put.await.status(), StatusCode::OK);
        assert_eq!(kept(), with(5));
        state::delete_positions(store.clone(), &st.library, "u", Some(&of_old)).await;
        assert_eq!(kept(), others);
        // One that stayed there, as the archive was away at the start, goes with it.
        store.put_v1("u", &of_old, 7, 9, 300).unwrap();
        state::delete_positions(store.clone(), &st.library, "u", Some(&of_old)).await;
        assert_eq!(kept(), others);
        store.rename(now).unwrap();
        assert_eq!(kept(), others);
        // What was sent before that and comes after it does not bring it back.
        for name in [&of_old, &volume] {
            let sent = br#"{"page":7,"total":9,"ts":300}"#;
            state::put_position(store.clone(), &st.library, "u", name, sent).await;
            assert_eq!(kept(), others);
        }
        // Nor does it stay when it is wiped by the name of today.
        store.put_v1("u", &of_old, 8, 9, 400).unwrap();
        state::delete_positions(store.clone(), &st.library, "u", Some(&volume)).await;
        assert_eq!(kept(), others);
    }

    #[test]
    fn a_transparent_page_is_measured_as_it_is_seen() {
        use image::DynamicImage::{ImageLumaA8, ImageRgb8, ImageRgba8};
        // Bars that reach all four edges. What is not drawn is black, too, but
        // transparent.
        let is_ink = |x: u32, y: u32| (x / 40 + y / 60) % 3 == 0;
        let clear = ImageRgba8(image::RgbaImage::from_fn(400, 600, |x, y| {
            image::Rgba([0, 0, 0, if is_ink(x, y) { 255 } else { 0 }])
        }));
        let grey = ImageLumaA8(image::GrayAlphaImage::from_fn(400, 600, |x, y| {
            image::LumaA([0, if is_ink(x, y) { 255 } else { 0 }])
        }));
        let white = ImageRgb8(image::RgbImage::from_fn(400, 600, |x, y| {
            image::Rgb([if is_ink(x, y) { 0 } else { 255 }; 3])
        }));
        let library = scratch();
        std::fs::create_dir(library.join("book")).unwrap();
        let read = |name: &str, im: image::DynamicImage| {
            im.save(library.join("book").join(name)).unwrap();
            let r = PageRef {
                part: "book".into(),
                name: name.into(),
                v: page_version(&library, "book", name),
            };
            measure(&library, &r).unwrap()
        };
        let white = read("white.png", white);
        assert_eq!(
            (white.measured.facts.w, white.measured.facts.trim),
            (400, [0.0; 4])
        );
        let (clear, grey) = (read("clear.png", clear), read("grey.png", grey));
        for (page, what) in [(&clear, "clear"), (&grey, "grey")] {
            assert_eq!(page.measured.facts, white.measured.facts, "{what}");
            let seen = |jpeg| image::load_from_memory(jpeg).unwrap().to_luma8();
            let (page, white) = (seen(&page.preview), seen(&white.preview));
            let differs = |(a, b): (&u8, &u8)| a.abs_diff(*b) > 2;
            assert!(!page.iter().zip(white.iter()).any(differs), "{what}");
        }
    }

    #[test]
    fn an_opaque_page_is_not_copied() {
        let im = image::DynamicImage::new_rgb8(30, 40);
        let at = im.as_bytes().as_ptr();
        assert_eq!(on_paper(im).as_bytes().as_ptr(), at);
    }
}
