//! `/api/folders` tree + index assembly — R1b of issue #163.
//!
//! Ports `app/scanner.py::scan_tree` (node shapes, single-child flattening,
//! cover fields, archive/PDF virtual folders) plus the metadata attach and
//! subtree facets from `app/routes.py`/`app/metadata`.
//!
//! #322: nodes are a typed model (`Node`/`FolderNode`), NOT `serde_json::Value`.
//! The JSON contract is emitted through borrowed `Serialize` views
//! (`TreeSer`/`EnvSer`), so a full-tree response serializes straight off the
//! cached structure — no per-request DOM deep-clone — and `subtree_facets`
//! lives in a side `FacetMap` looked up by path during serialization instead
//! of a `facets.clone()` embedded into every ancestor folder node.
//! Repeated strings (page names like `001.jpg`, artist/tag values) are
//! interned once per build (`Interner`) and shared via `Arc<str>`.

use std::collections::{HashMap, HashSet, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::{Arc, LazyLock, Mutex};

use serde::ser::{SerializeMap, SerializeSeq};
use serde::{Deserialize, Serialize, Serializer};
use serde_json::{Map, Value};

use bookq_core::{self, ComicRec, FsDir};

use crate::serve::{read_archive_entries, suffix_is_epub};

const ARCHIVE_TREE_MAX_DEPTH: usize = 32;

/// Per-build string interner — identical names/values share one `Arc<str>`
/// allocation for the lifetime of the built tree + facet map. Dropped with
/// the build; the `Arc`s it handed out live on inside `CacheData`.
#[derive(Default)]
pub struct Interner {
    map: HashMap<Box<str>, Arc<str>>,
    /// The archives and PDFs that could not be read: the tree does not show what is
    /// in them.
    pub unread: Vec<PathBuf>,
}

impl Interner {
    pub fn intern(&mut self, s: &str) -> Arc<str> {
        if let Some(a) = self.map.get(s) {
            return a.clone();
        }
        let a: Arc<str> = Arc::from(s);
        self.map.insert(Box::from(&*a), a.clone());
        a
    }
}

// ── typed node model ────────────────────────────────────────────────────────

/// `metadata` object for a folder whose ComicRec has `has_metadata`.
/// `folder_path`/`folder_name` are emitted from serialization context
/// (folder_name is stored — a flattened `a/b` node name differs from the
/// record's basename).
pub struct NodeMeta {
    pub folder_name: Box<str>,
    pub title_jp: Box<str>,
    pub title_en: Box<str>,
    pub artist: Vec<Arc<str>>,
    pub tags: Vec<Arc<str>>,
    pub source: Box<str>,
    pub pages: i64,
}

pub struct FolderNode {
    pub name: Arc<str>,
    pub children: Vec<Node>,
    /// `thumb` — emitted as string or null (always present).
    pub thumb: Option<Arc<str>>,
    /// `thumbs` — emitted only when len >= 2 (contract).
    pub thumbs: Vec<Arc<str>>,
    /// `archive: true` — virtual folder backed by zip/cbz/rar/epub (and pdf).
    pub archive: bool,
    /// `pdf: true` — emitted only on pdf nodes.
    pub pdf: bool,
    /// `has_metadata` — always emitted on folders once the index is attached.
    pub has_metadata: bool,
    /// `metadata` — emitted only when the comic record carries metadata.
    pub metadata: Option<Box<NodeMeta>>,
}

pub enum Node {
    Image { name: Arc<str> },
    Folder(Box<FolderNode>),
}

impl Node {
    pub fn name(&self) -> &str {
        match self {
            Node::Image { name } => name,
            Node::Folder(f) => &f.name,
        }
    }
    pub fn as_folder(&self) -> Option<&FolderNode> {
        match self {
            Node::Folder(f) => Some(f),
            _ => None,
        }
    }
    pub fn is_folder(&self) -> bool {
        matches!(self, Node::Folder(_))
    }
    fn as_folder_mut(&mut self) -> Option<&mut FolderNode> {
        match self {
            Node::Folder(f) => Some(f),
            _ => None,
        }
    }
    fn set_name(&mut self, name: Arc<str>) {
        match self {
            Node::Image { name: n } => *n = name,
            Node::Folder(f) => f.name = name,
        }
    }
}

fn arc_vec_eq(a: &[Arc<str>], b: &[Arc<str>]) -> bool {
    a.len() == b.len()
        && a.iter()
            .zip(b.iter())
            .all(|(x, y)| x.as_ref() == y.as_ref())
}

fn node_meta_eq(a: &NodeMeta, b: &NodeMeta) -> bool {
    a.folder_name == b.folder_name
        && a.title_jp == b.title_jp
        && a.title_en == b.title_en
        && arc_vec_eq(&a.artist, &b.artist)
        && arc_vec_eq(&a.tags, &b.tags)
        && a.source == b.source
        && a.pages == b.pages
}

/// Semantic tree equality across independent builds/interners. Used by a
/// scoped refresh to avoid publishing a new generation for a no-op scan.
pub fn nodes_equal(a: &[Node], b: &[Node]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    a.iter().zip(b.iter()).all(|(x, y)| match (x, y) {
        (Node::Image { name: x }, Node::Image { name: y }) => x.as_ref() == y.as_ref(),
        (Node::Folder(x), Node::Folder(y)) => {
            x.name.as_ref() == y.name.as_ref()
                && x.thumb.as_deref() == y.thumb.as_deref()
                && arc_vec_eq(&x.thumbs, &y.thumbs)
                && x.archive == y.archive
                && x.pdf == y.pdf
                && x.has_metadata == y.has_metadata
                && match (&x.metadata, &y.metadata) {
                    (None, None) => true,
                    (Some(mx), Some(my)) => node_meta_eq(mx, my),
                    _ => false,
                }
                && nodes_equal(&x.children, &y.children)
        }
        _ => false,
    })
}

fn facet_set_eq(a: &FacetSet, b: &FacetSet) -> bool {
    arc_vec_eq(&a.artists, &b.artists) && arc_vec_eq(&a.tags, &b.tags)
}

pub fn facets_equal(a: &FacetMap, b: &FacetMap) -> bool {
    a.len() == b.len()
        && a.iter()
            .all(|(path, fa)| b.get(&**path).is_some_and(|fb| facet_set_eq(fa, fb)))
}

/// Equality for everything the tree response derives from the cache. The
/// nodes carry per-work metadata, but flattened intermediate directories can
/// contribute only through the side facet map; comparing nodes alone would
/// miss that user-visible filter change.
pub fn cache_content_equal(
    a_nodes: &[Node],
    a_facets: &FacetMap,
    b_nodes: &[Node],
    b_facets: &FacetMap,
) -> bool {
    nodes_equal(a_nodes, b_nodes) && facets_equal(a_facets, b_facets)
}

// ── construction (scan_fs → nodes) ───────────────────────────────────────────

fn image_node(name: &str, interner: &mut Interner) -> Node {
    Node::Image {
        name: interner.intern(name),
    }
}

/// `_first_image_of` — first image child, or `"<child>/<child.thumb>"`.
fn first_image_of(children: &[Node]) -> Option<String> {
    for child in children {
        match child {
            Node::Image { name } => return Some(name.to_string()),
            Node::Folder(f) => {
                if let Some(t) = &f.thumb {
                    return Some(format!("{}/{}", f.name, t));
                }
            }
        }
    }
    None
}

/// `folder_cover_fields` — (thumb, thumbs). thumbs kept only when 2+ exist.
fn folder_cover_fields(
    children: &[Node],
    interner: &mut Interner,
) -> (Option<Arc<str>>, Vec<Arc<str>>) {
    let thumb = first_image_of(children).map(|s| interner.intern(&s));
    let mut sub: Vec<Arc<str>> = Vec::new();
    for child in children {
        if let Node::Folder(f) = child {
            if f.thumb.is_some() {
                let joined = format!("{}/{}", f.name, f.thumb.as_ref().unwrap());
                sub.push(interner.intern(&joined));
            }
        }
        if sub.len() >= 9 {
            break;
        }
    }
    (thumb, if sub.len() >= 2 { sub } else { Vec::new() })
}

fn folder_node(name: &str, children: Vec<Node>, interner: &mut Interner) -> Node {
    let (thumb, thumbs) = folder_cover_fields(&children, interner);
    Node::Folder(Box::new(FolderNode {
        name: interner.intern(name),
        children,
        thumb,
        thumbs,
        archive: false,
        pdf: false,
        has_metadata: false,
        metadata: None,
    }))
}

/// `build_archive_tree` — nested folder tree from finalized entry names.
fn build_archive_tree<S: AsRef<str>>(entries: &[S], interner: &mut Interner) -> Vec<Node> {
    #[derive(Default)]
    struct Dir {
        files: Vec<String>,
        file_set: HashSet<String>,
        dirs: HashMap<String, Dir>,
    }
    let mut root = Dir::default();
    for name in entries {
        let name = name.as_ref();
        if name.is_empty() || name.ends_with('/') {
            continue;
        }
        let parts: Vec<&str> = name.split('/').collect();
        if parts
            .iter()
            .any(|p| p.is_empty() || *p == "." || *p == "..")
        {
            continue;
        }
        if parts.len() - 1 > ARCHIVE_TREE_MAX_DEPTH {
            let tail = parts[ARCHIVE_TREE_MAX_DEPTH..].join("/");
            let mut p: Vec<String> = parts[..ARCHIVE_TREE_MAX_DEPTH]
                .iter()
                .map(|s| s.to_string())
                .collect();
            p.push(tail);
            let refs: Vec<&str> = p.iter().map(|s| s.as_str()).collect();
            insert(&mut root, &refs);
            continue;
        }
        insert(&mut root, &parts);
    }
    fn insert(root: &mut Dir, parts: &[&str]) {
        let mut node = root;
        for part in &parts[..parts.len() - 1] {
            node = node.dirs.entry(part.to_string()).or_default();
        }
        let leaf = parts[parts.len() - 1];
        if !leaf.is_empty() && node.file_set.insert(leaf.to_string()) {
            node.files.push(leaf.to_string());
        }
    }
    fn build(node: &Dir, interner: &mut Interner) -> Vec<Node> {
        let mut files = node.files.clone();
        files.sort_by(|a, b| bookq_core::natural_cmp(a, b));
        let mut children: Vec<Node> = files.iter().map(|n| image_node(n, interner)).collect();
        let mut dirnames: Vec<&String> = node.dirs.keys().collect();
        dirnames.sort_by(|a, b| bookq_core::natural_cmp(a, b));
        for d in dirnames {
            children.push(folder_node(d, build(&node.dirs[d], interner), interner));
        }
        children
    }
    if entries.is_empty() {
        return Vec::new();
    }
    build(&root, interner)
}

// ── archive listing memo ────────────────────────────────────────────────────
//
// `bookq_core::open_archive` is an 8-entry serving LRU: a full library scan
// walks thousands of archives and evicts every row before the next rebuild,
// so each refresh used to re-parse every central directory / RAR header.
// The tree builder only needs the finalized image-entry list, which is cheap
// to keep keyed by `(canonical path, mtime_ns, size)`. No file descriptors or
// archive parsers are retained here.
type ArchiveListKey = (String, u64, u64);
type ArchiveEntries = Arc<Vec<Arc<str>>>;

struct ArchiveListMemo {
    map: HashMap<ArchiveListKey, ArchiveEntries>,
    lru: VecDeque<ArchiveListKey>,
    bytes: usize,
}

static ARCHIVE_LIST_MEMO: LazyLock<Mutex<ArchiveListMemo>> = LazyLock::new(|| {
    Mutex::new(ArchiveListMemo {
        map: HashMap::new(),
        lru: VecDeque::new(),
        bytes: 0,
    })
});

const ARCHIVE_LIST_MEMO_MAX: usize = 4096;
const ARCHIVE_LIST_MEMO_BYTES_MAX: usize = 64 * 1024 * 1024;

fn archive_list_key(path: &Path) -> Option<ArchiveListKey> {
    let st = path.metadata().ok()?;
    let mtime_ns = st
        .modified()
        .ok()?
        .duration_since(std::time::UNIX_EPOCH)
        .ok()?
        .as_nanos() as u64;
    let resolved = path.canonicalize().unwrap_or_else(|_| path.to_path_buf());
    Some((resolved.to_string_lossy().into_owned(), mtime_ns, st.len()))
}

fn archive_entries_cost(entries: &[Arc<str>]) -> usize {
    // Chars plus a small per-entry allocation/boxing allowance. This is a
    // memory budget heuristic, not an exact allocator accounting.
    entries.iter().map(|e| e.len() + 16).sum()
}

/// `None` when the archive cannot be read just now. That is not kept: it would be
/// empty for as long as the file stays as it is.
pub(crate) fn cached_archive_entries(path: &Path) -> Option<ArchiveEntries> {
    let Some(key) = archive_list_key(path) else {
        let entries = read_archive_entries(path)?;
        return Some(Arc::new(entries.into_iter().map(Arc::from).collect()));
    };
    if let Ok(mut memo) = ARCHIVE_LIST_MEMO.lock() {
        if let Some(hit) = memo.map.get(&key).cloned() {
            if let Some(pos) = memo.lru.iter().position(|k| *k == key) {
                let k = memo.lru.remove(pos).unwrap();
                memo.lru.push_back(k);
            }
            return Some(hit);
        }
    }
    let entries: ArchiveEntries = Arc::new(
        read_archive_entries(path)?
            .into_iter()
            .map(Arc::from)
            .collect(),
    );
    let cost = archive_entries_cost(&entries);
    if let Ok(mut memo) = ARCHIVE_LIST_MEMO.lock() {
        if let Some(existing) = memo.map.get(&key) {
            return Some(existing.clone());
        }
        memo.map.insert(key.clone(), entries.clone());
        memo.lru.push_back(key);
        memo.bytes += cost;
        while memo.map.len() > ARCHIVE_LIST_MEMO_MAX || memo.bytes > ARCHIVE_LIST_MEMO_BYTES_MAX {
            let Some(old) = memo.lru.pop_front() else {
                break;
            };
            if let Some(old_entries) = memo.map.remove(&old) {
                memo.bytes = memo
                    .bytes
                    .saturating_sub(archive_entries_cost(&old_entries));
            }
        }
    }
    Some(entries)
}

/// Drop every cached listing for one library path (all stat generations).
/// Manual path refreshes use this so a same-(mtime,size) replacement still
/// gets one authoritative reopen.
pub fn invalidate_archive_listing(path: &Path) {
    bookq_core::invalidate_open_archive(path);
    let resolved = path.canonicalize().unwrap_or_else(|_| path.to_path_buf());
    let key = resolved.to_string_lossy().into_owned();
    if let Ok(mut memo) = ARCHIVE_LIST_MEMO.lock() {
        let keys: Vec<_> = memo.map.keys().filter(|k| k.0 == key).cloned().collect();
        for k in keys {
            if let Some(entries) = memo.map.remove(&k) {
                memo.bytes = memo.bytes.saturating_sub(archive_entries_cost(&entries));
            }
        }
        memo.lru.retain(|k| k.0 != key);
    }
}

fn invalidate_rar_family_listings(path: &Path) {
    bookq_core::invalidate_open_rar_archives_in_dir(path);
    let Some(parent) = path.parent() else { return };
    let parent = parent
        .canonicalize()
        .unwrap_or_else(|_| parent.to_path_buf())
        .to_string_lossy()
        .into_owned();
    if let Ok(mut memo) = ARCHIVE_LIST_MEMO.lock() {
        let in_family = |key: &ArchiveListKey| {
            let p = Path::new(&key.0);
            let ext = p
                .extension()
                .and_then(|e| e.to_str())
                .map(|e| e.to_ascii_lowercase());
            matches!(ext.as_deref(), Some("rar" | "cbr"))
                && p.parent()
                    .map(|x| x.to_string_lossy().as_ref() == parent)
                    .unwrap_or(false)
        };
        let keys: Vec<_> = memo.map.keys().filter(|k| in_family(k)).cloned().collect();
        for k in keys {
            if let Some(entries) = memo.map.remove(&k) {
                memo.bytes = memo.bytes.saturating_sub(archive_entries_cost(&entries));
            }
        }
        memo.lru.retain(|k| !in_family(k));
    }
}

fn possible_rar_volume(path: &Path) -> bool {
    let Some(ext) = path
        .extension()
        .and_then(|e| e.to_str())
        .map(|e| e.to_ascii_lowercase())
    else {
        return false;
    };
    if ext == "rar" || ext == "cbr" {
        return true;
    }
    // Old-style multipart companions are `.r00`, `.r01`, ... (and the
    // equivalent cbr-family names). They are not tree entries themselves,
    // but adding one can complete the first volume's listing.
    let bytes = ext.as_bytes();
    bytes.len() >= 2
        && matches!(bytes[0], b'r' | b'c')
        && bytes[1..].iter().all(|b| b.is_ascii_digit())
}

/// `_scan_archive_node` — virtual folder for ZIP/CBZ/RAR/EPUB.
fn archive_node(path: &Path, aname: &str, interner: &mut Interner) -> Node {
    let inner = cached_archive_entries(path);
    if inner.is_none() {
        interner.unread.push(path.to_path_buf());
    }
    let inner = inner.unwrap_or_default();
    if suffix_is_epub(aname) {
        let children: Vec<Node> = inner.iter().map(|n| image_node(n, interner)).collect();
        let thumb = inner.first().map(|s| interner.intern(s));
        return Node::Folder(Box::new(FolderNode {
            name: interner.intern(aname),
            children,
            thumb,
            thumbs: Vec::new(),
            archive: true,
            pdf: false,
            has_metadata: false,
            metadata: None,
        }));
    }
    let children = build_archive_tree(&inner, interner);
    let (thumb, thumbs) = folder_cover_fields(&children, interner);
    Node::Folder(Box::new(FolderNode {
        name: interner.intern(aname),
        children,
        thumb,
        thumbs,
        archive: true,
        pdf: false,
        has_metadata: false,
        metadata: None,
    }))
}

/// `_scan_pdf_node` — virtual folder with `p%03d.png` synthetic page names.
fn pdf_node(path: &Path, pname: &str, interner: &mut Interner) -> Node {
    let count = bookq_core::pdf_pages(path);
    if count.is_none() {
        interner.unread.push(path.to_path_buf());
    }
    let count = count.unwrap_or(0);
    let children: Vec<Node> = (0..count)
        .map(|i| image_node(&format!("p{:03}.png", i + 1), interner))
        .collect();
    let thumb = if count > 0 {
        Some(interner.intern("p001.png"))
    } else {
        None
    };
    Node::Folder(Box::new(FolderNode {
        name: interner.intern(pname),
        children,
        thumb,
        thumbs: Vec::new(),
        archive: true,
        pdf: true,
        has_metadata: false,
        metadata: None,
    }))
}

/// `scan_tree` — assemble nodes from the `FsDir` skeleton.
/// `None` means the FS walk failed (scan_fs error → caller proxies upstream).
pub fn scan_tree(base: &Path, interner: &mut Interner) -> Option<Vec<Node>> {
    scan_tree_with_fs(base, interner).map(|(_, nodes)| nodes)
}

/// Full scan retaining the physical `FsDir` skeleton. The index cache keeps
/// that skeleton so a later path refresh can rescan only the requested
/// subtree instead of walking the whole volume again.
pub fn scan_tree_with_fs(base: &Path, interner: &mut Interner) -> Option<(FsDir, Vec<Node>)> {
    let fs = bookq_core::scan_fs(base)?;
    let nodes = assemble_tree(&fs, base, interner);
    Some((fs, nodes))
}

fn split_rel_parent(rel: &str) -> (&str, &str) {
    match rel.rsplit_once('/') {
        Some((parent, leaf)) => (parent, leaf),
        None => ("", rel),
    }
}

fn find_fs_dir<'a>(dir: &'a FsDir, rel: &str) -> Option<&'a FsDir> {
    if rel.is_empty() {
        return Some(dir);
    }
    let (first, rest) = rel.split_once('/').unwrap_or((rel, ""));
    let (_, child) = dir.subdirs.iter().find(|(name, _)| name == first)?;
    find_fs_dir(child, rest)
}

fn find_fs_dir_mut<'a>(dir: &'a mut FsDir, rel: &str) -> Option<&'a mut FsDir> {
    if rel.is_empty() {
        return Some(dir);
    }
    let (first, rest) = rel.split_once('/').unwrap_or((rel, ""));
    let (_, child) = dir.subdirs.iter_mut().find(|(name, _)| name == first)?;
    find_fs_dir_mut(child, rest)
}

pub fn invalidate_media_tree(dir: &FsDir, path: &Path) {
    for name in dir.archives.iter().chain(dir.pdfs.iter()) {
        invalidate_media_memos(&path.join(name));
    }
    for (name, child) in &dir.subdirs {
        invalidate_media_tree(child, &path.join(name));
    }
}

fn invalidate_media_memos(path: &Path) {
    if possible_rar_volume(path) {
        invalidate_rar_family_listings(path);
    }
    match path
        .extension()
        .and_then(|e| e.to_str())
        .map(|e| e.to_ascii_lowercase())
        .as_deref()
    {
        Some("zip" | "cbz" | "rar" | "cbr" | "epub") => invalidate_archive_listing(path),
        Some("pdf") => bookq_core::invalidate_pdf_page_count(path),
        _ => {}
    }
}

/// Put back what was in the folders of `closed` at the last scan. Whoever is reading
/// there would lose their place, and a chapter less makes another book.
pub fn keep_closed(fs: &mut FsDir, base: &Path, closed: &[PathBuf], last: &FsDir) {
    for path in closed {
        let Some(rel) = path.strip_prefix(base).ok().and_then(Path::to_str) else {
            continue;
        };
        let (parent, leaf) = split_rel_parent(rel);
        let Some(known) = find_fs_dir(last, rel).cloned() else {
            continue;
        };
        if let Some(dir) = find_fs_dir_mut(fs, parent) {
            dir.subdirs.push((leaf.to_string(), known));
            dir.subdirs
                .sort_by(|(a, _), (b, _)| bookq_core::natural_cmp(a, b));
        }
    }
}

/// Refresh one library-relative physical path inside a cached `FsDir`
/// skeleton. `rel` may name either a directory or a file. The directory's
/// subtree is fully rescanned; a file causes its parent level to be
/// reclassified while unchanged sibling subtrees are reused. Returns false
/// when the cached parent chain cannot be made consistent and the caller
/// should fall back to a full scan.
///
/// This is deliberately physical-tree surgery, not tree-node surgery: the
/// flattened presentation tree is rebuilt from the patched skeleton. That
/// keeps the single-child hoisting invariant exact even when one deep file
/// changes an ancestor chain.
pub fn refresh_fs_path(root: &mut FsDir, base: &Path, rel: &str) -> bool {
    let rel = rel.trim_matches('/');
    if rel.is_empty() {
        let scan = bookq_core::scan_fs_report(base);
        let Some(scan) = scan.filter(|scan| scan.closed.is_empty()) else {
            return false;
        };
        let fs = scan.tree;
        // An explicit whole-tree scoped refresh is authoritative for the
        // media it is about to reassemble. Stat-keyed memos otherwise cannot
        // notice byte replacements that preserved both mtime and size.
        invalidate_media_tree(&fs, base);
        *root = fs;
        invalidate_metadata_prefix("");
        return true;
    }

    let (parent_rel, leaf) = split_rel_parent(rel);
    if !parent_rel.is_empty() && find_fs_dir(root, parent_rel).is_none() {
        // Missing ancestors can only become consistent after their own
        // parent level is re-read (rename/move-in/delete cases).
        if !refresh_fs_path(root, base, parent_rel) {
            return false;
        }
    }

    let parent_abs = if parent_rel.is_empty() {
        base.to_path_buf()
    } else {
        base.join(parent_rel)
    };
    if !parent_abs.is_dir() {
        // The cached parent may still exist even though the directory is
        // gone (cross-parent move/delete). Refreshing the parent path itself
        // re-reads its parent level and removes the stale cached subtree;
        // the original child target then has nothing left to patch.
        return !parent_rel.is_empty() && refresh_fs_path(root, base, parent_rel);
    }
    let Some(level) = bookq_core::scan_dir_entries(&parent_abs) else {
        return false;
    };
    if !level.symlinked_dirs.is_empty() {
        // First-seen inode selection for symlinked directories depends on
        // siblings and ancestors outside this shallow patch. Even when this
        // level alone looks deterministic, descending into one scanned child
        // with a fresh visited set can revive a duplicate a full scan would
        // suppress. Correctness beats locality here: use the full fallback.
        return false;
    }
    let Some(parent) = find_fs_dir_mut(root, parent_rel) else {
        return false;
    };

    parent.files = level.files;
    parent.archives = level.archives;
    parent.pdfs = level.pdfs;

    // With a gap in it the full scan knows what to keep.
    let is_whole = |scan: &bookq_core::FsScan| !scan.has_symlinked_dirs && scan.closed.is_empty();
    let mut old: HashMap<String, FsDir> = std::mem::take(&mut parent.subdirs).into_iter().collect();
    let mut subdirs = Vec::with_capacity(level.dirs.len());
    for name in level.dirs {
        let child_path = parent_abs.join(&name);
        if !child_path.is_dir() {
            continue; // disappeared in the scan race window
        }
        let child = if name == leaf {
            let scan = bookq_core::scan_fs_report(&child_path);
            match scan {
                Some(scan) if is_whole(&scan) => Some(scan.tree),
                _ => return false,
            }
        } else if let Some(cached) = old.remove(&name) {
            Some(cached)
        } else {
            // A newly materialized sibling must be scanned once; reusing
            // nothing is still bounded to that sibling subtree, not the
            // whole library. A symlink inside it has the same non-local
            // first-seen problem, so fall back instead of guessing.
            let scan = bookq_core::scan_fs_report(&child_path);
            match scan {
                Some(scan) if is_whole(&scan) => Some(scan.tree),
                _ => return false,
            }
        };
        let Some(child) = child else { return false };
        subdirs.push((name, child));
    }
    parent.subdirs = subdirs;

    // Invalidate by the caller-supplied path even when the target is
    // currently missing: replacement may be a same-(mtime,size) file, and
    // the explicit refresh contract must not be defeated by either memo.
    let target_abs = base.join(rel);
    invalidate_media_memos(&target_abs);
    if target_abs.is_dir() {
        if let Some(target_fs) = find_fs_dir(root, rel) {
            invalidate_media_tree(target_fs, &target_abs);
        }
    }
    let metadata_scope = if leaf == "metadata.toml" {
        parent_rel
    } else {
        rel
    };
    invalidate_metadata_prefix(metadata_scope);
    true
}

/// Assemble the reader tree from an already-known physical skeleton.
/// Archive/PDF expansion goes through the memos above, so reassembly after
/// a small FS patch does not reopen unchanged works.
pub fn assemble_tree(fs: &FsDir, base: &Path, interner: &mut Interner) -> Vec<Node> {
    // #602 review: archive/pdf nodes are OPENED for their inner listing,
    // and a symlinked archive can resolve outside the library where
    // serving would 403 — the tree would still leak the inner names.
    // Canonicalize the root once and drop nodes whose target escapes it
    // (same rule `image()` applies via `is_within`).
    let root = std::fs::canonicalize(base).unwrap_or_else(|_| base.to_path_buf());
    assemble(fs, base, &root, interner)
}

fn assemble(dir: &FsDir, base: &Path, root: &Path, interner: &mut Interner) -> Vec<Node> {
    let mut entries: Vec<Node> = Vec::new();
    for f in &dir.files {
        entries.push(image_node(f, interner));
    }
    for a in &dir.archives {
        let p = base.join(a);
        if crate::serve::is_within(root, &p) {
            entries.push(archive_node(&p, a, interner));
        }
    }
    for p in &dir.pdfs {
        let path = base.join(p);
        if crate::serve::is_within(root, &path) {
            entries.push(pdf_node(&path, p, interner));
        }
    }
    for (dname, sub) in &dir.subdirs {
        let mut child = assemble(sub, &base.join(dname), root, interner);
        if dir.files.is_empty()
            && dir.archives.is_empty()
            && dir.pdfs.is_empty()
            && dir.subdirs.len() == 1
        {
            for c in child.iter_mut() {
                let flattened = format!("{dname}/{}", c.name());
                c.set_name(interner.intern(&flattened));
            }
            entries.extend(child);
        } else {
            entries.push(folder_node(dname, child, interner));
        }
    }
    entries
}

// ── metadata attach (routes.py _attach_metadata) ────────────────────────────

/// `ComicMetadata.to_dict()` — `asdict` order: folder_path, folder_name,
/// title_jp, title_en, artist, tags, source, has_metadata, total_pages.
/// Search rows still serialize through this `Value` form (per-request, small).
pub fn comic_to_json(c: &ComicRec) -> Value {
    let (path, name, tj, te, artist, tags, source, has, pages) = c;
    let mut m = Map::new();
    for (k, v) in [
        ("folder_path", Value::String(path.clone())),
        ("folder_name", Value::String(name.clone())),
        ("title_jp", Value::String(tj.clone())),
        ("title_en", Value::String(te.clone())),
        (
            "artist",
            Value::Array(artist.iter().map(|s| Value::String(s.clone())).collect()),
        ),
        (
            "tags",
            Value::Array(tags.iter().map(|s| Value::String(s.clone())).collect()),
        ),
        ("source", Value::String(source.clone())),
        ("has_metadata", Value::Bool(*has)),
        ("total_pages", Value::from(*pages)),
    ] {
        m.insert(k.to_string(), v);
    }
    Value::Object(m)
}

/// `_attach_metadata` — set has_metadata on every folder node and embed the
/// comic record (typed `NodeMeta`) where the record carries metadata.
pub fn attach_metadata(
    nodes: &mut [Node],
    lookup: &HashMap<String, ComicRec>,
    parent: &str,
    interner: &mut Interner,
) {
    for node in nodes.iter_mut() {
        let Some(f) = node.as_folder_mut() else {
            continue;
        };
        let path = if parent.is_empty() {
            f.name.to_string()
        } else {
            format!("{parent}/{}", f.name)
        };
        match lookup.get(&path) {
            Some(comic) if comic.7 => {
                f.has_metadata = true;
                f.metadata = Some(Box::new(NodeMeta {
                    folder_name: Box::from(comic.1.as_str()),
                    title_jp: Box::from(comic.2.as_str()),
                    title_en: Box::from(comic.3.as_str()),
                    artist: comic.4.iter().map(|s| interner.intern(s)).collect(),
                    tags: comic.5.iter().map(|s| interner.intern(s)).collect(),
                    source: Box::from(comic.6.as_str()),
                    pages: comic.8,
                }));
            }
            _ => f.has_metadata = false,
        }
        attach_metadata(&mut f.children, lookup, &path, interner);
    }
}

// ── subtree facets — side map, looked up by path at serialize time (#322) ───

/// Sorted facet sets for one folder path — `Arc<str>` strings shared with
/// the interned metadata so each distinct artist/tag is allocated once.
pub struct FacetSet {
    pub artists: Box<[Arc<str>]>,
    pub tags: Box<[Arc<str>]>,
}
pub type FacetMap = HashMap<Box<str>, FacetSet>;

impl FacetSet {
    fn is_empty(&self) -> bool {
        self.artists.is_empty() && self.tags.is_empty()
    }
}

/// `_subtree_facets` — path → {artists,tags} aggregated over descendant comics.
/// Interned: the same artist/tag string is one allocation no matter how many
/// ancestor folders list it.
pub fn subtree_facets(comics: &[ComicRec], interner: &mut Interner) -> FacetMap {
    let mut agg: HashMap<Box<str>, (HashSet<Arc<str>>, HashSet<Arc<str>>)> = HashMap::new();
    for c in comics {
        let mut prefix = String::new();
        for part in c.0.split('/') {
            if !prefix.is_empty() {
                prefix.push('/');
            }
            prefix.push_str(part);
            let a = agg.entry(Box::from(prefix.as_str())).or_default();
            for s in &c.4 {
                a.0.insert(interner.intern(s));
            }
            for s in &c.5 {
                a.1.insert(interner.intern(s));
            }
        }
    }
    agg.into_iter()
        .map(|(path, (artists, tags))| {
            let mut a: Vec<Arc<str>> = artists.into_iter().collect();
            a.sort_by(|x, y| x.to_lowercase().cmp(&y.to_lowercase()).then(x.cmp(y)));
            let mut t: Vec<Arc<str>> = tags.into_iter().collect();
            t.sort_by(|x, y| x.to_lowercase().cmp(&y.to_lowercase()).then(x.cmp(y)));
            (
                path,
                FacetSet {
                    artists: a.into_boxed_slice(),
                    tags: t.into_boxed_slice(),
                },
            )
        })
        .collect()
}

// ── borrowed serialization views (zero-clone emit) ──────────────────────────

/// Emits a node list as a JSON array. `shallow` = the `shallow_from_tree`
/// contract: folder children only, each with `children: []`; metadata,
/// has_metadata and subtree_facets are dropped (#260 — spec key set).
/// `parent` is the path prefix for facet lookup ("" at root).
pub struct TreeSer<'a> {
    pub nodes: &'a [Node],
    pub facets: &'a FacetMap,
    pub parent: &'a str,
    pub shallow: bool,
}

impl Serialize for TreeSer<'_> {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        let mut seq = s.serialize_seq(None)?;
        for n in self.nodes {
            if self.shallow && !n.is_folder() {
                continue;
            }
            seq.serialize_element(&NodeSer {
                node: n,
                facets: self.facets,
                parent: self.parent,
                shallow: self.shallow,
            })?;
        }
        seq.end()
    }
}

struct NodeSer<'a> {
    node: &'a Node,
    facets: &'a FacetMap,
    parent: &'a str,
    shallow: bool,
}

impl Serialize for NodeSer<'_> {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        match self.node {
            Node::Image { name } => {
                let mut m = s.serialize_map(Some(3))?;
                m.serialize_entry("name", name)?;
                m.serialize_entry("type", "image")?;
                m.serialize_entry("children", &Value::Null)?;
                m.end()
            }
            Node::Folder(f) => {
                let path = if self.parent.is_empty() {
                    f.name.to_string()
                } else {
                    format!("{}/{}", self.parent, f.name)
                };
                let facets = self.facets.get(path.as_str()).filter(|x| !x.is_empty());
                let mut m = s.serialize_map(None)?;
                m.serialize_entry("name", &f.name)?;
                m.serialize_entry("type", "folder")?;
                if self.shallow {
                    m.serialize_entry("children", &EmptySeq)?;
                } else {
                    m.serialize_entry(
                        "children",
                        &TreeSer {
                            nodes: &f.children,
                            facets: self.facets,
                            parent: &path,
                            shallow: false,
                        },
                    )?;
                }
                m.serialize_entry("thumb", &f.thumb)?;
                if f.thumbs.len() >= 2 {
                    m.serialize_entry("thumbs", &f.thumbs)?;
                }
                if f.archive {
                    m.serialize_entry("archive", &true)?;
                }
                if f.pdf {
                    m.serialize_entry("pdf", &true)?;
                }
                // #260: shallow (`depth>=1`) nodes carry only the listing
                // key set — spec (v1-semantics §1) forbids metadata,
                // has_metadata and subtree_facets on `children: []` rows.
                // They are also meaningless without the subtree: a shallow
                // payload must never be mistaken for a full-tree snapshot.
                if !self.shallow {
                    m.serialize_entry("has_metadata", &f.has_metadata)?;
                    if let Some(meta) = &f.metadata {
                        m.serialize_entry("metadata", &MetaSer { meta, path: &path })?;
                    }
                    if let Some(fac) = facets {
                        m.serialize_entry("subtree_facets", &FacetSer(fac))?;
                    }
                }
                m.end()
            }
        }
    }
}

struct EmptySeq;
impl Serialize for EmptySeq {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        s.serialize_seq(Some(0))?.end()
    }
}

/// `{folder_path, folder_name, title_jp, title_en, artist, tags, source,
/// has_metadata, total_pages}` — `comic_to_json`'s key order.
struct MetaSer<'a> {
    meta: &'a NodeMeta,
    path: &'a str,
}
impl Serialize for MetaSer<'_> {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        let mut m = s.serialize_map(Some(9))?;
        m.serialize_entry("folder_path", self.path)?;
        m.serialize_entry("folder_name", &self.meta.folder_name)?;
        m.serialize_entry("title_jp", &self.meta.title_jp)?;
        m.serialize_entry("title_en", &self.meta.title_en)?;
        m.serialize_entry("artist", &self.meta.artist)?;
        m.serialize_entry("tags", &self.meta.tags)?;
        m.serialize_entry("source", &self.meta.source)?;
        m.serialize_entry("has_metadata", &true)?;
        m.serialize_entry("total_pages", &self.meta.pages)?;
        m.end()
    }
}

struct FacetSer<'a>(&'a FacetSet);
impl Serialize for FacetSer<'_> {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        let mut m = s.serialize_map(Some(2))?;
        m.serialize_entry("artists", &self.0.artists)?;
        m.serialize_entry("tags", &self.0.tags)?;
        m.end()
    }
}

/// `{kind, nodes, generation}` — the v1 envelope (order preserved).
pub struct EnvSer<'a, T: Serialize + ?Sized> {
    pub kind: &'a str,
    pub nodes: &'a T,
    pub generation: i64,
}
impl<T: Serialize + ?Sized> Serialize for EnvSer<'_, T> {
    fn serialize<S: Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        let mut m = s.serialize_map(Some(3))?;
        m.serialize_entry("kind", self.kind)?;
        m.serialize_entry("nodes", self.nodes)?;
        m.serialize_entry("generation", &self.generation)?;
        m.end()
    }
}

// ── lookup helpers ──────────────────────────────────────────────────────────

/// `_find_tree_node` — locate a node by its full path (never splits
/// flattened names on "/").
pub fn find_tree_node<'a>(nodes: &'a [Node], target: &str, parent_path: &str) -> Option<&'a Node> {
    for node in nodes {
        let full = if parent_path.is_empty() {
            node.name().to_string()
        } else {
            format!("{parent_path}/{}", node.name())
        };
        if full == target {
            return Some(node);
        }
        if let Node::Folder(f) = node {
            if target.starts_with(&format!("{full}/")) {
                if let Some(found) = find_tree_node(&f.children, target, &full) {
                    return Some(found);
                }
            }
        }
    }
    None
}

/// Collect the folder paths `MetadataIndex.rebuild_from_tree` parses:
/// every folder node's own path plus each ancestor prefix of a flattened
/// name, on folder nodes AND on image-node dir prefixes (the image filename
/// itself is never parsed). Deduped by first-seen prefix in DFS order.
fn metadata_folder_paths(nodes: &[Node]) -> Vec<String> {
    fn visit(nodes: &[Node], parent: &str, seen: &mut HashSet<String>, folders: &mut Vec<String>) {
        for node in nodes {
            let rel = if parent.is_empty() {
                node.name().to_string()
            } else {
                format!("{parent}/{}", node.name())
            };
            let parts: Vec<&str> = rel.split('/').collect();
            match node {
                Node::Folder(f) => {
                    for d in 1..=parts.len() {
                        let p = parts[..d].join("/");
                        if seen.insert(p.clone()) {
                            folders.push(p);
                        }
                    }
                    visit(&f.children, &rel, seen, folders);
                }
                Node::Image { .. } => {
                    for d in 1..parts.len() {
                        let p = parts[..d].join("/");
                        if seen.insert(p.clone()) {
                            folders.push(p);
                        }
                    }
                }
            }
        }
    }
    let mut seen = HashSet::new();
    let mut folders = Vec::new();
    visit(nodes, "", &mut seen, &mut folders);
    folders
}

// ── metadata.toml parse memo (#245) ─────────────────────────────────────────
//
// A rebuild used to parse every metadata.toml every time. The parse result
// depends only on the folder path and the file's `(mtime_ns, size)`; keep a
// small LRU, including minimal/no-file results, so a one-folder refresh does
// not re-read thousands of unchanged TOML files.
#[derive(Clone, Copy, PartialEq, Eq, Hash)]
enum MetaFp {
    Missing,
    File(u64, u64),
}

type MetaKey = (String, MetaFp);

struct MetadataMemo {
    map: HashMap<MetaKey, Option<ComicRec>>,
    lru: VecDeque<MetaKey>,
}

static METADATA_MEMO: LazyLock<Mutex<MetadataMemo>> = LazyLock::new(|| {
    Mutex::new(MetadataMemo {
        map: HashMap::new(),
        lru: VecDeque::new(),
    })
});

const METADATA_MEMO_MAX: usize = 32768;

fn metadata_key(base: &Path, rel: &str) -> MetaKey {
    let fp = match std::fs::metadata(base.join(rel).join("metadata.toml")) {
        Ok(st) => {
            let mtime_ns = st
                .modified()
                .ok()
                .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                .map(|d| d.as_nanos() as u64)
                .unwrap_or(0);
            MetaFp::File(mtime_ns, st.len())
        }
        Err(_) => MetaFp::Missing,
    };
    (rel.to_string(), fp)
}

fn metadata_batch_cached(base: &Path, folders: &[String]) -> Option<Vec<Option<ComicRec>>> {
    let keys: Vec<MetaKey> = folders.iter().map(|rel| metadata_key(base, rel)).collect();
    let mut out: Vec<Option<Option<ComicRec>>> = vec![None; folders.len()];
    let mut missing = Vec::new();
    if let Ok(mut memo) = METADATA_MEMO.lock() {
        for (i, key) in keys.iter().enumerate() {
            if let Some(hit) = memo.map.get(key) {
                out[i] = Some(hit.clone());
                if let Some(pos) = memo.lru.iter().position(|k| k == key) {
                    let k = memo.lru.remove(pos).unwrap();
                    memo.lru.push_back(k);
                }
            } else {
                missing.push(i);
            }
        }
    } else {
        missing.extend(0..folders.len());
    }
    if !missing.is_empty() {
        let miss_rels: Vec<String> = missing.iter().map(|i| folders[*i].clone()).collect();
        let parsed = bookq_core::parse_metadata_batch(base, &miss_rels)?;
        if let Ok(mut memo) = METADATA_MEMO.lock() {
            for (slot, rec) in missing.iter().zip(parsed.iter()) {
                let key = keys[*slot].clone();
                memo.map.insert(key.clone(), rec.clone());
                memo.lru.push_back(key);
            }
            while memo.map.len() > METADATA_MEMO_MAX {
                let Some(old) = memo.lru.pop_front() else {
                    break;
                };
                memo.map.remove(&old);
            }
        }
        for (slot, rec) in missing.iter().zip(parsed.into_iter()) {
            out[*slot] = Some(rec);
        }
    }
    out.into_iter().collect::<Option<Vec<_>>>()
}

/// Drop cached parses at or below one folder path. A manual path refresh
/// uses this as the authoritative invalidation even when a copy preserved
/// `(mtime,size)` exactly.
pub fn invalidate_metadata_prefix(prefix: &str) {
    if let Ok(mut memo) = METADATA_MEMO.lock() {
        let keys: Vec<_> = memo
            .map
            .keys()
            .filter(|k| {
                prefix.is_empty()
                    || k.0 == prefix
                    || k.0
                        .strip_prefix(prefix)
                        .is_some_and(|rest| rest.starts_with('/'))
            })
            .cloned()
            .collect();
        for k in keys {
            memo.map.remove(&k);
            memo.lru.retain(|x| *x != k);
        }
    }
}

/// `MetadataIndex.rebuild_from_tree` — tree-driven parse: archive nodes'
/// internal dirs produce phantom minimal records, and real dirs absent from
/// the tree are never indexed.
pub fn rebuild_index_from_tree(nodes: &[Node], base: &Path) -> Vec<ComicRec> {
    let folders = metadata_folder_paths(nodes);
    // `_parse_folder` swallows per-folder errors → None; a batch-level
    // Poison (unprovable) falls back to the empty index, matching the
    // caller's `unwrap_or_default` posture.
    metadata_batch_cached(base, &folders)
        .map(|v| v.into_iter().flatten().collect())
        .unwrap_or_default()
}

// ── Live-FS shallow listing (no index required) ───────────────────────────────

/// The live-FS fallback branch of `api_folders` (depth mode, cold cache):
/// one iterdir level, suffix-classified, archives → pdfs → dirs ordering.
/// `None` → target is not a readable dir. Per-request small — stays `Value`.
pub fn shallow_live(target: &Path) -> Option<Vec<Value>> {
    let rd = std::fs::read_dir(target).ok()?;
    let (mut archives, mut pdfs, mut dirs) = (Vec::new(), Vec::new(), Vec::new());
    for entry in rd.flatten() {
        let name = match entry.file_name().to_str() {
            Some(s) => s.to_string(),
            None => continue, // non-UTF-8: Python includes it; keep skip → proxy risk noted
        };
        if bookq_core::is_unlisted(name.as_ref()) {
            continue;
        }
        // fs::metadata follows symlinks — matches Path.is_dir()/is_file()
        // and scan_fs's is_dir_e/is_file_e. DirEntry::metadata() is lstat
        // and would hide every symlinked entry from this listing.
        let md = match std::fs::metadata(entry.path()) {
            Ok(m) => m,
            Err(_) => continue,
        };
        if md.is_dir() {
            dirs.push(name);
        } else if md.is_file() {
            // #62 review: classify symlinks by resolved suffix — serving
            // resolves before its extension check, so name-based listing
            // would expose entries that can't be served.
            match bookq_core::classified_suffix(&entry, &name).as_deref() {
                Some(s) if crate::serve::ARCHIVE_EXTENSIONS.contains(&s) => archives.push(name),
                Some(s) if crate::serve::PDF_EXTENSIONS.contains(&s) => pdfs.push(name),
                _ => {}
            }
        }
    }
    archives.sort_by(|a, b| bookq_core::natural_cmp(a, b));
    pdfs.sort_by(|a, b| bookq_core::natural_cmp(a, b));
    dirs.sort_by(|a, b| bookq_core::natural_cmp(a, b));
    let mut out = Vec::new();
    let shallow = |pairs: Vec<(&str, Value)>| {
        let mut m = Map::new();
        for (k, v) in pairs {
            m.insert(k.to_string(), v);
        }
        Value::Object(m)
    };
    for n in archives {
        out.push(shallow(vec![
            ("name", Value::String(n)),
            ("type", Value::String("folder".into())),
            ("children", Value::Array(vec![])),
            ("thumb", Value::Null),
            ("archive", Value::Bool(true)),
        ]));
    }
    for n in pdfs {
        out.push(shallow(vec![
            ("name", Value::String(n)),
            ("type", Value::String("folder".into())),
            ("children", Value::Array(vec![])),
            ("thumb", Value::Null),
            ("archive", Value::Bool(true)),
            ("pdf", Value::Bool(true)),
        ]));
    }
    for n in dirs {
        out.push(shallow(vec![
            ("name", Value::String(n)),
            ("type", Value::String("folder".into())),
            ("children", Value::Array(vec![])),
        ]));
    }
    Some(out)
}

/// Count archive+pdf nodes — the steady-state fill generation (1 + count).
pub fn archive_node_count(nodes: &[Node]) -> i64 {
    let mut n = 0i64;
    let mut stack: Vec<&Node> = nodes.iter().collect();
    while let Some(node) = stack.pop() {
        if let Node::Folder(f) = node {
            if f.archive {
                n += 1;
            }
            stack.extend(f.children.iter());
        }
    }
    n
}

// ── snapshot load (folders.rs index-snapshot.json) ──────────────────────────

/// Deserialize mirror of the serialized node shape. `subtree_facets` (older
/// snapshots) is ignored — the side map is rebuilt from `comics` on load.
#[derive(Deserialize)]
pub struct NodeDe {
    pub name: String,
    #[serde(rename = "type")]
    pub ty: String,
    pub children: Option<Vec<NodeDe>>,
    pub thumb: Option<String>,
    pub thumbs: Option<Vec<String>>,
    pub archive: Option<bool>,
    pub pdf: Option<bool>,
    pub has_metadata: Option<bool>,
    pub metadata: Option<MetaDe>,
}

#[derive(Deserialize)]
pub struct MetaDe {
    pub folder_name: String,
    pub title_jp: String,
    pub title_en: String,
    pub artist: Vec<String>,
    pub tags: Vec<String>,
    pub source: String,
    pub total_pages: i64,
}

impl NodeDe {
    pub fn into_node(self, interner: &mut Interner) -> Node {
        let name = interner.intern(&self.name);
        if self.ty == "folder" {
            let children: Vec<Node> = self
                .children
                .unwrap_or_default()
                .into_iter()
                .map(|c| c.into_node(interner))
                .collect();
            Node::Folder(Box::new(FolderNode {
                name,
                children,
                thumb: self.thumb.map(|t| interner.intern(&t)),
                thumbs: self
                    .thumbs
                    .unwrap_or_default()
                    .iter()
                    .map(|t| interner.intern(t))
                    .collect(),
                archive: self.archive.unwrap_or(false),
                pdf: self.pdf.unwrap_or(false),
                has_metadata: self.has_metadata.unwrap_or(false),
                metadata: self.metadata.map(|m| {
                    Box::new(NodeMeta {
                        folder_name: Box::from(m.folder_name.as_str()),
                        title_jp: Box::from(m.title_jp.as_str()),
                        title_en: Box::from(m.title_en.as_str()),
                        artist: m.artist.iter().map(|s| interner.intern(s)).collect(),
                        tags: m.tags.iter().map(|s| interner.intern(s)).collect(),
                        source: Box::from(m.source.as_str()),
                        pages: m.total_pages,
                    })
                }),
            }))
        } else {
            Node::Image { name }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn tmpdir(tag: &str) -> std::path::PathBuf {
        let d = std::env::temp_dir().join(format!(
            "bookq-tree-test-{}-{}-{}",
            tag,
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        fs::create_dir_all(&d).unwrap();
        d
    }

    fn touch(base: &Path, rel: &str) {
        let p = base.join(rel);
        fs::create_dir_all(p.parent().unwrap()).unwrap();
        fs::write(&p, b"x").unwrap();
    }

    fn scan(base: &Path) -> Vec<Node> {
        let mut interner = Interner::default();
        scan_tree(base, &mut interner).unwrap()
    }

    fn names(nodes: &[Node]) -> Vec<String> {
        nodes.iter().map(|n| n.name().to_string()).collect()
    }

    // ── single-child flatten (AGENTS.md / scanner.py contract) ─────────
    // A folder with NO own media and exactly ONE subdir is hoisted: its
    // children move up with "parent/child" names, recursively.

    #[test]
    fn an_archive_older_than_the_clock_is_listed() {
        let dir = std::env::temp_dir().join(format!("bookq-tree-old-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let zip = dir.join("a.zip");
        crate::thumbs::tests::write_zip(&zip, &[("1.png", b"x".to_vec())]);
        let old = std::time::UNIX_EPOCH - std::time::Duration::from_secs(86_400);
        let file = std::fs::File::options().write(true).open(&zip).unwrap();
        file.set_modified(old).unwrap();
        let entries = cached_archive_entries(&zip);
        std::fs::remove_dir_all(&dir).ok();
        assert_eq!(entries.map(|e| e.len()), Some(1));
    }

    #[test]
    fn an_archive_that_opens_and_cannot_be_read_is_not_empty() {
        let dir = std::env::temp_dir().join(format!("bookq-tree-eio-{}", std::process::id()));
        for name in ["a.zip", "a.cbz", "a.epub", "a.rar", "a.cbr"] {
            // A folder opens as a file does and gives an error when read, like a
            // share that has been cut.
            let path = dir.join(name);
            std::fs::create_dir_all(&path).unwrap();
            assert_eq!(cached_archive_entries(&path), None, "{name}");
        }
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn flatten_collapses_single_child_chain_to_leaf() {
        let d = tmpdir("chain");
        touch(&d, "series/vol1/001.png");
        let nodes = scan(&d);
        // series → vol1 both flatten; top level gets one image node
        assert_eq!(names(&nodes), vec!["series/vol1/001.png"]);
        assert!(matches!(nodes[0], Node::Image { .. }));
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn flatten_stops_at_folder_with_own_media() {
        let d = tmpdir("ownmedia");
        // series/ has its own image AND one subdir → inside series, vol1
        // stays a normal folder (series.files non-empty blocks inner flatten).
        // A second top-level dir keeps base from flattening series away.
        touch(&d, "series/cover.png");
        touch(&d, "series/vol1/001.png");
        touch(&d, "other/002.png");
        let nodes = scan(&d);
        assert_eq!(names(&nodes), vec!["other", "series"]);
        let series = nodes[1].as_folder().unwrap();
        assert_eq!(names(&series.children), vec!["cover.png", "vol1"]);
        let vol1 = series.children[1].as_folder().unwrap();
        assert_eq!(names(&vol1.children), vec!["001.png"]);
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn flatten_promotes_single_subdirs_children() {
        let d = tmpdir("twosub");
        // group has no media and TWO subdirs → group itself stays… no:
        // group has 2 subdirs so group is NOT dissolved; but base has only
        // group → base flattens group, promoting a/b as "group/a","group/b".
        touch(&d, "group/a/001.png");
        touch(&d, "group/b/002.png");
        let nodes = scan(&d);
        assert_eq!(names(&nodes), vec!["group/a", "group/b"]);
        assert!(nodes.iter().all(|n| n.is_folder()));
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn flatten_leaves_sibling_content_alone() {
        let d = tmpdir("sibling");
        touch(&d, "top.png");
        touch(&d, "wrap/inner/deep.png");
        let nodes = scan(&d);
        // base has a file → wrap stays a normal folder chain? wrap has no
        // files and 1 subdir → its children hoist to "inner/deep.png" INSIDE
        // wrap's parent level — but wrap itself is a child of base which has
        // files, so wrap remains a Folder node containing the flattened leaf.
        assert_eq!(names(&nodes), vec!["top.png", "wrap"]);
        let wrap = nodes[1].as_folder().unwrap();
        assert_eq!(names(&wrap.children), vec!["inner/deep.png"]);
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn scan_ignores_dotdirs_and_non_media() {
        let d = tmpdir("ignore");
        touch(&d, ".hidden/001.png");
        touch(&d, "notes.txt");
        touch(&d, "ok/001.png");
        touch(&d, "other/002.png"); // second subdir → no flatten at base
        let nodes = scan(&d);
        // .hidden skipped entirely; notes.txt is not media; two real
        // subdirs keep normal Folder nodes (sorted natural_cmp).
        assert_eq!(names(&nodes), vec!["ok", "other"]);
        let ok = nodes[0].as_folder().unwrap();
        assert_eq!(names(&ok.children), vec!["001.png"]);
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn scan_missing_base_is_empty_tree() {
        let d = std::env::temp_dir().join(format!(
            "bookq-tree-test-missing-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let nodes = scan(&d);
        assert!(nodes.is_empty());
    }

    // ── #260: shallow key set (v1-semantics §1) ────────────────────────

    #[test]
    fn shallow_drops_metadata_keys_that_full_tree_emits() {
        let mut interner = Interner::default();
        let artist = interner.intern("artist-a");
        let mut nodes = vec![folder_node(
            "meta_work",
            vec![image_node("p1.png", &mut interner)],
            &mut interner,
        )];
        // Simulate attach_metadata + subtree_facets output on the cached
        // tree — the state in which the shallow serializer runs in prod.
        let f = nodes[0].as_folder_mut().unwrap();
        f.has_metadata = true;
        f.metadata = Some(Box::new(NodeMeta {
            folder_name: "meta_work".into(),
            title_jp: "作品".into(),
            title_en: "".into(),
            artist: vec![artist.clone()],
            tags: Vec::new(),
            source: "generic".into(),
            pages: 1,
        }));
        let mut facets = FacetMap::new();
        facets.insert(
            "meta_work".into(),
            FacetSet {
                artists: vec![artist].into_boxed_slice(),
                tags: Vec::new().into_boxed_slice(),
            },
        );

        let full = serde_json::to_value(TreeSer {
            nodes: &nodes,
            facets: &facets,
            parent: "",
            shallow: false,
        })
        .unwrap();
        let shallow = serde_json::to_value(TreeSer {
            nodes: &nodes,
            facets: &facets,
            parent: "",
            shallow: true,
        })
        .unwrap();

        // Full tree keeps the whole contract…
        let fnn = &full[0];
        assert_eq!(fnn["has_metadata"], true);
        assert!(fnn.get("metadata").is_some());
        assert!(fnn.get("subtree_facets").is_some());
        assert_eq!(fnn["children"].as_array().unwrap().len(), 1);

        // …shallow emits only the listing key set: children [] and none of
        // metadata / has_metadata / subtree_facets (v1-semantics §1).
        let sn = &shallow[0];
        assert_eq!(sn["name"], "meta_work");
        assert_eq!(sn["type"], "folder");
        assert_eq!(sn["children"], serde_json::json!([]));
        assert!(sn.get("metadata").is_none());
        assert!(sn.get("has_metadata").is_none());
        assert!(sn.get("subtree_facets").is_none());
        // Listing fields the shallow UI still needs stay.
        assert_eq!(sn["thumb"], "p1.png");
    }

    // ── #602 review: archive/pdf nodes must stay inside the library ────
    // A symlinked archive resolving outside the root is classified by
    // suffix but must NOT be opened for its inner listing — serving
    // would 403 while the tree leaked the entry names.

    #[test]
    #[cfg(unix)]
    fn scan_drops_archive_symlinks_escaping_library() {
        let outside = tmpdir("outside");
        fs::write(outside.join("secret.zip"), b"not a real zip").unwrap();
        fs::write(outside.join("secret.pdf"), b"not a real pdf").unwrap();

        let d = tmpdir("lib");
        fs::write(d.join("real.zip"), b"not a real zip").unwrap();
        std::os::unix::fs::symlink(outside.join("secret.zip"), d.join("escape.zip")).unwrap();
        std::os::unix::fs::symlink(outside.join("secret.pdf"), d.join("escape.pdf")).unwrap();
        std::os::unix::fs::symlink("real.zip", d.join("inside.zip")).unwrap();
        // keep base from flattening: a second real dir
        touch(&d, "pics/001.png");

        let nodes = scan(&d);
        let ns = names(&nodes);
        assert!(ns.iter().any(|n| n == "inside.zip"), "{ns:?}");
        assert!(ns.iter().any(|n| n == "real.zip"), "{ns:?}");
        assert!(!ns.iter().any(|n| n.starts_with("escape")), "{ns:?}");

        let _ = fs::remove_dir_all(&d);
        let _ = fs::remove_dir_all(&outside);
    }

    // ── #602 review: shallow_live must follow symlinks ─────────────────
    // DirEntry::metadata() is lstat — symlinked dirs/archives vanished
    // from the uncached shallow listing while scan_fs (is_dir_e /
    // is_file_e) included them.

    #[test]
    #[cfg(unix)]
    fn shallow_live_lists_symlinked_entries() {
        let d = tmpdir("live");
        touch(&d, "real/sub/001.png");
        fs::write(d.join("book.zip"), b"x").unwrap();
        std::os::unix::fs::symlink("real", d.join("linkdir")).unwrap();
        std::os::unix::fs::symlink("book.zip", d.join("alias.zip")).unwrap();

        let out = shallow_live(&d).unwrap();
        let listed: Vec<&str> = out.iter().filter_map(|n| n["name"].as_str()).collect();
        assert!(listed.contains(&"linkdir"), "{listed:?}");
        assert!(listed.contains(&"alias.zip"), "{listed:?}");
        assert!(listed.contains(&"real"), "{listed:?}");
        assert!(listed.contains(&"book.zip"), "{listed:?}");

        let _ = fs::remove_dir_all(&d);
    }

    fn assert_partial_matches_full_after(d: &Path, rel: &str, mutate: impl FnOnce()) {
        let mut interner = Interner::default();
        let (mut fs, _before) = scan_tree_with_fs(d, &mut interner).unwrap();
        mutate();
        assert!(refresh_fs_path(&mut fs, d, rel), "refresh {rel}");
        let mut partial_interner = Interner::default();
        let partial = assemble_tree(&fs, d, &mut partial_interner);
        let mut full_interner = Interner::default();
        let (_full_fs, full) = scan_tree_with_fs(d, &mut full_interner).unwrap();
        assert!(nodes_equal(&partial, &full), "partial != full for {rel}");
    }

    #[test]
    fn partial_refresh_file_add_delete_matches_full_scan() {
        let d = tmpdir("partial-file");
        touch(&d, "series/vol1/001.png");
        touch(&d, "other/001.png");

        assert_partial_matches_full_after(&d, "series/vol1/002.png", || {
            touch(&d, "series/vol1/002.png");
        });

        assert_partial_matches_full_after(&d, "series/vol1/002.png", || {
            fs::remove_file(d.join("series/vol1/002.png")).unwrap();
        });
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn partial_refresh_directory_rename_matches_full_scan() {
        let d = tmpdir("partial-rename");
        touch(&d, "series/vol1/001.png");
        touch(&d, "other/001.png");
        assert_partial_matches_full_after(&d, "series/vol2", || {
            fs::rename(d.join("series/vol1"), d.join("series/vol2")).unwrap();
        });
        assert_partial_matches_full_after(&d, "series/vol1", || {});
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn partial_refresh_flatten_boundary_matches_full_scan() {
        let d = tmpdir("partial-flatten");
        touch(&d, "wrap/inner/001.png");
        touch(&d, "other/001.png");
        // Own media in wrap changes whether inner is hoisted; the physical
        // patch must still rebuild the presentation tree exactly.
        assert_partial_matches_full_after(&d, "wrap/cover.png", || {
            touch(&d, "wrap/cover.png");
        });
        let _ = fs::remove_dir_all(&d);
    }
    #[test]
    fn partial_refresh_new_nested_chain_matches_full_scan() {
        let d = tmpdir("partial-new-chain");
        touch(&d, "other/001.png");
        assert_partial_matches_full_after(&d, "brand/new/deep/001.png", || {
            touch(&d, "brand/new/deep/001.png");
        });
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    #[cfg(unix)]
    fn partial_refresh_falls_back_on_ancestor_symlink_cycle() {
        let d = tmpdir("partial-cycle");
        fs::create_dir_all(d.join("a")).unwrap();
        touch(&d, "other/001.png");
        std::os::unix::fs::symlink(&d, d.join("a/loop")).unwrap();
        let mut interner = Interner::default();
        let (mut fs, _before) = scan_tree_with_fs(&d, &mut interner).unwrap();
        touch(&d, "a/new.png");
        assert!(!refresh_fs_path(&mut fs, &d, "a/new.png"));
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn partial_refresh_cross_parent_move_removes_old_subtree() {
        let d = tmpdir("partial-cross-move");
        touch(&d, "series/vol1/001.png");
        touch(&d, "archive/other/001.png");
        let mut interner = Interner::default();
        let (mut fs, _before) = scan_tree_with_fs(&d, &mut interner).unwrap();
        fs::rename(d.join("series/vol1"), d.join("archive/vol1")).unwrap();
        assert!(refresh_fs_path(&mut fs, &d, "series/vol1/001.png"));
        assert!(refresh_fs_path(&mut fs, &d, "archive/vol1/001.png"));
        let mut partial_interner = Interner::default();
        let partial = assemble_tree(&fs, &d, &mut partial_interner);
        let mut full_interner = Interner::default();
        let (_full_fs, full) = scan_tree_with_fs(&d, &mut full_interner).unwrap();
        assert!(
            nodes_equal(&partial, &full),
            "partial != full for cross-parent move"
        );
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    #[cfg(unix)]
    fn partial_refresh_falls_back_when_level_contains_symlinked_dir() {
        let d = tmpdir("partial-sibling-symlink");
        touch(&d, "a/work/001.png");
        touch(&d, "b/001.png");
        std::os::unix::fs::symlink(d.join("b"), d.join("a/work/link")).unwrap();
        let mut interner = Interner::default();
        let (mut fs, _before) = scan_tree_with_fs(&d, &mut interner).unwrap();
        touch(&d, "a/work/new.png");
        assert!(!refresh_fs_path(&mut fs, &d, "a/work/new.png"));
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn rar_volume_refresh_invalidates_family_listings_in_same_dir() {
        let d = std::fs::canonicalize(tmpdir("rar-family-invalidate")).unwrap();
        let first = d.join("book.part01.rar");
        let zip = d.join("other.zip");
        let first_key = (first.to_string_lossy().into_owned(), 1, 1);
        let zip_key = (zip.to_string_lossy().into_owned(), 1, 1);
        {
            let mut memo = ARCHIVE_LIST_MEMO.lock().unwrap();
            for key in [first_key.clone(), zip_key.clone()] {
                let entries: ArchiveEntries = Arc::new(vec![Arc::from("a.png")]);
                memo.bytes += archive_entries_cost(&entries);
                memo.map.insert(key.clone(), entries);
                memo.lru.push_back(key);
            }
        }

        invalidate_media_memos(&d.join("book.part02.rar"));
        invalidate_media_memos(&d.join("book.r00"));

        let memo = ARCHIVE_LIST_MEMO.lock().unwrap();
        assert!(!memo.map.contains_key(&first_key));
        assert!(memo.map.contains_key(&zip_key));
        drop(memo);
        invalidate_archive_listing(&zip);
        let _ = fs::remove_dir_all(&d);
    }
}
