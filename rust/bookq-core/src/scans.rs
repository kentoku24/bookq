//! W3 (issue #163): filesystem walk ports — `scan_fs` (scan_tree's
//! classification+sort+visited work), `tree_signature` (compute_signature),
//! and `list_images`.
//!
//! Same contract as W1/W2: every function returns `None` when it cannot
//! prove byte-identical output — the Python wrappers then run the reference
//! implementation. Non-UTF-8 names are the main bail-out (a Rust `String`
//! cannot hold surrogateescape chars); the live corpus has none, and the
//! fallback keeps behaviour identical when they appear.
//!
//! Sorting mirrors Python tuple comparisons: `(natural_key(n), n)` for
//! dirs/archives/pdfs and `(_sort_key(n), n)` for files, where the final
//! `n` tiebreak is Python str order == UTF-8 byte order.

use std::cmp::Ordering;
use std::collections::HashSet;
use std::fs::{self, Metadata};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

use crate::{normalize_kanji_impl, split_numeric, Part};

const IMAGE_EXT: [&str; 8] = [
    ".avif", ".webp", ".jpg", ".jpeg", ".png", ".gif", ".bmp", ".svg",
];
const ARCHIVE_EXT: [&str; 5] = [".zip", ".cbz", ".rar", ".cbr", ".epub"];
const PDF_EXT: &str = ".pdf";
const TOML_NAME: &str = "metadata.toml";
const SIG_WORKERS: usize = 8;

// ── name helpers ────────────────────────────────────────────────────────────

/// `Path.suffix.lower()` for a non-dot name: last `.` onward, lowercased.
/// Python's `Path("a.").suffix` is `"."` — we keep the dot in the result.
fn suffix_lower(name: &str) -> Option<String> {
    name.rfind('.').map(|i| name[i..].to_lowercase())
}

/// Media category an extension suffix belongs to. Listing and serving
/// must agree on the category: every serving path keys off the ENTRY
/// NAME's extension (`resolve_archive`/`is_archive_file`/`native_decodable`)
/// while `/image/` loose files check the resolved target — a symlink is
/// only listable when both sides land in the same bucket, otherwise it
/// can be listed yet never served (or worse, listed as the wrong type).
fn media_class(suf: Option<&str>) -> u8 {
    match suf {
        Some(s) if IMAGE_EXT.contains(&s) => 1,
        Some(s) if ARCHIVE_EXT.contains(&s) => 2,
        Some(s) if s == PDF_EXT => 3,
        _ => 0,
    }
}

/// #62 review: `/image/` serving resolves symlinks before the extension
/// check, so a `*.png` symlink to an extensionless target would list
/// here but 404 on serve. Classify symlink entries by their RESOLVED
/// file name's suffix — but only when the entry name's own suffix lands
/// in the same media category. Serving URLs carry the entry NAME, so a
/// mismatched pair (`noext -> x.png`, `x.zip -> x.png`, `x.png -> x.zip`)
/// can never be served consistently and must stay unlisted; the entry
/// name itself is still what gets listed/stored when it does classify.
pub fn classified_suffix(e: &fs::DirEntry, name: &str) -> Option<String> {
    let name_suf = suffix_lower(name);
    let is_link = e.file_type().map(|t| t.is_symlink()).unwrap_or(false);
    if !is_link {
        return name_suf;
    }
    let resolved = fs::canonicalize(e.path())
        .ok()?
        .file_name()
        .and_then(|n| n.to_str())
        .and_then(suffix_lower)?;
    if media_class(name_suf.as_deref()) == media_class(Some(resolved.as_str())) {
        Some(resolved)
    } else {
        None
    }
}

/// Kept beside the books by a NAS, a recycle bin or an unpacked Mac archive.
const LITTER: [&str; 6] = [
    "@eaDir",
    "@Recycle",
    "#recycle",
    "$RECYCLE.BIN",
    "System Volume Information",
    "__MACOSX",
];

/// Names that are never listed.
pub fn is_unlisted(name: &std::ffi::OsStr) -> bool {
    name.as_bytes().first() == Some(&b'.') || LITTER.iter().any(|l| name == *l)
}

/// A folder that must not be read is a gap in the library. Any other failure may
/// pass, and is no reason to forget what was there: one that is gone may have been
/// renamed under the scan, or its share is away for a moment.
fn is_closed(path: &Path) -> bool {
    fs::read_dir(path).is_err_and(|e| e.kind() == std::io::ErrorKind::PermissionDenied)
}

fn utf8_name(e: &fs::DirEntry) -> Option<String> {
    std::str::from_utf8(e.file_name().as_bytes())
        .ok()
        .map(|s| s.to_string())
}

/// `entry.is_dir()` — follows symlinks like os.DirEntry.is_dir().
/// NOTE: `DirEntry::metadata()` is lstat (does NOT follow); Python's
/// `entry.stat()` follows — that is `fs::metadata(path)`.
fn is_dir_e(e: &fs::DirEntry) -> bool {
    match e.file_type() {
        Ok(t) if t.is_symlink() => fs::metadata(e.path()).map(|m| m.is_dir()).unwrap_or(false),
        Ok(t) => t.is_dir(),
        Err(_) => false,
    }
}

/// `entry.is_file()` — follows symlinks.
fn is_file_e(e: &fs::DirEntry) -> bool {
    match e.file_type() {
        Ok(t) if t.is_symlink() => fs::metadata(e.path()).map(|m| m.is_file()).unwrap_or(false),
        Ok(t) => t.is_file(),
        Err(_) => false,
    }
}

// ── Python-identical ordering ───────────────────────────────────────────────

/// Compare two digit runs as Python `int()`s without bignum: strip leading
/// zeros, then (len, lex) — equal value ⇔ equal int.
fn num_cmp(a: &str, b: &str) -> Ordering {
    let a = a.trim_start_matches('0');
    let b = b.trim_start_matches('0');
    a.len().cmp(&b.len()).then_with(|| a.cmp(b))
}

/// `sorted(key=lambda n: (natural_key(n), n))` — natural_key tuple compare,
/// then the raw-name tiebreak.
pub fn natural_cmp(a: &str, b: &str) -> Ordering {
    let ka = split_numeric(&normalize_kanji_impl(a));
    let kb = split_numeric(&normalize_kanji_impl(b));
    for i in 0..ka.len().min(kb.len()) {
        // Even positions are Text and odd are Num for every split — the two
        // sequences are structurally aligned, so a Text/Num pair cannot occur.
        let c = match (&ka[i], &kb[i]) {
            (Part::Text(x), Part::Text(y)) => x.cmp(y),
            (Part::Num(x), Part::Num(y)) => num_cmp(x, y),
            _ => Ordering::Equal,
        };
        if c != Ordering::Equal {
            return c;
        }
    }
    ka.len().cmp(&kb.len()).then_with(|| a.cmp(b))
}

/// `sorted(key=lambda n: (_sort_key(n), n))` — ints only, then tiebreak.
pub fn sort_file_cmp(a: &str, b: &str) -> Ordering {
    let nums = |s: &str| -> Vec<String> {
        split_numeric(s)
            .into_iter()
            .filter_map(|p| match p {
                Part::Num(d) => Some(d),
                _ => None,
            })
            .collect()
    };
    let (ka, kb) = (nums(a), nums(b));
    for i in 0..ka.len().min(kb.len()) {
        let c = num_cmp(&ka[i], &kb[i]);
        if c != Ordering::Equal {
            return c;
        }
    }
    ka.len().cmp(&kb.len()).then_with(|| a.cmp(b))
}

// ── scan_fs: scan_tree's FS half ────────────────────────────────────────────

/// One directory's classified+sorted entry names; subdirs recurse.
/// `(files, archives, pdfs, [(name, subdir)...])` mirrors the iterdir
/// classification — the Python side applies its own node assembly
/// (flatten/cover rules stay in Python so archive/pdf expansion keeps
/// using the Python cache and extractor paths).
#[derive(Clone, serde::Serialize, serde::Deserialize)]
pub struct FsDir {
    pub files: Vec<String>,
    pub archives: Vec<String>,
    pub pdfs: Vec<String>,
    pub subdirs: Vec<(String, FsDir)>,
}

/// One directory level, without descending. `dirs` are the accepted child
/// directory names in natural sort order; recursive scans still own cycle
/// elimination through their shared `visited` set.
#[derive(Clone)]
pub struct FsDirEntries {
    pub files: Vec<String>,
    pub archives: Vec<String>,
    pub pdfs: Vec<String>,
    pub dirs: Vec<String>,
    /// Direct child directories reached through a symlink. Partial refresh
    /// uses this as a conservative full-scan fallback signal: first-seen
    /// inode semantics for symlinks depend on siblings outside the patch.
    pub symlinked_dirs: Vec<String>,
}

/// Classify one iterdir level exactly like `scan_dir`'s FS half. The
/// recursive scanner passes its live `visited` set so hardlink/symlink
/// cycles keep first-seen-in-iterdir semantics; shallow callers use a
/// throwaway set because they never descend.
fn scan_dir_level(base: &Path, visited: &mut HashSet<(u64, u64)>) -> Option<FsDirEntries> {
    let (mut files, mut archives, mut pdfs, mut dirnames, mut symlinked_dirnames) =
        (Vec::new(), Vec::new(), Vec::new(), Vec::new(), Vec::new());
    for entry in fs::read_dir(base).ok()? {
        let entry = entry.ok()?; // iterdir OSError → Python raises → fallback
        if is_unlisted(&entry.file_name()) {
            continue;
        }
        // No client could ask for a name that is not UTF-8.
        let Some(name) = utf8_name(&entry) else {
            continue;
        };
        if is_dir_e(&entry) {
            let is_symlink = entry.file_type().map(|t| t.is_symlink()).unwrap_or(false);
            let st = match fs::metadata(entry.path()) {
                Ok(m) => m,
                Err(_) => continue, // broken symlink / unreadable entry
            };
            if !visited.insert((st.dev(), st.ino())) {
                continue;
            }
            if is_symlink {
                symlinked_dirnames.push(name.clone());
            }
            dirnames.push(name);
        } else if is_file_e(&entry) {
            match classified_suffix(&entry, &name).as_deref() {
                Some(s) if IMAGE_EXT.contains(&s) => files.push(name),
                Some(s) if ARCHIVE_EXT.contains(&s) => archives.push(name),
                Some(PDF_EXT) => pdfs.push(name),
                _ => {}
            }
        }
    }
    files.sort_by(|a, b| sort_file_cmp(a, b));
    dirnames.sort_by(|a, b| natural_cmp(a, b));
    archives.sort_by(|a, b| natural_cmp(a, b));
    pdfs.sort_by(|a, b| natural_cmp(a, b));
    Some(FsDirEntries {
        files,
        archives,
        pdfs,
        dirs: dirnames,
        symlinked_dirs: symlinked_dirnames,
    })
}

/// Shallow classified listing for one existing directory. Used by the
/// partial tree refresh to update one cached parent without walking its
/// unchanged descendants.
pub fn scan_dir_entries(base: &Path) -> Option<FsDirEntries> {
    let mut visited = HashSet::new();
    // Recursive scans seed the root before descending. A shallow patch must
    // do the same or a child symlink/hardlink back to this directory would
    // newly appear even though a full scan suppresses that cycle.
    if let Ok(st) = fs::metadata(base) {
        visited.insert((st.dev(), st.ino()));
    }
    scan_dir_level(base, &mut visited)
}

fn scan_dir_report(
    base: &Path,
    visited: &mut HashSet<(u64, u64)>,
    closed: &mut Vec<PathBuf>,
) -> Option<(FsDir, bool)> {
    let level = scan_dir_level(base, visited)?;
    let mut has_symlinked_dirs = !level.symlinked_dirs.is_empty();
    let mut subdirs = Vec::with_capacity(level.dirs.len());
    for d in &level.dirs {
        let path = base.join(d);
        let Some((child, child_has_symlink)) = scan_dir_report(&path, visited, closed) else {
            if is_closed(&path) {
                closed.push(path);
                continue;
            }
            return None;
        };
        has_symlinked_dirs |= child_has_symlink;
        subdirs.push((d.clone(), child));
    }
    Some((
        FsDir {
            files: level.files,
            archives: level.archives,
            pdfs: level.pdfs,
            subdirs,
        },
        has_symlinked_dirs,
    ))
}

fn scan_dir(base: &Path, visited: &mut HashSet<(u64, u64)>) -> Option<FsDir> {
    scan_dir_report(base, visited, &mut Vec::new()).map(|(dir, _)| dir)
}

pub struct FsScan {
    pub tree: FsDir,
    pub has_symlinked_dirs: bool,
    /// The folders that are missing here because they could not be read.
    pub closed: Vec<PathBuf>,
}

/// `scan_fs` plus the metadata a partial refresh needs to decide whether a
/// standalone subtree scan can reproduce the full scanner's shared-visited
/// first-seen semantics.
pub fn scan_fs_report(base: &Path) -> Option<FsScan> {
    if !base.exists() {
        return Some(FsScan {
            tree: FsDir {
                files: vec![],
                archives: vec![],
                pdfs: vec![],
                subdirs: vec![],
            },
            has_symlinked_dirs: false,
            closed: Vec::new(),
        });
    }
    let mut visited = HashSet::new();
    if let Ok(st) = fs::metadata(base) {
        visited.insert((st.dev(), st.ino()));
    }
    let mut closed = Vec::new();
    scan_dir_report(base, &mut visited, &mut closed).map(|(tree, has_symlinked_dirs)| FsScan {
        tree,
        has_symlinked_dirs,
        closed,
    })
}

/// `scan_tree(base)` FS walk; `[]` when *base* does not exist.
pub fn scan_fs(base: &Path) -> Option<FsDir> {
    if !base.exists() {
        return Some(FsDir {
            files: vec![],
            archives: vec![],
            pdfs: vec![],
            subdirs: vec![],
        });
    }
    let mut visited = HashSet::new();
    if let Ok(st) = fs::metadata(base) {
        visited.insert((st.dev(), st.ino()));
    }
    scan_dir(base, &mut visited)
}

/// `list_images(folder_path)`: image names, `_sort_file` order.
pub fn list_images(path: &Path) -> Option<Vec<String>> {
    let mut files = Vec::new();
    for entry in fs::read_dir(path).ok()? {
        let entry = entry.ok()?;
        if !is_file_e(&entry) {
            continue;
        }
        if entry.file_name().as_bytes().first() == Some(&b'.') {
            continue;
        }
        let Some(name) = utf8_name(&entry) else {
            continue;
        };
        if classified_suffix(&entry, &name)
            .map(|s| IMAGE_EXT.contains(&s.as_str()))
            .unwrap_or(false)
        {
            files.push(name);
        }
    }
    files.sort_by(|a, b| sort_file_cmp(a, b));
    Some(files)
}

// ── compute_signature ───────────────────────────────────────────────────────

type Local = (Vec<u8>, Vec<(String, Metadata)>);

/// Python ``st_mtime_ns`` — full timestamp in ns (sec + nsec), NOT
/// ``MetadataExt::mtime_nsec`` which is only the fractional part.
fn mtime_ns(st: &Metadata) -> i64 {
    st.mtime() * 1_000_000_000 + st.mtime_nsec()
}

/// `_scan_dir_local`: local digest terms + subdir list for ONE directory.
/// Returns None on scandir/iteration error (Python propagates → caller
/// rescans); per-entry stat failures hash the name only.
fn scan_dir_local(path: &Path, dir_st: &Metadata) -> Option<Local> {
    let mut local: Vec<u8> = Vec::new();
    local.extend_from_slice(b"\x00d");
    local.extend_from_slice(&mtime_ns(dir_st).to_le_bytes());
    let mut ents = Vec::new();
    for entry in fs::read_dir(path).ok()? {
        let entry = entry.ok()?; // iteration OSError → whole-walk None
        if is_unlisted(&entry.file_name()) {
            continue;
        }
        ents.push(entry);
    }
    // Python sorts by the (UTF-8) str name — same as byte order here.
    ents.sort_by(|a, b| a.file_name().as_bytes().cmp(b.file_name().as_bytes()));
    let mut children: Vec<(String, Metadata)> = Vec::new();
    for entry in ents {
        let raw = entry.file_name();
        let nb = raw.as_bytes();
        local.extend_from_slice(b"\x00n");
        local.extend_from_slice(nb);
        let Ok(name) = std::str::from_utf8(nb) else {
            continue; // not listed either
        };
        let ft = match entry.file_type() {
            Ok(t) => t,
            Err(_) => continue, // d_type probe failed — name only
        };
        let emit_terms = |local: &mut Vec<u8>, name: &str, st: &Metadata| {
            let tag: &[u8] = if name == TOML_NAME {
                b"\x00t"
            } else if suffix_lower(name)
                .map(|s| ARCHIVE_EXT.contains(&s.as_str()) || s == PDF_EXT)
                .unwrap_or(false)
            {
                b"\x00f"
            } else {
                return;
            };
            local.extend_from_slice(tag);
            local.extend_from_slice(&mtime_ns(&st).to_le_bytes());
            local.extend_from_slice(&st.size().to_le_bytes());
        };
        if ft.is_symlink() {
            let st = match fs::metadata(entry.path()) {
                Ok(s) => s,
                Err(_) => continue, // dangling symlink — name hashed only
            };
            if st.is_dir() {
                children.push((name.to_string(), st));
            } else if st.is_file() {
                emit_terms(&mut local, name, &st);
            }
        } else if ft.is_dir() {
            let st = match fs::metadata(entry.path()) {
                Ok(s) => s,
                Err(_) => continue,
            };
            children.push((name.to_string(), st));
        } else if ft.is_file() {
            if name != TOML_NAME
                && !suffix_lower(name)
                    .map(|s| ARCHIVE_EXT.contains(&s.as_str()) || s == PDF_EXT)
                    .unwrap_or(false)
            {
                continue; // plain image etc: name only, zero stat calls
            }
            let st = match fs::metadata(entry.path()) {
                Ok(s) => s,
                Err(_) => continue,
            };
            emit_terms(&mut local, name, &st);
        }
    }
    Some((local, children))
}

fn sig_level(level: &[(PathBuf, Metadata)]) -> Vec<Option<(Vec<u8>, Vec<(String, Metadata)>)>> {
    let n = level.len();
    if n <= 2 {
        return level.iter().map(|(p, st)| scan_dir_local(p, st)).collect();
    }
    let slots: Vec<std::sync::Mutex<Option<(Vec<u8>, Vec<(String, Metadata)>)>>> =
        (0..n).map(|_| std::sync::Mutex::new(None)).collect();
    let counter = std::sync::atomic::AtomicUsize::new(0);
    std::thread::scope(|s| {
        for _ in 0..SIG_WORKERS.min(n) {
            s.spawn(|| loop {
                let i = counter.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                if i >= n {
                    break;
                }
                *slots[i].lock().unwrap() = scan_dir_local(&level[i].0, &level[i].1);
            });
        }
    });
    slots.into_iter().map(|m| m.into_inner().unwrap()).collect()
}

/// `compute_signature(root)` → sha256 hexdigest; None on any scandir or
/// root-stat `OSError`, or when *root* is missing/not a directory.
pub fn tree_signature(root: &Path) -> Option<String> {
    use sha2::Digest;
    let root_st = fs::metadata(root).ok()?;
    if !root_st.is_dir() {
        return None;
    }
    let mut visited: HashSet<(u64, u64)> = HashSet::new();
    visited.insert((root_st.dev(), root_st.ino()));
    let mut levels: Vec<Vec<(PathBuf, Metadata)>> =
        vec![vec![(root.to_path_buf(), root_st.clone())]];
    let mut locals: std::collections::HashMap<(u64, u64), Vec<u8>> = Default::default();
    let mut kids: std::collections::HashMap<(u64, u64), Vec<(String, (u64, u64))>> =
        Default::default();
    let mut level_idx = 0;
    while level_idx < levels.len() {
        let level = std::mem::take(&mut levels[level_idx]);
        let results = sig_level(&level);
        let mut next_level: Vec<(PathBuf, Metadata)> = Vec::new();
        for ((path, st), res) in level.iter().zip(results.into_iter()) {
            let (local_terms, children) = match res {
                Some(read) => read,
                None if is_closed(path) => Default::default(),
                None => return None,
            };
            let ident = (st.dev(), st.ino());
            locals.insert(ident, local_terms);
            let mut ordered: Vec<(String, (u64, u64))> = Vec::new();
            for (child_name, child_st) in children {
                let cident = (child_st.dev(), child_st.ino());
                if visited.contains(&cident) {
                    continue;
                }
                visited.insert(cident);
                ordered.push((child_name.clone(), cident));
                next_level.push((path.join(&child_name), child_st));
            }
            kids.insert(ident, ordered);
        }
        levels[level_idx] = level;
        if !next_level.is_empty() {
            levels.push(next_level);
        }
        level_idx += 1;
    }
    // Bottom-up in reverse BFS order (children combine before parents).
    let mut digests: std::collections::HashMap<(u64, u64), [u8; 32]> = Default::default();
    for level in levels.iter().rev() {
        for (_path, st) in level {
            let ident = (st.dev(), st.ino());
            let mut h = sha2::Sha256::new();
            h.update(&locals[&ident]);
            let mut k = std::mem::take(kids.get_mut(&ident).unwrap());
            k.sort_by(|a, b| a.0.cmp(&b.0));
            for (child_name, cident) in &k {
                h.update(child_name.as_bytes());
                h.update(digests[cident]);
            }
            kids.insert(ident, k);
            digests.insert(ident, h.finalize().into());
        }
    }
    let rid = (root_st.dev(), root_st.ino());
    let d = digests[&rid];
    let mut out = String::with_capacity(64);
    for b in d {
        out.push_str(&format!("{:02x}", b));
    }
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    /// #62 review: listing must classify symlinks by the RESOLVED name's
    /// suffix — `/image/` serving resolves before its extension check,
    /// so a `*.png` symlink to an extensionless target would list but
    /// 404 on serve. But serving URLs carry the ENTRY name's extension
    /// for archives/PDFs/iOS decode, so name and target must agree on
    /// the media category or the entry stays unlisted.
    #[test]
    fn list_images_classifies_symlinks_by_resolved_suffix() {
        let d = std::env::temp_dir().join(format!("bookq-scans-symlink-{}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(&d).unwrap();
        fs::write(d.join("real.png"), b"x").unwrap();
        fs::write(d.join("real.jpg"), b"x").unwrap();
        fs::write(d.join("target"), b"x").unwrap(); // extensionless
        fs::write(d.join("doc.pdf"), b"x").unwrap();
        std::os::unix::fs::symlink("real.png", d.join("link_ok.png")).unwrap();
        std::os::unix::fs::symlink("target", d.join("link_bad.png")).unwrap();
        std::os::unix::fs::symlink("missing.png", d.join("link_dead.png")).unwrap();
        // Same media category on both sides → listable.
        std::os::unix::fs::symlink("real.jpg", d.join("alias.jpeg")).unwrap();
        // Name carries no servable extension → every serving path keys
        // off the name, so it can never be served consistently.
        std::os::unix::fs::symlink("real.png", d.join("noext")).unwrap();
        // Cross-category pairs can be listed but never served.
        std::os::unix::fs::symlink("doc.pdf", d.join("mislabel.png")).unwrap();
        std::os::unix::fs::symlink("real.png", d.join("mislabel.zip")).unwrap();

        let names = list_images(&d).unwrap();
        assert!(names.iter().any(|n| n == "real.png"));
        assert!(names.iter().any(|n| n == "real.jpg"));
        assert!(names.iter().any(|n| n == "alias.jpeg"));
        assert!(!names.iter().any(|n| n.starts_with("link_bad")));
        assert!(!names.iter().any(|n| n.starts_with("link_dead")));
        assert!(!names.iter().any(|n| n == "noext"));
        assert!(!names.iter().any(|n| n.starts_with("mislabel")));

        let _ = fs::remove_dir_all(&d);
    }

    /// scan_fs bucket check: archive/pdf symlinks follow the same
    /// name↔target category agreement as images.
    #[test]
    fn scan_fs_classifies_archive_symlinks_consistently() {
        let d = std::env::temp_dir().join(format!("bookq-scans-arch-{}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(&d).unwrap();
        fs::write(d.join("real.zip"), b"x").unwrap();
        fs::write(d.join("real.pdf"), b"x").unwrap();
        fs::write(d.join("pic.png"), b"x").unwrap();
        // archive↔archive: listable (serve resolves the target).
        std::os::unix::fs::symlink("real.zip", d.join("alias.cbz")).unwrap();
        // pdf name → pdf target.
        std::os::unix::fs::symlink("real.pdf", d.join("doc2.pdf")).unwrap();
        // archive name → pdf target: disagree → unlisted.
        std::os::unix::fs::symlink("real.pdf", d.join("wrong.zip")).unwrap();
        // pdf name → archive target: disagree → unlisted.
        std::os::unix::fs::symlink("real.zip", d.join("wrong.pdf")).unwrap();
        // extensionless name → archive target: unlisted (name can't type it).
        std::os::unix::fs::symlink("real.zip", d.join("noext")).unwrap();

        let tree = scan_fs(&d).unwrap();
        assert!(tree.archives.iter().any(|n| n == "real.zip"));
        assert!(tree.archives.iter().any(|n| n == "alias.cbz"));
        assert!(tree.pdfs.iter().any(|n| n == "real.pdf"));
        assert!(tree.pdfs.iter().any(|n| n == "doc2.pdf"));
        assert!(!tree.archives.iter().any(|n| n.starts_with("wrong")));
        assert!(!tree.pdfs.iter().any(|n| n.starts_with("wrong")));
        assert!(!tree.archives.iter().any(|n| n == "noext"));
        assert!(!tree.pdfs.iter().any(|n| n == "noext"));
        assert!(tree.files.iter().any(|n| n == "pic.png"));

        let _ = fs::remove_dir_all(&d);
    }

    /// One entry nobody can read is a gap in the library, not the end of it.
    #[test]
    #[cfg(unix)]
    fn one_unreadable_entry_does_not_empty_the_library() {
        use std::os::unix::ffi::OsStrExt;
        use std::os::unix::fs::PermissionsExt;
        let d = std::env::temp_dir().join(format!("bookq-scans-closed-{}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(d.join("open")).unwrap();
        fs::write(d.join("open/1.jpg"), b"x").unwrap();
        fs::create_dir_all(d.join("work/closed")).unwrap();
        fs::write(d.join("work/1.jpg"), b"x").unwrap();
        // Copied from a machine that wrote Shift JIS; macOS refuses the name.
        let _ = fs::write(
            d.join(std::ffi::OsStr::from_bytes(b"work/\x8a\x43.jpg")),
            b"x",
        );
        let closed = d.join("work/closed");
        fs::set_permissions(&closed, fs::Permissions::from_mode(0o000)).unwrap();
        // Root reads everything.
        let is_closed = fs::read_dir(&closed).is_err();

        let scan = scan_fs_report(&d);
        let signature = tree_signature(&d);
        fs::set_permissions(&closed, fs::Permissions::from_mode(0o755)).unwrap();
        assert!(scan_fs_report(&d).unwrap().closed.is_empty());
        let _ = fs::remove_dir_all(&d);

        let scan = scan.expect("the rest can be read");
        let expected = if is_closed { vec![closed] } else { vec![] };
        assert_eq!(scan.closed, expected, "or it would pass for complete");
        let tree = scan.tree;
        let names: Vec<&str> = tree.subdirs.iter().map(|(n, _)| n.as_str()).collect();
        assert_eq!(names, ["open", "work"]);
        assert_eq!(tree.subdirs[1].1.files, ["1.jpg"]);
        assert_eq!(tree.subdirs[1].1.subdirs.is_empty(), is_closed);
        assert!(signature.is_some(), "or no change is ever noticed");
    }

    /// What a NAS or a desktop keeps beside the books are not books.
    #[test]
    fn what_other_programs_leave_behind_is_not_listed() {
        let d = std::env::temp_dir().join(format!("bookq-scans-litter-{}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        for name in [
            "@eaDir",
            "#recycle",
            "@Recycle",
            "$RECYCLE.BIN",
            "__MACOSX",
            "recycle",
        ] {
            fs::create_dir_all(d.join(name)).unwrap();
            fs::write(d.join(name).join("1.jpg"), b"x").unwrap();
        }
        let tree = scan_fs(&d).unwrap();
        let _ = fs::remove_dir_all(&d);
        let names: Vec<&str> = tree.subdirs.iter().map(|(n, _)| n.as_str()).collect();
        assert_eq!(names, ["recycle"]);
    }

    #[test]
    #[cfg(unix)]
    fn scan_dir_entries_suppresses_parent_symlink_cycle_like_full_scan() {
        let d = std::env::temp_dir().join(format!("bookq-scans-cycle-{}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(d.join("a")).unwrap();
        std::os::unix::fs::symlink(d.join("a"), d.join("a/loop")).unwrap();

        let shallow = scan_dir_entries(&d.join("a")).unwrap();
        assert!(!shallow.dirs.iter().any(|n| n == "loop"));
        let full = scan_fs(&d).unwrap();
        let a = full
            .subdirs
            .iter()
            .find(|(name, _)| name == "a")
            .map(|(_, child)| child)
            .unwrap();
        assert!(!a.subdirs.iter().any(|(name, _)| name == "loop"));

        let _ = fs::remove_dir_all(&d);
    }
}
