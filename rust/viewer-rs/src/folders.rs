//! `/api/folders` — index cache machinery + response shaping (R1b).
//!
//! Ports `app/routes.py`'s `_ensure_tree_and_index`/`_folders_response`
//! contract: a cold-miss single-flight build, stale-serve while a snapshot
//! is verified once at startup, generation/`since` handling,
//! an 0.8s await budget (202 + Retry-After), generation/`since` handling,
//! sha1-ETag body cache, and the live-FS shallow fallback for `depth`
//! requests while the cache is cold.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;

use axum::{
    body::{Body, Bytes},
    http::{header, HeaderMap, HeaderValue, StatusCode},
    response::Response,
};
use serde::Serialize;
#[cfg(test)]
use serde_json::Value;
use sha1::{Digest, Sha1};
use tokio::sync::{watch, Mutex, Notify};

use crate::tree;
use bookq_core::{ComicRec, FsDir};

const INDEX_BUILD_AWAIT_SECS: f64 = 0.8;
const FOLDERS_CACHE_CONTROL: &str = "private, max-age=60";
/// #322: `folders_body_cache` byte budget per generation. A full-tree body
/// is ~14MB at real scale — per-(path,depth) lazy bodies would otherwise
/// accumulate unboundedly. On overflow the whole map is cleared (amortized;
/// entries re-mint on demand) so the cap is hard.
const BODY_CACHE_CAP: usize = 64 * 1024 * 1024;
/// How often an index looks for what could not be read for it.
const UNREAD_TRIED_SECS: u64 = 60;

pub struct IndexState {
    /// `metadata_index_cache` — check-and-swap only, never held over a build.
    cache: Mutex<Option<Arc<CacheData>>>,
    /// Single-flight cold build: `Some` while a build task is in flight.
    building: Mutex<Option<Arc<Notify>>>,
    /// Serializes cache swaps produced by full or scoped rebuilds. Tree
    /// reads only clone the current `Arc` and do not contend on this lock.
    updating: Mutex<()>,
    /// Single-flight background refresh (`index_refresh_task`).
    refreshing: Mutex<bool>,
    /// A schedule request that arrived mid-refresh — the running task
    /// re-scans once more instead of dropping the mutation for a TTL.
    refresh_pending: AtomicBool,
    /// The full rebuild that was asked for and has not begun: who asks
    /// meanwhile gets its answer too.
    next_rebuild: Mutex<Option<watch::Receiver<RebuildAnswer>>>,
}

/// `None` until the rebuild is over, then what came of it.
type RebuildAnswer = Option<Option<RebuildResult>>;

pub struct CacheData {
    /// Physical classified directory skeleton behind `tree`. Kept so a
    /// scoped refresh can patch one subtree and reuse unchanged siblings.
    pub fs: FsDir,
    /// #322: typed node tree (was `Vec<Value>` — a DOM that cost ~200-300B
    /// per leaf and was deep-cloned per serialization).
    pub tree: Vec<tree::Node>,
    /// `index.comics` — `rebuild_from_tree`'s ComicMetadata rows; M6
    /// search/facets read them straight off the cache like the Python index.
    pub comics: Vec<ComicRec>,
    /// #322: `subtree_facets` side map — path → sorted facet sets. Emitted
    /// into the JSON at serialize time (contract identical to the old
    /// `node["subtree_facets"] = facets.clone()` embed, minus the
    /// depth-multiplied string duplication).
    pub facets: tree::FacetMap,
    /// `timestamp` — epoch seconds (float precision as f64 micros); re-stamped
    /// in place by the signature gate on an unchanged tree.
    timestamp_micros: AtomicU64,
    /// `generation` — starts at 1 + archive/pdf node count (the fill-complete
    /// steady state); a verified-change refresh swaps in prev+1.
    pub generation: i64,
    /// `signature` — the post-scan compute_signature the next expiry gates on.
    pub signature: Option<String>,
    /// The folders and archives that could not be read for it.
    pub(crate) unread: Vec<PathBuf>,
    /// When they were last tried, in epoch seconds.
    tried: AtomicU64,
    /// `folders_body_cache` — (key_ns, path, depth) → (body, etag). Lives
    /// per-swap; an in-place timestamp re-stamp keeps the tree identical so
    /// hits stay semantically correct. `key_ns` mirrors Python's namespace
    /// ("v1" payloads vs the "v1-since" stale-poll envelope). `Bytes` makes
    /// every hit a refcount clone instead of a multi-MB memcpy.
    body_cache: Mutex<HashMap<(String, String, Option<i64>), (Bytes, String)>>,
    /// Byte total currently held by `body_cache` (for `BODY_CACHE_CAP`).
    body_bytes: AtomicU64,
}

impl CacheData {
    fn timestamp(&self) -> f64 {
        self.timestamp_micros.load(Ordering::Relaxed) as f64 / 1e6
    }
    fn restamp(&self) {
        self.timestamp_micros
            .store((now_secs() * 1e6) as u64, Ordering::Relaxed);
    }
    /// Age the stamp past the TTL — a `/api/v1/library/*` write must surface
    /// at the next tree read, not when the 300s TTL rolls over. The
    /// signature gate then rebuilds instead of re-stamping the same body.
    fn mark_stale(&self) {
        self.timestamp_micros.store(0, Ordering::Relaxed);
    }
    fn fresh(&self) -> bool {
        // Once built, the index is event/manual-refresh driven rather than
        // periodically re-crawled. A zero stamp is reserved for the startup
        // snapshot verification and explicit write invalidation paths.
        self.timestamp() != 0.0 && !self.is_empty()
    }
    /// An unmounted drive leaves an empty folder, and nothing tells when it is back.
    /// Whoever reads an index of nothing has the library looked at.
    fn is_empty(&self) -> bool {
        let fs = &self.fs;
        fs.files.is_empty() && fs.archives.is_empty() && fs.pdfs.is_empty() && fs.subdirs.is_empty()
    }
}

fn now_secs() -> f64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs_f64())
        .unwrap_or(0.0)
}

impl IndexState {
    pub fn new() -> Self {
        Self {
            cache: Mutex::new(None),
            building: Mutex::new(None),
            updating: Mutex::new(()),
            refreshing: Mutex::new(false),
            refresh_pending: AtomicBool::new(false),
            next_rebuild: Mutex::new(None),
        }
    }

    /// Current cache whatever its freshness (None = cold).
    pub(crate) async fn current(&self) -> Option<Arc<CacheData>> {
        self.cache.lock().await.clone()
    }

    /// Startup warmup — mirrors `warmup_metadata_index`.
    pub fn spawn_warmup(self: &Arc<Self>, library: PathBuf) {
        let st = self.clone();
        tokio::spawn(async move {
            let _ = ensure_tree_and_index(&st, &library).await;
        });
    }

    /// Nothing tells when what could not be read for the index can be read again, so
    /// that is tried now and then while somebody reads. Then the index is made again.
    fn try_unread(self: &Arc<Self>, c: &Arc<CacheData>, library: &Path) {
        let (now, tried) = (now_secs() as u64, c.tried.load(Ordering::Relaxed));
        if c.unread.is_empty() || now.saturating_sub(tried) < UNREAD_TRIED_SECS {
            return;
        }
        c.tried.store(now, Ordering::Relaxed);
        let (st, c, library) = (self.clone(), c.clone(), library.to_path_buf());
        tokio::spawn(async move {
            let is_any_open = move || c.unread.iter().any(|p| !crate::serve::is_closed(p));
            if let Ok(true) = tokio::task::spawn_blocking(is_any_open).await {
                st.schedule_refresh(&library);
            }
        });
    }

    /// `_schedule_index_refresh` — single-flight background refresh.
    /// Also kicked by `/api/v1/library/*` after a successful write; those
    /// callers need the change visible promptly, so the stamp is aged past
    /// the TTL first (the gate then rebuilds instead of re-stamping).
    /// A call that lands mid-refresh sets `refresh_pending` under the same
    /// mutex (its write already hit the FS, so the in-flight scan may or may
    /// not see it — the extra pass settles it) instead of being dropped.
    pub(crate) fn schedule_refresh(self: &Arc<Self>, library: &Path) {
        let st = self.clone();
        let d = library.to_path_buf();
        tokio::spawn(async move {
            {
                let mut r = st.refreshing.lock().await;
                if *r {
                    st.refresh_pending.store(true, Ordering::SeqCst);
                    return;
                }
                *r = true;
            }
            loop {
                if let Some(c) = st.current().await {
                    c.mark_stale();
                }
                st.refresh_pending.store(false, Ordering::SeqCst);
                background_index_refresh(&st, &d).await;
                if !st.refresh_pending.load(Ordering::SeqCst) {
                    break;
                }
            }
            {
                let mut r = st.refreshing.lock().await;
                *r = false;
                // A caller that slipped in between the last pending check
                // and this release would be dropped — reschedule for it.
                if st.refresh_pending.swap(false, Ordering::SeqCst) {
                    drop(r);
                    st.schedule_refresh(&d);
                }
            }
        });
    }
}

/// The signature that vouches for a tree, from those taken before its scan and
/// beside it. There is none when the scan had a gap (`beside` is `None` then), or
/// when they differ: a share may have been away for a moment.
fn vouching(before: Option<String>, beside: Option<String>) -> Option<String> {
    beside.filter(|beside| before.as_ref() == Some(beside))
}

/// `_background_index_refresh` — signature gate outside the lock; an
/// unchanged tree re-stamps in place, a verified change swaps with prev+1.
async fn background_index_refresh(st: &IndexState, library: &Path) {
    let cur = match st.current().await {
        Some(c) => c,
        None => return,
    };
    let sig = tokio::task::spawn_blocking({
        let d = library.to_path_buf();
        move || bookq_core::tree_signature(&d)
    })
    .await
    .ok()
    .flatten();
    if sig.is_some() {
        {
            let c = st.cache.lock().await;
            match &*c {
                // Replaced or turned fresh while the walk ran → leave it.
                Some(d) if !Arc::ptr_eq(d, &cur) || d.fresh() => return,
                Some(d) if d.signature.as_deref() == sig.as_deref() => {
                    d.restamp();
                    return;
                }
                _ => {}
            }
        }
    }
    // Full rebuild outside the cache lock, but serialized against other
    // full/scoped swaps so an older scan cannot overwrite a newer patch.
    let _write = st.updating.lock().await;
    let built = tokio::task::spawn_blocking({
        let d = library.to_path_buf();
        move || build_cache(&d, Some(&cur.fs))
    })
    .await
    .ok()
    .flatten();
    // Failure keeps the old cache, and so does a library that is away.
    let Some(mut data) = built.filter(|data| !data.is_empty()) else {
        return;
    };
    {
        let mut c = st.cache.lock().await;
        if matches!(&*c, Some(d) if d.fresh()) {
            return; // turned fresh during the scan
        }
        let prev_gen = c.as_ref().map(|d| d.generation).unwrap_or(1);
        // The signature is only a cheap change detector. Generation follows
        // the semantic tree so signature-less scoped snapshots and metadata /
        // archive-content changes stay honest after a full rebuild too.
        let changed = c.as_ref().is_some_and(|old| {
            !tree::cache_content_equal(&old.tree, &old.facets, &data.tree, &data.facets)
        });
        data.generation = if changed { prev_gen + 1 } else { prev_gen };
        data.signature = vouching(sig, data.signature);
        snapshot_save(&data);
        *c = Some(Arc::new(data));
    }
}

// ── index snapshot (fast repeat boot) ────────────────────────────────────────

/// Persisted CacheData under BOOKQ_STATE_DIR. On boot it is installed as a
/// *stale* cache and the ordinary signature-gated refresh verifies it in the
/// background: unchanged → re-stamp (seconds, done); changed (the user
/// reorganised archives while we were down) → full rebuild + prev+1 swap.
/// Self-healing with a brief stale window — semantically a TTL expiry.
fn snapshot_path() -> PathBuf {
    if cfg!(test) {
        // They run side by side, each with a library of its own.
        return PathBuf::from("/nonexistent/index-snapshot.json");
    }
    PathBuf::from(std::env::var("BOOKQ_STATE_DIR").unwrap_or_else(|_| "/var/lib/bookq".into()))
        .join("index-snapshot.json")
}
// v2: #602 — symlink classification switched to resolved-suffix with a
// name↔target category agreement rule, and archive/pdf nodes gained a
// library-boundary check. The FS signature hashes names+stat only, so a
// v1 snapshot would keep serving the old (listable-but-unservable)
// classification until the library itself changed.
// v4: names inside a ZIP are read differently (`archive::zip_names`), and the
// signature does not see that either.
const SNAPSHOT_VERSION: i64 = 4;
/// Still understood, but not up to date: shown until the rebuild it causes is
/// done. Its generation goes on, or `since=` of an open page could match by chance.
const SNAPSHOT_VERSION_OUTDATED: i64 = 3;

fn snapshot_bytes(c: &CacheData) -> Option<Vec<u8>> {
    // #322: borrowed serialization — `json!` here used to deep-clone the
    // whole tree + comics on every refresh.
    struct Snap<'a> {
        c: &'a CacheData,
    }
    impl Serialize for Snap<'_> {
        fn serialize<S: serde::Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
            use serde::ser::SerializeMap;
            let mut m = s.serialize_map(Some(7))?;
            m.serialize_entry("version", &SNAPSHOT_VERSION)?;
            m.serialize_entry("generation", &self.c.generation)?;
            m.serialize_entry("signature", &self.c.signature)?;
            m.serialize_entry(
                "tree",
                &tree::TreeSer {
                    nodes: &self.c.tree,
                    facets: &self.c.facets,
                    parent: "",
                    shallow: false,
                },
            )?;
            m.serialize_entry("comics", &self.c.comics)?;
            m.serialize_entry("fs", &self.c.fs)?;
            m.serialize_entry("unread", &self.c.unread)?;
            m.end()
        }
    }
    serde_json::to_vec(&Snap { c }).ok()
}

fn snapshot_save(c: &CacheData) {
    let Some(bytes) = snapshot_bytes(c) else {
        return;
    };
    let path = snapshot_path();
    let tmp = path.with_extension("tmp");
    if std::fs::write(&tmp, &bytes).is_ok() {
        let _ = std::fs::rename(&tmp, &path);
    }
}

fn snapshot_load() -> Option<CacheData> {
    snapshot_parse(&std::fs::read(snapshot_path()).ok()?)
}

fn snapshot_parse(bytes: &[u8]) -> Option<CacheData> {
    #[derive(serde::Deserialize)]
    struct Snap {
        version: i64,
        generation: i64,
        signature: Option<String>,
        tree: Vec<tree::NodeDe>,
        comics: Vec<ComicRec>,
        fs: FsDir,
        #[serde(default)]
        unread: Vec<PathBuf>,
    }
    // #322: one-shot parse into typed nodes (was envelope-Value + per-field
    // from_value — a second full-tree clone at boot).
    let v: Snap = serde_json::from_slice(bytes).ok()?;
    let signature = match v.version {
        SNAPSHOT_VERSION => v.signature,
        SNAPSHOT_VERSION_OUTDATED => None,
        _ => return None,
    };
    let mut interner = tree::Interner::default();
    let tree: Vec<tree::Node> = v
        .tree
        .into_iter()
        .map(|n| n.into_node(&mut interner))
        .collect();
    let facets = tree::subtree_facets(&v.comics, &mut interner);
    Some(CacheData {
        fs: v.fs,
        tree,
        comics: v.comics,
        facets,
        // Stale timestamp → the caller routes through the refresh path,
        // which re-walks the signature and rebuilds only on a real change.
        timestamp_micros: AtomicU64::new(0),
        generation: v.generation,
        signature,
        unread: v.unread,
        tried: AtomicU64::new(0),
        body_cache: Mutex::new(HashMap::new()),
        body_bytes: AtomicU64::new(0),
    })
}

/// `refresh_index` — unconditional synchronous rebuild (NOT signature
/// gated): the caller waits for the swap before replying, matching
/// `async with _index_lock` + `_scan_and_rebuild`. Generation follows the
/// same rule as the background path — verified signature change bumps
/// `prev+1`, otherwise `prev` — so `since=` tokens stay honest about a
/// tree that actually changed.
#[derive(Clone)]
pub struct RebuildResult {
    pub folders: usize,
    pub generation: i64,
    pub changed: bool,
}

async fn force_rebuild_inner(st: &Arc<IndexState>, library: &Path) -> Option<RebuildResult> {
    let last = st.current().await;
    let mut data = tokio::task::spawn_blocking({
        let d = library.to_path_buf();
        move || build_cache_authoritative(&d, last.as_ref().map(|c| &c.fs))
    })
    .await
    .ok()
    .flatten()?;
    let folders = data.comics.len();
    let result = {
        let mut c = st.cache.lock().await;
        let changed = c.as_ref().is_some_and(|old| {
            !tree::cache_content_equal(&old.tree, &old.facets, &data.tree, &data.facets)
        });
        let prev_gen = c.as_ref().map(|d| d.generation).unwrap_or(data.generation);
        data.generation = if changed { prev_gen + 1 } else { prev_gen };
        let result = RebuildResult {
            folders,
            generation: data.generation,
            changed,
        };
        snapshot_save(&data);
        *c = Some(Arc::new(data));
        result
    };
    Some(result)
}

/// The rebuild goes on when the caller hangs up: a big library takes longer
/// than the app or a proxy waits, and what was read would be thrown away, each
/// time anew. As nobody takes a rebuild back then, those that wait for their
/// turn are one. A rebuild that has begun may have passed by what the caller
/// changed just now, so it is not joined.
pub async fn force_rebuild_detailed(st: &Arc<IndexState>, library: &Path) -> Option<RebuildResult> {
    let mut answer = {
        let mut next = st.next_rebuild.lock().await;
        match &*next {
            Some(waiting) => waiting.clone(),
            None => {
                let (tell, answer) = watch::channel(None);
                *next = Some(answer.clone());
                let (st, library) = (st.clone(), library.to_path_buf());
                tokio::spawn(async move {
                    let _write = st.updating.lock().await;
                    *st.next_rebuild.lock().await = None;
                    let _ = tell.send(Some(force_rebuild_inner(&st, &library).await));
                });
                answer
            }
        }
    };
    let result = answer.wait_for(Option::is_some).await.ok()?;
    result.clone().flatten()
}

pub struct ScopedRefresh {
    pub folders: usize,
    pub generation: i64,
    pub changed: bool,
    pub partial: bool,
}

/// Synchronously refresh one normalized library-relative path. The common
/// case patches the cached physical skeleton and reassembles the tree while
/// memoized archive listings/metadata parses absorb unchanged works. If the
/// path cannot be patched consistently (or no cache exists yet), fall back
/// to the existing full rebuild so correctness never depends on path hints.
/// Like that one, it is finished when the caller hangs up.
pub async fn refresh_path(
    st: &Arc<IndexState>,
    library: &Path,
    rel: &str,
) -> Option<ScopedRefresh> {
    let (st, library, rel) = (st.clone(), library.to_path_buf(), rel.to_string());
    tokio::spawn(async move { refresh_path_inner(&st, &library, &rel).await })
        .await
        .ok()
        .flatten()
}

async fn refresh_path_inner(
    st: &Arc<IndexState>,
    library: &Path,
    rel: &str,
) -> Option<ScopedRefresh> {
    let _write = st.updating.lock().await;
    let cur = st.current().await?;
    let rel_owned = rel.trim_matches('/').to_string();
    let lib = library.to_path_buf();
    let mut fs = cur.fs.clone();
    let patched = tokio::task::spawn_blocking(move || {
        if !tree::refresh_fs_path(&mut fs, &lib, &rel_owned) {
            return None;
        }
        Some(build_cache_from_fs(&lib, fs, None))
    })
    .await
    .ok()
    .flatten();
    let Some(mut data) = patched else {
        let rebuilt = force_rebuild_inner(st, library).await?;
        return Some(ScopedRefresh {
            folders: rebuilt.folders,
            generation: rebuilt.generation,
            changed: rebuilt.changed,
            partial: false,
        });
    };
    // Those outside the path are as they were.
    let path = library.join(rel.trim_matches('/'));
    let elsewhere = cur.unread.iter().filter(|p| !p.starts_with(&path));
    let elsewhere = elsewhere.filter(|p| !data.unread.contains(p));
    let elsewhere: Vec<_> = elsewhere.cloned().collect();
    data.unread.extend(elsewhere);
    let changed = !tree::cache_content_equal(&cur.tree, &cur.facets, &data.tree, &data.facets);
    let folders = data.comics.len();
    {
        let mut c = st.cache.lock().await;
        let prev_gen = c.as_ref().map(|d| d.generation).unwrap_or(cur.generation);
        data.generation = if changed { prev_gen + 1 } else { prev_gen };
        // A scoped scan cannot update the whole-tree signature. Keep the
        // cache explicitly unverifiable rather than pretending the old
        // signature describes the new tree.
        data.signature = None;
        let generation = data.generation;
        snapshot_save(&data);
        *c = Some(Arc::new(data));
        Some(ScopedRefresh {
            folders,
            generation,
            changed,
            partial: true,
        })
    }
}

/// Attach metadata/facets and package one already-assembled tree.
fn finish_cache(
    library: &Path,
    fs: FsDir,
    mut t: Vec<tree::Node>,
    interner: &mut tree::Interner,
    signature: Option<String>,
) -> CacheData {
    // `rebuild_from_tree` (NOT `_walk`): tree-driven parse — archive
    // nodes' internal dirs produce phantom minimal records, and real
    // dirs absent from the tree are never indexed.
    let comics = tree::rebuild_index_from_tree(&t, library);
    let lookup: HashMap<String, ComicRec> =
        comics.iter().map(|c| (c.0.clone(), c.clone())).collect();
    tree::attach_metadata(&mut t, &lookup, "", interner);
    // #322: facets stay in a side map — serialized into the response by
    // path lookup instead of being cloned into every ancestor folder node.
    let facets = tree::subtree_facets(&comics, interner);
    let generation = 1 + tree::archive_node_count(&t);
    CacheData {
        fs,
        tree: t,
        comics,
        facets,
        timestamp_micros: AtomicU64::new((now_secs() * 1e6) as u64),
        generation,
        signature,
        unread: std::mem::take(&mut interner.unread),
        tried: AtomicU64::new(now_secs() as u64),
        body_cache: Mutex::new(HashMap::new()),
        body_bytes: AtomicU64::new(0),
    }
}

/// Reassemble a cache from a physical skeleton without walking unchanged
/// sibling directories. Archive listings and metadata parses are memoized
/// by file stat, so this is the cheap half of a scoped refresh.
fn build_cache_from_fs(library: &Path, fs: FsDir, signature: Option<String>) -> CacheData {
    let mut interner = tree::Interner::default();
    let t = tree::assemble_tree(&fs, library, &mut interner);
    finish_cache(library, fs, t, &mut interner, signature)
}

/// `_scan_and_rebuild` — full tree + metadata + attaches in one walk.
/// `last` is the tree there was before.
fn build_cache_inner(
    library: &Path,
    last: Option<&FsDir>,
    authoritative_media: bool,
) -> Option<CacheData> {
    // The signature walk is independent of the scan/metadata walk — run it
    // on its own thread so the two full-tree traversals overlap instead of
    // serialising back to back (each is a complete stat-walk of the volume).
    let signature_walk = {
        let d = library.to_path_buf();
        std::thread::spawn(move || bookq_core::tree_signature(&d))
    };
    let mut interner = tree::Interner::default();
    let scan = bookq_core::scan_fs_report(library)?;
    let (mut fs, closed) = (scan.tree, scan.closed);
    if let Some(last) = last {
        tree::keep_closed(&mut fs, library, &closed, last);
    }
    if authoritative_media {
        // Explicit full refreshes are authoritative. The scan already knows
        // every media path, so drop their memos before assembly without any
        // additional directory walk; unchanged files are reopened once while
        // same-stat replacements cannot survive behind a stat-only key.
        tree::invalidate_media_tree(&fs, library);
        tree::invalidate_metadata_prefix("");
    }
    let t = tree::assemble_tree(&fs, library, &mut interner);
    interner.unread.extend(closed);
    let has_gap = !interner.unread.is_empty();
    // The signature describes the disk, not the scan. Beside a tree with a gap it
    // would vouch for the gap, also after a restart, once the folder is back.
    let signature = signature_walk.join().ok().flatten().filter(|_| !has_gap);
    Some(finish_cache(library, fs, t, &mut interner, signature))
}

fn build_cache(library: &Path, last: Option<&FsDir>) -> Option<CacheData> {
    build_cache_inner(library, last, false)
}

fn build_cache_authoritative(library: &Path, last: Option<&FsDir>) -> Option<CacheData> {
    build_cache_inner(library, last, true)
}

pub enum Ensure {
    Fresh(Arc<CacheData>),
    /// Stale cache — serve it; a background refresh is already scheduled.
    Stale(Arc<CacheData>),
    /// `_IndexBuilding` — cold and still building past the 0.8s budget.
    Building,
    /// Build failed — the error propagates to the caller's 5xx.
    /// (#532: no upstream left to proxy to.)
    Failed,
}

pub async fn ensure_tree_and_index(st: &Arc<IndexState>, library: &PathBuf) -> Ensure {
    if let Some(c) = st.current().await {
        if c.fresh() {
            st.try_unread(&c, library);
            return Ensure::Fresh(c);
        }
        // The refresh that runs will do. Another pass, as after a write, would be
        // followed by the next for as long as anyone reads.
        if !*st.refreshing.lock().await {
            st.schedule_refresh(library);
        }
        return Ensure::Stale(c);
    }
    enum Role {
        Follower(Arc<Notify>),
        Builder(Arc<Notify>),
    }
    // Decide the role under the lock, but never hold the guard across the
    // build await — build_and_serve clears the flag itself at the end.
    let role = {
        let mut b = st.building.lock().await;
        match &*b {
            Some(n) => Role::Follower(n.clone()),
            None => {
                let n = Arc::new(Notify::new());
                *b = Some(n.clone());
                Role::Builder(n)
            }
        }
    };
    if let Role::Builder(n) = role {
        // Repeat-boot fast path: install a persisted snapshot as stale, then
        // let the signature-gated refresh verify it — unchanged re-stamps in
        // ~seconds, a reorganised library triggers the full rebuild+swap.
        let snap = tokio::task::spawn_blocking(snapshot_load)
            .await
            .ok()
            .flatten();
        if let Some(data) = snap {
            {
                let mut c = st.cache.lock().await;
                if c.is_none() {
                    *c = Some(Arc::new(data));
                }
            }
            *st.building.lock().await = None;
            n.notify_waiters();
            st.schedule_refresh(&library);
            return match st.current().await {
                Some(c) => Ensure::Stale(c),
                None => Ensure::Building,
            };
        }
        return build_and_serve(st, library.clone(), n).await;
    }
    let Role::Follower(follower) = role else {
        unreachable!()
    };
    let _ = tokio::time::timeout(
        std::time::Duration::from_secs_f64(INDEX_BUILD_AWAIT_SECS),
        follower.notified(),
    )
    .await;
    match st.current().await {
        Some(c) if c.fresh() => Ensure::Fresh(c),
        Some(c) => Ensure::Stale(c),
        None => Ensure::Building,
    }
}

/// Builder branch: scan outside the lock, swap under it, wake the waiters.
async fn build_and_serve(st: &Arc<IndexState>, library: PathBuf, done: Arc<Notify>) -> Ensure {
    let built = tokio::task::spawn_blocking(move || build_cache(&library, None))
        .await
        .ok()
        .flatten();
    let succeeded = built.is_some();
    {
        let mut c = st.cache.lock().await;
        let cur_fresh = matches!(&*c, Some(d) if d.fresh());
        if !cur_fresh {
            if let Some(d) = built {
                snapshot_save(&d);
                *c = Some(Arc::new(d));
            }
        }
    }
    *st.building.lock().await = None;
    done.notify_waiters();
    match st.current().await {
        Some(c) if c.fresh() => Ensure::Fresh(c),
        Some(c) => Ensure::Stale(c),
        None if !succeeded => Ensure::Failed,
        None => Ensure::Building,
    }
}

// ── _folders_response / api_folders ─────────────────────────────────────────

fn detail_response(status: StatusCode, detail: &str) -> Response {
    let body = serde_json::to_string(&serde_json::json!({"detail": detail})).unwrap();
    let mut res = Response::builder()
        .status(status)
        .body(Body::from(body))
        .unwrap();
    res.headers_mut().insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static("application/json"),
    );
    res
}

fn json_body_response(body: Bytes, etag: Option<&str>) -> Response {
    let mut res = Response::builder()
        .status(StatusCode::OK)
        .body(Body::from(body))
        .unwrap();
    res.headers_mut().insert(
        header::CONTENT_TYPE,
        HeaderValue::from_static("application/json"),
    );
    res.headers_mut().insert(
        header::CACHE_CONTROL,
        HeaderValue::from_static(FOLDERS_CACHE_CONTROL),
    );
    if let Some(e) = etag {
        res.headers_mut()
            .insert(header::ETAG, HeaderValue::from_str(e).unwrap());
    }
    res
}

fn not_modified(cache_control: &'static str, etag: Option<&str>) -> Response {
    let mut res = Response::builder()
        .status(StatusCode::NOT_MODIFIED)
        .body(Body::empty())
        .unwrap();
    res.headers_mut().insert(
        header::CACHE_CONTROL,
        HeaderValue::from_static(cache_control),
    );
    if let Some(e) = etag {
        res.headers_mut()
            .insert(header::ETAG, HeaderValue::from_str(e).unwrap());
    }
    res
}

/// `_folders_response` (v1): sha1(f"{key_ns}:{path}:{depth}:{body}")[:24] +
/// "-g{gen_int}", 304 on exact If-None-Match. Payload is the v1 envelope
/// `{kind, nodes, generation}` — `key_ns` is part of the digest so the v0
/// and v1 shapes can never collide, and so the "v1-since" stale-poll
/// envelope never aliases the bare full-tree body cached under "v1".
/// #322: payload is a borrowed `Serialize` view — no DOM clone per request.
async fn folders_response<T: Serialize + ?Sized>(
    data: &Arc<CacheData>,
    payload: &T,
    path: &str,
    depth: Option<i64>,
    headers: &HeaderMap,
    key_ns: &str,
) -> Response {
    let key = (key_ns.to_string(), path.to_string(), depth);
    let cached = {
        let bc = data.body_cache.lock().await;
        bc.get(&key).cloned()
    };
    let (body, etag) = match cached {
        Some(be) => be,
        None => {
            // json.dumps(ensure_ascii=False, separators=(",", ":")) — serde's
            // to_string already produces that exact byte shape (UTF-8 verbatim).
            let body_str = serde_json::to_string(payload).unwrap();
            let digest = Sha1::digest(
                format!("{key_ns}:{path}:{}:{body_str}", depth_repr(depth)).as_bytes(),
            );
            let etag = format!("\"{}-g{}\"", &hex24(&digest), data.generation);
            let body = Bytes::from(body_str.into_bytes());
            {
                let mut bc = data.body_cache.lock().await;
                let len = body.len() as u64;
                if data.body_bytes.load(Ordering::Relaxed) + len > BODY_CACHE_CAP as u64 {
                    bc.clear();
                    data.body_bytes.store(0, Ordering::Relaxed);
                }
                if let Some((old, _)) = bc.insert(key, (body.clone(), etag.clone())) {
                    data.body_bytes
                        .fetch_sub(old.len() as u64, Ordering::Relaxed);
                }
                data.body_bytes.fetch_add(len, Ordering::Relaxed);
            }
            (body, etag)
        }
    };
    if headers
        .get(header::IF_NONE_MATCH)
        .and_then(|v| v.to_str().ok())
        .is_some_and(|v| v.trim() == etag)
    {
        return not_modified(FOLDERS_CACHE_CONTROL, Some(&etag));
    }
    json_body_response(body, Some(&etag))
}

fn hex24(digest: &[u8]) -> String {
    digest[..12].iter().map(|b| format!("{b:02x}")).collect()
}

/// `f"{path}:{depth}:{body}"` — depth rendered the Python repr way.
fn depth_repr(depth: Option<i64>) -> String {
    match depth {
        None => "None".to_string(),
        Some(d) => d.to_string(),
    }
}

/// Live-FS fallback tail of `_folder_tree` (cold cache + depth): a single
/// iterdir level, suffix-classified, no body cache, etag without -g suffix.
/// v1: `{"kind":"children", nodes, generation: fallback_gen}` where
/// fallback_gen is the cache's generation or 0 when there is no cache.
fn live_fs_response(
    library: &Path,
    norm: &str,
    depth: i64,
    fallback_gen: i64,
    headers: &HeaderMap,
) -> Response {
    let target = if norm.is_empty() {
        library.to_path_buf()
    } else {
        library.join(norm)
    };
    let shallow = if norm.is_empty() || target.is_dir() {
        tree::shallow_live(&target).unwrap_or_default()
    } else if !target.exists() {
        return detail_response(StatusCode::NOT_FOUND, "folder not found");
    } else {
        Vec::new() // existing non-dir (archive/pdf file) → []
    };
    let payload = serde_json::json!({
        "kind": "children", "nodes": shallow, "generation": fallback_gen
    });
    let body_str = serde_json::to_string(&payload).unwrap();
    let digest = Sha1::digest(format!("v1:{norm}:{depth}:{body_str}").as_bytes());
    // #469: `-g{gen}` must ride every tree ETag — the client parses the
    // generation out of it (`render.js` /-g(\d+)/) to seed `?since=` polls;
    // a bare digest reads as stale and forces a full-tree refetch.
    let etag = format!("\"{}-g{}\"", hex24(&digest), fallback_gen);
    if headers
        .get(header::IF_NONE_MATCH)
        .and_then(|v| v.to_str().ok())
        .is_some_and(|v| v.trim() == etag)
    {
        return not_modified(FOLDERS_CACHE_CONTROL, Some(&etag));
    }
    json_body_response(body_str.into_bytes().into(), Some(&etag))
}

// ── handler ─────────────────────────────────────────────────────────────────

use crate::serve::is_within;
use crate::AppState;

/// `_require_int_literal` parity: only `-?[0-9]+` is an integer literal —
/// `+5`, ` 5`, `1.5` are 422 upstream (#326 ST201). Integer syntax that
/// overflows i64 saturates, because Python ints are arbitrary precision
/// and FastAPI accepts them (#465 — schemathesis ST202 flagged
/// `since=2**63` as a 422 when the spec's `integer` is unbounded).
fn parse_i64(v: Option<&String>) -> Result<Option<i64>, ()> {
    match v {
        None => Ok(None),
        Some(s) => {
            let neg = s.starts_with('-');
            let digits = if neg { &s[1..] } else { s.as_str() };
            if digits.is_empty() || !digits.bytes().all(|b| b.is_ascii_digit()) {
                return Err(());
            }
            Ok(Some(match digits.parse::<i64>() {
                Ok(n) if neg => -n,
                Ok(n) => n,
                Err(_) if neg => i64::MIN,
                Err(_) => i64::MAX,
            }))
        }
    }
}

/// GET /api/v1/tree — native port of `_folder_tree(v1=True)`.
pub async fn api_tree(st: &AppState, headers: &HeaderMap, q: HashMap<String, String>) -> Response {
    // Query types: path:str, depth:int|None, since:int|None. Non-integer
    // depth/since → FastAPI 422 answered locally.
    let path = q.get("path").cloned().unwrap_or_default();
    let depth = match parse_i64(q.get("depth")) {
        Ok(d) => d,
        Err(()) => return crate::serve::unprocessable("depth", "value_error", "invalid depth"),
    };
    let since = match parse_i64(q.get("since")) {
        Ok(s) => s,
        Err(()) => return crate::serve::unprocessable("since", "value_error", "invalid since"),
    };
    if let Some(d) = depth {
        if d < 1 {
            return detail_response(StatusCode::BAD_REQUEST, "depth must be >= 1");
        }
    }

    if depth.is_none() {
        // ── Full tree mode — `path` is ignored by the Python handler.
        let data = match ensure_tree_and_index(&st.index, &st.library).await {
            Ensure::Fresh(c) | Ensure::Stale(c) => c,
            Ensure::Building => {
                let mut res = Response::builder()
                    .status(StatusCode::ACCEPTED)
                    .body(Body::from(
                        serde_json::to_string(
                            &serde_json::json!({"detail": "metadata index building"}),
                        )
                        .unwrap(),
                    ))
                    .unwrap();
                res.headers_mut().insert(
                    header::CONTENT_TYPE,
                    HeaderValue::from_static("application/json"),
                );
                res.headers_mut()
                    .insert(header::RETRY_AFTER, HeaderValue::from_static("2"));
                res.headers_mut()
                    .insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
                return res;
            }
            Ensure::Failed => {
                return detail_response(StatusCode::INTERNAL_SERVER_ERROR, "index build failed")
            }
        };
        let gen_int = data.generation;
        if since == Some(gen_int) {
            return not_modified(FOLDERS_CACHE_CONTROL, None);
        }
        if since.is_some() {
            // Stale poll → same envelope, but through the body cache
            // (#221 port): the mismatch body is the whole tree plus the
            // generation — identical for every poll within a generation —
            // so serialize+sha1 once instead of a multi-MB json.dumps per
            // poller. The "v1-since" namespace keeps this dict envelope
            // from aliasing the bare-list full-tree body cached under
            // "v1"; a generation change swaps CacheData wholesale so a
            // stale body can't be served under new coordinates. The newly
            // attached ETag/Cache-Control is safe for the fill-poller —
            // it only reads body.generation and treats 304 as unchanged.
            // #322: borrowed envelope — the tree is NOT cloned into a Value
            // before serializing (the old `json!` deep-copied ~230k nodes).
            let payload = tree::EnvSer {
                kind: "tree",
                nodes: &tree::TreeSer {
                    nodes: &data.tree,
                    facets: &data.facets,
                    parent: "",
                    shallow: false,
                },
                generation: gen_int,
            };
            return folders_response(&data, &payload, "", None, &headers, "v1-since").await;
        }
        let payload = tree::EnvSer {
            kind: "tree",
            nodes: &tree::TreeSer {
                nodes: &data.tree,
                facets: &data.facets,
                parent: "",
                shallow: false,
            },
            generation: gen_int,
        };
        return folders_response(&data, &payload, "", None, &headers, "v1").await;
    }

    // ── Shallow mode (depth >= 1).
    let depth = depth.unwrap();
    let norm = path.trim_end_matches('/').to_string();
    // Dot-prefixed components are never listable — `.bookq-uploads` live
    // session ids must not be enumerable through the tree API either (404
    // keeps the dir invisible, same as the listing filters).
    if crate::serve::has_dot_component(&norm) {
        return detail_response(StatusCode::NOT_FOUND, "folder not found");
    }
    let target = if norm.is_empty() {
        st.library.clone()
    } else {
        st.library.join(&norm)
    };
    if !is_within(&st.library, &target) {
        return detail_response(StatusCode::FORBIDDEN, "path outside library dir");
    }
    match st.index.current().await {
        Some(data) if data.fresh() => {
            let children: &[tree::Node] = if norm.is_empty() {
                &data.tree
            } else {
                match tree::find_tree_node(&data.tree, &norm, "") {
                    Some(tree::Node::Folder(f)) => &f.children,
                    _ => return detail_response(StatusCode::NOT_FOUND, "folder not found"),
                }
            };
            // `shallow_from_tree`: folder children only, `children: []`,
            // every other field (thumb/metadata/subtree_facets) intact.
            let payload = tree::EnvSer {
                kind: "children",
                nodes: &tree::TreeSer {
                    nodes: children,
                    facets: &data.facets,
                    parent: &norm,
                    shallow: true,
                },
                generation: data.generation,
            };
            folders_response(&data, &payload, &norm, Some(depth), &headers, "v1").await
        }
        // Cold/stale → live-FS one-level listing (never waits on the scan).
        // fallback_gen = cache's generation when a (stale) cache exists, else 0.
        other => {
            let fallback_gen = match &other {
                Some(d) => d.generation,
                None => 0,
            };
            live_fs_response(&st.library, &norm, depth, fallback_gen, &headers)
        }
    }
}

/// `wait=True` variant — PUT handlers can't answer 202, so they ride an
/// in-flight build to completion (no await budget).
pub async fn ensure_tree_and_index_wait(
    st: &Arc<IndexState>,
    library: &PathBuf,
) -> Option<Arc<CacheData>> {
    match ensure_tree_and_index(st, library).await {
        Ensure::Fresh(c) | Ensure::Stale(c) => return Some(c),
        Ensure::Failed => return None,
        Ensure::Building => {}
    }
    // Build already in flight by someone else — wait on its Notify.
    let follower = {
        let b = st.building.lock().await;
        b.as_ref().cloned()
    };
    if let Some(n) = follower {
        n.notified().await;
    }
    st.current().await
}

/// The index is what was saved of it, as after a restart.
#[cfg(test)]
pub(crate) async fn restart(st: &IndexState) {
    let mut c = st.cache.lock().await;
    let saved = snapshot_bytes(c.as_ref().unwrap()).unwrap();
    *c = Some(Arc::new(snapshot_parse(&saved).unwrap()));
}

/// Test-only CacheData carrying just `comics` — search/facets unit tests
/// exercise the index consumers without a real tree/signature.
#[cfg(test)]
pub(crate) fn test_cache_data(comics: Vec<ComicRec>) -> CacheData {
    CacheData {
        fs: FsDir {
            files: vec![],
            archives: vec![],
            pdfs: vec![],
            subdirs: vec![],
        },
        tree: Vec::new(),
        comics,
        facets: HashMap::new(),
        timestamp_micros: AtomicU64::new((now_secs() * 1e6) as u64),
        generation: 1,
        signature: None,
        unread: Vec::new(),
        tried: AtomicU64::new(0),
        body_cache: Mutex::new(HashMap::new()),
        body_bytes: AtomicU64::new(0),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use http_body_util::BodyExt;

    fn test_data(tree: Vec<tree::Node>, generation: i64) -> Arc<CacheData> {
        Arc::new(CacheData {
            fs: FsDir {
                files: vec![],
                archives: vec![],
                pdfs: vec![],
                subdirs: vec![],
            },
            tree,
            comics: Vec::new(),
            facets: HashMap::new(),
            timestamp_micros: AtomicU64::new((now_secs() * 1e6) as u64),
            generation,
            signature: None,
            unread: Vec::new(),
            tried: AtomicU64::new(0),
            body_cache: Mutex::new(HashMap::new()),
            body_bytes: AtomicU64::new(0),
        })
    }

    async fn body_bytes(res: Response) -> Vec<u8> {
        res.into_body().collect().await.unwrap().to_bytes().to_vec()
    }

    /// #465 ST202: the spec's `integer` is unbounded — values beyond i64
    /// must saturate like Python's arbitrary-precision ints, not 422.
    #[test]
    fn parse_i64_saturates_overflow() {
        let s = |v: &str| Some(v.to_string());
        assert_eq!(parse_i64(None).unwrap(), None);
        assert_eq!(parse_i64(s("5").as_ref()).unwrap(), Some(5));
        assert_eq!(parse_i64(s("-7").as_ref()).unwrap(), Some(-7));
        assert_eq!(
            parse_i64(s("9223372036854775808").as_ref()).unwrap(),
            Some(i64::MAX)
        );
        assert_eq!(
            parse_i64(s("-99999999999999999999").as_ref()).unwrap(),
            Some(i64::MIN)
        );
        assert_eq!(
            parse_i64(s("-9223372036854775808").as_ref()).unwrap(),
            Some(i64::MIN)
        );
        // #326 literal parity: `+5`/whitespace are 422 upstream.
        assert!(parse_i64(s("+5").as_ref()).is_err());
        assert!(parse_i64(s(" 5").as_ref()).is_err());
        assert!(parse_i64(s("5 ").as_ref()).is_err());
        assert!(parse_i64(s("abc").as_ref()).is_err());
        assert!(parse_i64(s("1.5").as_ref()).is_err());
        assert!(parse_i64(s("").as_ref()).is_err());
        assert!(parse_i64(s("-").as_ref()).is_err());
        assert!(parse_i64(s("+").as_ref()).is_err());
        assert!(parse_i64(s("--5").as_ref()).is_err());
    }

    fn test_folder(name: &str) -> tree::Node {
        tree::Node::Folder(Box::new(tree::FolderNode {
            name: name.into(),
            children: vec![],
            thumb: None,
            thumbs: vec![],
            archive: false,
            pdf: false,
            has_metadata: false,
            metadata: None,
        }))
    }

    /// #221 port: the ?since stale-poll envelope rides the body cache —
    /// one serialization per generation, ETag/304/Cache-Control attached,
    /// namespaced so it can never alias the bare full-tree body.
    #[tokio::test]
    async fn since_payload_is_cached_with_conditional_headers() {
        let data = test_data(vec![test_folder("a")], 7);
        let payload = serde_json::json!({
            "kind": "tree", "nodes": [{"name":"a","type":"folder","children":[]}], "generation": data.generation
        });
        let empty = HeaderMap::new();

        // First stale poll: serialized + etag minted.
        let r1 = folders_response(&data, &payload, "", None, &empty, "v1-since").await;
        assert_eq!(r1.status(), StatusCode::OK);
        let etag = r1
            .headers()
            .get(header::ETAG)
            .unwrap()
            .to_str()
            .unwrap()
            .to_string();
        assert!(etag.starts_with('"') && etag.ends_with("-g7\""), "{etag}");
        assert_eq!(
            r1.headers().get(header::CACHE_CONTROL).unwrap(),
            FOLDERS_CACHE_CONTROL
        );
        let body1 = body_bytes(r1).await;
        let v1: Value = serde_json::from_slice(&body1).unwrap();
        assert_eq!(v1["kind"], "tree");
        assert_eq!(v1["generation"], 7);

        // Second poll: the cached body is served byte-identically.
        let r2 = folders_response(&data, &payload, "", None, &empty, "v1-since").await;
        assert_eq!(r2.headers().get(header::ETAG).unwrap(), &etag);
        assert_eq!(body_bytes(r2).await, body1);
        assert_eq!(data.body_cache.lock().await.len(), 1);

        // If-None-Match → 304 with the generation-suffixed etag echoed.
        let mut inm = HeaderMap::new();
        inm.insert(header::IF_NONE_MATCH, HeaderValue::from_str(&etag).unwrap());
        let r3 = folders_response(&data, &payload, "", None, &inm, "v1-since").await;
        assert_eq!(r3.status(), StatusCode::NOT_MODIFIED);
        assert_eq!(r3.headers().get(header::ETAG).unwrap(), &etag);
        assert!(body_bytes(r3).await.is_empty());
    }

    /// The "v1-since" envelope can never alias the bare full-tree body:
    /// identical payload under a different namespace yields a different ETag.
    #[tokio::test]
    async fn namespace_separates_cached_bodies() {
        let data = test_data(vec![], 3);
        let payload = serde_json::json!({"kind": "tree", "nodes": [], "generation": 3});
        let empty = HeaderMap::new();

        let rs = folders_response(&data, &payload, "", None, &empty, "v1-since").await;
        let rv = folders_response(&data, &payload, "", None, &empty, "v1").await;
        let e_since = rs
            .headers()
            .get(header::ETAG)
            .unwrap()
            .to_str()
            .unwrap()
            .to_string();
        let e_v1 = rv
            .headers()
            .get(header::ETAG)
            .unwrap()
            .to_str()
            .unwrap()
            .to_string();
        assert_ne!(e_since, e_v1);
        assert_eq!(data.body_cache.lock().await.len(), 2);
    }

    fn tmp_library(tag: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!(
            "bookq-folders-test-{tag}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn an_index_that_read_names_differently_is_only_shown_until_the_next() {
        let of = |version: i64| {
            let snapshot = serde_json::json!({
                "version": version, "generation": 7, "signature": "abc", "tree": [],
                "comics": [], "fs": {"files": [], "archives": [], "pdfs": [], "subdirs": []},
            });
            let data = snapshot_parse(&serde_json::to_vec(&snapshot).unwrap())?;
            Some((data.generation, data.signature))
        };
        assert_eq!(of(SNAPSHOT_VERSION), Some((7, Some("abc".into()))));
        // Without a signature nothing vouches for it: it is made again.
        assert_eq!(of(SNAPSHOT_VERSION_OUTDATED), Some((7, None)));
        assert_eq!(of(2), None);
        assert_eq!(of(SNAPSHOT_VERSION + 1), None);
    }

    #[test]
    fn nothing_vouches_for_an_index_with_a_gap() {
        use std::os::unix::fs::PermissionsExt;
        let library = tmp_library("gap");
        for series in ["open", "closed"] {
            std::fs::create_dir(library.join(series)).unwrap();
            std::fs::write(library.join(series).join("p1.png"), b"x").unwrap();
        }
        let closed = library.join("closed");
        let mode = |mode| std::fs::set_permissions(&closed, PermissionsExt::from_mode(mode));
        mode(0o000).unwrap();
        // Root reads everything.
        let is_closed = std::fs::read_dir(&closed).is_err();
        let with_gap = build_cache(&library, None);
        mode(0o755).unwrap();
        let whole = build_cache(&library, None).unwrap();
        let _ = std::fs::remove_dir_all(&library);

        let with_gap = with_gap.expect("the rest can be read");
        assert_eq!(with_gap.tree.len(), if is_closed { 1 } else { 2 });
        assert_eq!(with_gap.signature.is_none(), is_closed);
        assert_eq!(whole.tree.len(), 2);
        assert!(whole.signature.is_some());
    }

    #[test]
    fn nothing_vouches_for_an_archive_that_could_not_be_read() {
        use std::os::unix::fs::PermissionsExt;
        let library = tmp_library("unread");
        let page = [("1.png", b"x".to_vec())];
        crate::thumbs::tests::write_zip(&library.join("a.zip"), &page);
        std::fs::write(library.join("b.pdf"), b"1 0 obj << /Type /Page >> endobj").unwrap();
        // Broken for good, and nothing to look at: that is all there is to know.
        std::fs::write(library.join("c.zip"), b"no archive").unwrap();
        std::fs::write(library.join("d.pdf"), b"no document").unwrap();
        crate::thumbs::tests::write_zip(&library.join("e.zip"), &[("1.txt", b"x".to_vec())]);
        for name in ["a.zip", "b.pdf"] {
            let file = library.join(name);
            let mode = |mode| std::fs::set_permissions(&file, PermissionsExt::from_mode(mode));
            tree::invalidate_archive_listing(&file);
            bookq_core::invalidate_pdf_page_count(&file);
            mode(0o000).unwrap();
            let is_closed = std::fs::File::open(&file).is_err();
            let with_gap = build_cache(&library, None).unwrap();
            mode(0o644).unwrap();
            assert_eq!(with_gap.signature.is_none(), is_closed, "{name}");
            let whole = build_cache(&library, None).unwrap();
            assert!(whole.signature.is_some(), "{name}");
            let folder = whole.tree.iter().find(|n| n.name() == name).unwrap();
            assert_eq!(folder.as_folder().unwrap().children.len(), 1, "{name}");
        }
        let _ = std::fs::remove_dir_all(&library);
    }

    #[test]
    fn only_a_library_that_stood_still_vouches_for_its_tree() {
        let of = |s: &str| Some(s.to_string());
        assert_eq!(vouching(of("a"), of("a")), of("a"));
        assert_eq!(vouching(of("a"), of("b")), None);
        assert_eq!(vouching(of("a"), None), None);
        assert_eq!(vouching(None, of("a")), None);
    }

    #[tokio::test]
    async fn a_folder_that_was_closed_for_a_while_comes_back() {
        use std::os::unix::fs::PermissionsExt;
        let library = tmp_library("reopened");
        for series in ["open", "closed"] {
            std::fs::create_dir(library.join(series)).unwrap();
            std::fs::write(library.join(series).join("p1.png"), b"x").unwrap();
        }
        let closed = library.join("closed");
        let mode = |mode| std::fs::set_permissions(&closed, PermissionsExt::from_mode(mode));
        let st = Arc::new(IndexState::new());
        *st.cache.lock().await = Some(Arc::new(build_cache(&library, None).unwrap()));
        let refreshed = || async {
            st.current().await.unwrap().mark_stale();
            background_index_refresh(&st, &library).await;
            st.current().await.unwrap()
        };
        mode(0o000).unwrap();
        if std::fs::read_dir(&closed).is_err() {
            let with_gap = refreshed().await;
            // Known from before, it stays.
            assert_eq!((with_gap.tree.len(), &with_gap.signature), (2, &None));
            assert_eq!(with_gap.unread, [closed.clone()]);
            // Whoever only reads meanwhile asks for no further pass.
            with_gap.mark_stale();
            *st.refreshing.lock().await = true;
            ensure_tree_and_index(&st, &library).await;
            tokio::task::yield_now().await;
            assert!(!st.refresh_pending.load(Ordering::SeqCst));
            *st.refreshing.lock().await = false;
        }
        // As after a start with the folder closed.
        *st.cache.lock().await = Some(Arc::new(build_cache(&library, None).unwrap()));
        mode(0o755).unwrap();
        // A minute later the first who reads sets it going.
        st.current()
            .await
            .unwrap()
            .tried
            .store(0, Ordering::Relaxed);
        for _ in 0..500 {
            ensure_tree_and_index(&st, &library).await;
            if st.current().await.unwrap().signature.is_some() {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
        let whole = st.current().await.unwrap();
        assert_eq!(whole.tree.len(), 2);
        assert!(whole.signature.is_some() && whole.unread.is_empty());
        let _ = std::fs::remove_dir_all(&library);
    }

    #[tokio::test]
    async fn scoped_then_full_rebuild_tracks_semantic_generation() {
        let library = tmp_library("generation");
        std::fs::create_dir_all(library.join("series")).unwrap();
        std::fs::write(library.join("series/p1.png"), b"x").unwrap();
        let st = Arc::new(IndexState::new());
        let initial = build_cache(&library, None).unwrap();
        *st.cache.lock().await = Some(Arc::new(initial));
        let g0 = st.current().await.unwrap().generation;

        std::fs::write(library.join("series/p2.png"), b"x").unwrap();
        let scoped = refresh_path(&st, &library, "series/p2.png").await.unwrap();
        assert!(scoped.partial);
        assert!(scoped.changed);
        assert!(scoped.generation > g0);
        assert!(st.current().await.unwrap().signature.is_none());

        // A full rebuild after a scoped refresh can no longer use the old
        // whole-tree signature as proof. It must still notice the semantic
        // tree change and publish a newer generation.
        std::fs::write(library.join("series/p3.png"), b"x").unwrap();
        let full = force_rebuild_detailed(&st, &library).await.unwrap();
        assert!(full.changed);
        assert!(full.generation > scoped.generation);

        // The same semantic comparison suppresses pointless client reloads
        // for a no-op explicit full rebuild.
        let noop = force_rebuild_detailed(&st, &library).await.unwrap();
        assert!(!noop.changed);
        assert_eq!(noop.generation, full.generation);

        let _ = std::fs::remove_dir_all(&library);
    }

    /// A library of one work, its index, and a second work the index lacks.
    async fn library_with_news(tag: &str) -> (PathBuf, Arc<IndexState>) {
        let library = tmp_library(tag);
        std::fs::create_dir(library.join("old")).unwrap();
        std::fs::write(library.join("old/p1.png"), b"x").unwrap();
        let st = Arc::new(IndexState::new());
        *st.cache.lock().await = Some(Arc::new(build_cache(&library, None).unwrap()));
        std::fs::create_dir(library.join("new")).unwrap();
        std::fs::write(library.join("new/p1.png"), b"x").unwrap();
        (library, st)
    }

    async fn ask_and_hang_up(asked: impl std::future::Future) {
        let mut asked = std::pin::pin!(asked);
        std::future::poll_fn(|cx| {
            assert!(asked.as_mut().poll(cx).is_pending(), "answered at once");
            std::task::Poll::Ready(())
        })
        .await;
    }

    /// Whether the index comes to hold both works within a few seconds.
    async fn news_arrives(st: &IndexState) -> bool {
        for _ in 0..500 {
            if st.current().await.unwrap().tree.len() == 2 {
                return true;
            }
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
        false
    }

    /// The app gives up after a minute, and a big library takes longer: the
    /// handler is dropped, and what was read until then must not be lost.
    #[tokio::test]
    async fn a_full_rebuild_is_finished_after_the_caller_hung_up() {
        let (library, st) = library_with_news("hung-up-full").await;
        ask_and_hang_up(force_rebuild_detailed(&st, &library)).await;
        assert!(news_arrives(&st).await);
        let _ = std::fs::remove_dir_all(&library);
    }

    #[tokio::test]
    async fn a_scoped_refresh_is_finished_after_the_caller_hung_up() {
        let (library, st) = library_with_news("hung-up-scoped").await;
        ask_and_hang_up(refresh_path(&st, &library, "new")).await;
        assert!(news_arrives(&st).await);
        let _ = std::fs::remove_dir_all(&library);
    }

    /// Those who ask while a rebuild is still to begin share it: nobody who
    /// hangs up takes theirs back any more, and each reads every archive.
    #[tokio::test]
    async fn those_who_ask_before_a_full_rebuild_begins_share_it() {
        let (library, st) = library_with_news("shared").await;
        let busy = st.updating.lock().await;
        let ask = || {
            let (st, library) = (st.clone(), library.clone());
            tokio::spawn(async move { force_rebuild_detailed(&st, &library).await.unwrap() })
        };
        let asked = [ask(), ask(), ask()];
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        drop(busy);
        for answer in asked {
            // A rebuild of its own would find nothing new after the first.
            assert!(answer.await.unwrap().changed);
        }
        let _ = std::fs::remove_dir_all(&library);
    }

    /// One that has begun may have passed by what was added since.
    #[tokio::test]
    async fn a_full_rebuild_that_has_begun_is_not_joined() {
        let (library, st) = library_with_news("begun").await;
        let ask = || {
            let (st, library) = (st.clone(), library.clone());
            tokio::spawn(async move { force_rebuild_detailed(&st, &library).await.unwrap() })
        };
        // It begins, and cannot go on without the cache.
        let cache = st.cache.lock().await;
        let begun = ask();
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        assert!(st.updating.try_lock().is_err(), "it has not begun");
        let late = ask();
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        drop(cache);
        assert!(begun.await.unwrap().changed);
        // Its own: after the first there is nothing new to find.
        assert!(!late.await.unwrap().changed);
        let _ = std::fs::remove_dir_all(&library);
    }
}
