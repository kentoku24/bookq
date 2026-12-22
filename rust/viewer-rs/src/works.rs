//! Works: what a reader calls a series, resolved from how the folders happen
//! to be laid out.
//!
//! `/api/v1/tree` hands out folders. A reader wants "the next volume", and
//! where that lives depends on who filed the library: `作品/第1巻`,
//! `作者/作品/第1巻`, `作品 第01巻.zip` next to its siblings, `作品/第1巻/第1話`.
//! This module turns any of those into the same shape — a [`Work`] with its
//! [`Book`]s in reading order — so the depth of a folder never decides
//! whether the last page of a volume is a dead end.
//!
//! It reads the *physical* skeleton (`CacheData::fs`), not the flattened tree:
//! a work that owns one volume today keeps the same book path when the second
//! volume arrives, so its reading position survives.
//!
//! The one question everything hangs on is "does this name count something?"
//! ([`counter`]). Names that count and share what comes before the number are
//! one work; a folder whose children are bare counters *is* the work.

use std::collections::HashMap;
use std::path::Path;

use bookq_core::FsDir;

use crate::tree::{FolderNode, Node};

/// What a name counts. The order is the reading order of mixed siblings.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Kind {
    Volume,
    Chapter,
    /// A number with no unit (`作品 03`, `03`).
    Bare,
    /// Belongs to the work but counts nothing (`番外編`).
    Extra,
}

impl Kind {
    pub fn as_str(self) -> &'static str {
        match self {
            Kind::Volume => "volume",
            Kind::Chapter => "chapter",
            Kind::Bare => "number",
            Kind::Extra => "extra",
        }
    }
}

/// `prefix` counts-from `label`: `潮風 第2巻` → prefix `潮風`, label `第2巻`.
#[derive(Clone, Debug, PartialEq)]
pub struct Counter {
    pub kind: Kind,
    pub prefix: String,
    pub label: String,
}

/// A run of pages that lives in one folder or archive.
#[derive(Clone, Debug, PartialEq)]
pub struct Part {
    pub path: String,
    pub title: String,
    pub pages: usize,
}

/// One volume (or one chapter, when that is how the work is cut).
#[derive(Clone, Debug, PartialEq)]
pub struct Book {
    /// Identity: the folder/archive holding it. For a volume made of chapter
    /// folders this is the volume folder and `parts` are the chapters.
    pub path: String,
    pub label: String,
    pub kind: Kind,
    pub pages: usize,
    /// Library path of the first page.
    pub cover: String,
    pub parts: Vec<Part>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Work {
    pub id: String,
    pub title: String,
    pub author: Option<String>,
    /// The folder it was found in (`""` at the root): neighbours on the shelf.
    pub folder: String,
    pub books: Vec<Book>,
}

// ── names ────────────────────────────────────────────────────────────────────

fn strip_archive_suffix(name: &str) -> &str {
    let lower = name.to_ascii_lowercase();
    for ext in [".zip", ".cbz", ".rar", ".cbr", ".epub", ".pdf"] {
        if lower.ends_with(ext) && name.len() > ext.len() {
            return &name[..name.len() - ext.len()];
        }
    }
    name
}

/// Full-width digits and Latin letters to ASCII, one char for one char, so
/// positions in the folded text are positions in the original.
fn fold(c: char) -> char {
    match c {
        '０'..='９' | 'Ａ'..='Ｚ' | 'ａ'..='ｚ' => char::from_u32(c as u32 - 0xFEE0)
            .unwrap_or(c)
            .to_ascii_lowercase(),
        '\u{3000}' => ' ',
        '＃' => '#',
        '．' => '.',
        '（' => '(',
        '）' => ')',
        _ => c.to_ascii_lowercase(),
    }
}

fn is_kanji_number(c: char) -> bool {
    "〇一二三四五六七八九十百千".contains(c)
}

fn is_number(c: char) -> bool {
    c.is_ascii_digit() || is_kanji_number(c)
}

const VOLUME_UNITS: &str = "巻集冊部";
const CHAPTER_UNITS: &str = "話章回夜幕節";

/// Characters that only glue a prefix to its number.
fn is_glue(c: char) -> bool {
    c.is_whitespace() || "-_.,・:：、。~〜～–—　".contains(c)
}

fn tidy(s: &str) -> String {
    s.trim_matches(is_glue).to_string()
}

/// Closing-bracket notes at the end of a file name (`(DL版)`, `[雑誌]`) say
/// nothing about the count.
fn without_trailing_notes(chars: &[char]) -> usize {
    let mut end = chars.len();
    loop {
        while end > 0 && chars[end - 1].is_whitespace() {
            end -= 1;
        }
        let open = match chars.get(end.wrapping_sub(1)) {
            Some(')') => '(',
            Some(']') => '[',
            Some('】') => '【',
            _ => return end,
        };
        let Some(at) = chars[..end - 1].iter().rposition(|&c| c == open) else {
            return end;
        };
        // `(2)` / `(上)` is the count itself, not a note about it.
        let inside = &chars[at + 1..end - 1];
        let counts = !inside.is_empty()
            && (inside.iter().all(|c| c.is_ascii_digit())
                || matches!(inside, ['上' | '中' | '下' | '前' | '後']));
        if at == 0 || counts {
            return end;
        }
        end = at;
    }
}

/// Find what `name` counts, if anything.
pub fn counter(name: &str) -> Option<Counter> {
    let original: Vec<char> = strip_archive_suffix(name).chars().collect();
    let chars: Vec<char> = original.iter().map(|&c| fold(c)).collect();
    let n = chars.len();
    let make = |kind: Kind, start: usize| {
        let text = |r: std::ops::Range<usize>| original[r].iter().collect::<String>();
        Counter {
            kind,
            prefix: tidy(&text(0..start)),
            label: tidy(&text(start..n)),
        }
    };
    let number_end = |mut i: usize| {
        let from = i;
        while i < n && is_number(chars[i]) {
            i += 1;
        }
        // 第1.5話
        if i > from && i + 1 < n && chars[i] == '.' && chars[i + 1].is_ascii_digit() {
            i += 1;
            while i < n && chars[i].is_ascii_digit() {
                i += 1;
            }
        }
        i
    };
    let unit = |c: Option<&char>| {
        c.and_then(|c| {
            if VOLUME_UNITS.contains(*c) {
                Some(Kind::Volume)
            } else if CHAPTER_UNITS.contains(*c) {
                Some(Kind::Chapter)
            } else {
                None
            }
        })
    };
    // 第N巻 / 第N話, then N巻 / N話 (ASCII digits only: 三巻 without 第 is rare
    // and 千夜一夜 is a title).
    for i in 0..n {
        if chars[i] == '第' {
            let j = i
                + 1
                + chars[i + 1..]
                    .iter()
                    .take_while(|c| c.is_whitespace())
                    .count();
            let e = number_end(j);
            let u = e + chars[e..].iter().take_while(|c| c.is_whitespace()).count();
            if e > j {
                if let Some(kind) = unit(chars.get(u)) {
                    return Some(make(kind, i));
                }
            }
        }
    }
    for i in 0..n {
        if chars[i].is_ascii_digit()
            && (i == 0 || !chars[i - 1].is_ascii_digit() && chars[i - 1] != '.')
        {
            let e = number_end(i);
            if let Some(kind) = unit(chars.get(e)) {
                return Some(make(kind, i));
            }
        }
    }
    // vol.3 / v03 / ch-12 / ep.4 / #7
    const LATIN: &[(&str, Kind)] = &[
        ("volume", Kind::Volume),
        ("vol", Kind::Volume),
        ("chapter", Kind::Chapter),
        ("chap", Kind::Chapter),
        ("episode", Kind::Chapter),
        ("ep", Kind::Chapter),
        ("ch", Kind::Chapter),
        ("v", Kind::Volume),
        ("#", Kind::Chapter),
    ];
    for i in 0..n {
        if i > 0 && chars[i - 1].is_ascii_alphanumeric() {
            continue;
        }
        for (word, kind) in LATIN {
            let w: Vec<char> = word.chars().collect();
            if chars[i..].starts_with(&w) {
                let mut j = i + w.len();
                while j < n && matches!(chars[j], ' ' | '.' | '-' | '_') {
                    j += 1;
                }
                if j < n && chars[j].is_ascii_digit() {
                    return Some(make(*kind, i));
                }
            }
        }
    }
    let end = without_trailing_notes(&chars);
    let body = &chars[..end];
    // 上・中・下 / 前編・後編, standing on their own at the end.
    for tail in [
        "上巻", "中巻", "下巻", "前編", "中編", "後編", "(上)", "(中)", "(下)", "上", "中", "下",
    ] {
        let t: Vec<char> = tail.chars().collect();
        if body.ends_with(&t) {
            let start = end - t.len();
            let alone = start == 0 || is_glue(chars[start - 1]) || t.len() > 1;
            if alone {
                return Some(make(Kind::Volume, start));
            }
        }
    }
    // 作品 03, 作品(3), 作品3
    let mut close = end;
    if close > 0 && chars[close - 1] == ')' {
        close -= 1;
    }
    let digits = body[..close]
        .iter()
        .rev()
        .take_while(|c| c.is_ascii_digit())
        .count();
    if digits > 0 {
        let mut start = close - digits;
        if close < end {
            if start > 0 && chars[start - 1] == '(' {
                start -= 1;
            } else {
                return None;
            }
        }
        return Some(make(Kind::Bare, start));
    }
    // 03 灯りの坂
    let lead = body.iter().take_while(|c| c.is_ascii_digit()).count();
    if lead > 0 && body.get(lead).is_some_and(|&c| is_glue(c)) {
        return Some(make(Kind::Bare, 0));
    }
    None
}

/// Grouping key: case, width, spacing and separators do not make two works.
fn key(s: &str) -> String {
    s.chars().map(fold).filter(|c| !is_glue(*c)).collect()
}

/// `[作者] 作品` → (作品, 作者).
fn split_author(name: &str) -> (String, Option<String>) {
    let s = strip_archive_suffix(name).trim();
    for (open, close) in [('[', ']'), ('［', '］'), ('【', '】')] {
        if let Some(rest) = s.strip_prefix(open) {
            if let Some((author, title)) = rest.split_once(close) {
                let (author, title) = (author.trim(), tidy(title));
                if !author.is_empty() && !title.is_empty() {
                    return (title, Some(author.to_string()));
                }
            }
        }
    }
    (s.to_string(), None)
}

fn base(path: &str) -> &str {
    path.rsplit('/').next().unwrap_or(path)
}

fn join(parent: &str, name: &str) -> String {
    if parent.is_empty() {
        name.to_string()
    } else {
        format!("{parent}/{name}")
    }
}

// ── the walk ─────────────────────────────────────────────────────────────────

/// What one directory entry contributes before works are formed.
struct Unit {
    name: String,
    path: String,
    parts: Vec<Part>,
    cover: String,
}

impl Unit {
    fn book(&self, label: String, kind: Kind) -> Book {
        Book {
            path: self.path.clone(),
            label,
            kind,
            pages: self.parts.iter().map(|p| p.pages).sum(),
            cover: self.cover.clone(),
            parts: self.parts.clone(),
        }
    }
}

struct Walk<'a> {
    /// Archive and PDF nodes by library path (their inner listing).
    archives: HashMap<String, &'a FolderNode>,
    out: Vec<Work>,
}

fn collect_archives<'a>(
    nodes: &'a [Node],
    parent: &str,
    out: &mut HashMap<String, &'a FolderNode>,
) {
    for node in nodes {
        if let Node::Folder(f) = node {
            let path = join(parent, &f.name);
            if f.archive {
                out.insert(path, f);
            } else {
                collect_archives(&f.children, &path, out);
            }
        }
    }
}

fn count_images(node: &FolderNode) -> usize {
    node.children
        .iter()
        .map(|c| match c {
            Node::Image { .. } => 1,
            Node::Folder(f) => count_images(f),
        })
        .sum()
}

impl Walk<'_> {
    fn archive_units(&self, name: &str, path: &str) -> Vec<Unit> {
        let Some(node) = self.archives.get(path) else {
            return Vec::new();
        };
        let Some(thumb) = &node.thumb else {
            return Vec::new();
        };
        // `作品 全3巻.zip` holding volume folders is a folder in all but name.
        let inner: Vec<&FolderNode> = node.children.iter().filter_map(Node::as_folder).collect();
        let volumes = inner.len() > 1
            && inner.len() == node.children.len()
            && inner
                .iter()
                .all(|f| counter(&f.name).is_some_and(|c| c.kind == Kind::Volume));
        if volumes {
            return inner
                .iter()
                .filter_map(|f| {
                    let p = join(path, &f.name);
                    Some(Unit {
                        name: f.name.to_string(),
                        cover: join(&p, f.thumb.as_ref()?),
                        parts: vec![Part {
                            path: p.clone(),
                            title: base(&f.name).to_string(),
                            pages: count_images(f),
                        }],
                        path: p,
                    })
                })
                .collect();
        }
        vec![Unit {
            name: name.to_string(),
            path: path.to_string(),
            cover: join(path, thumb),
            parts: vec![Part {
                path: path.to_string(),
                title: strip_archive_suffix(name).to_string(),
                pages: count_images(node),
            }],
        }]
    }

    fn images_unit(name: &str, path: &str, dir: &FsDir) -> Option<Unit> {
        let first = dir.files.first()?;
        Some(Unit {
            name: name.to_string(),
            path: path.to_string(),
            cover: join(path, first),
            parts: vec![Part {
                path: path.to_string(),
                title: name.to_string(),
                pages: dir.files.len(),
            }],
        })
    }

    fn is_leaf(dir: &FsDir) -> bool {
        !dir.files.is_empty()
            && dir.subdirs.is_empty()
            && dir.archives.is_empty()
            && dir.pdfs.is_empty()
    }

    /// A counted folder whose children are all plain chapter folders reads as
    /// one volume with chapters inside.
    fn volume_of_chapters(name: &str, path: &str, dir: &FsDir) -> Option<Unit> {
        if counter(name).is_none_or(|c| c.kind != Kind::Volume)
            || dir.subdirs.is_empty()
            || !dir.archives.is_empty()
            || !dir.pdfs.is_empty()
            || !dir.subdirs.iter().all(|(_, d)| Self::is_leaf(d))
        {
            return None;
        }
        let mut parts = Vec::new();
        let mut cover = None;
        if let Some(own) = Self::images_unit(name, path, dir) {
            cover = Some(own.cover);
            parts.extend(own.parts);
        }
        for (child, d) in &dir.subdirs {
            let p = join(path, child);
            let unit = Self::images_unit(child, &p, d)?;
            cover.get_or_insert(unit.cover);
            parts.extend(unit.parts);
        }
        Some(Unit {
            name: name.to_string(),
            path: path.to_string(),
            parts,
            cover: cover?,
        })
    }

    fn visit(&mut self, name: &str, path: &str, dir: &FsDir) {
        let mut units: Vec<Unit> = Vec::new();
        for file in dir.archives.iter().chain(&dir.pdfs) {
            let p = join(path, file);
            let found = self.archive_units(file, &p);
            if found.len() > 1 {
                self.form(strip_archive_suffix(file), &p, None, found, 1);
            } else {
                units.extend(found);
            }
        }
        for (child, d) in &dir.subdirs {
            let p = join(path, child);
            if Self::is_leaf(d) {
                units.extend(Self::images_unit(child, &p, d));
            } else if let Some(volume) = Self::volume_of_chapters(child, &p, d) {
                units.push(volume);
            } else {
                self.visit(child, &p, d);
            }
        }
        units.sort_by(|a, b| bookq_core::natural_cmp(&a.name, &b.name));
        let own = (!path.is_empty())
            .then(|| Self::images_unit(name, path, dir))
            .flatten();
        let depth = if path.is_empty() {
            0
        } else {
            path.matches('/').count() + 1
        };
        self.form(name, path, own, units, depth);
    }

    /// Turn the units found in one folder into works.
    fn form(&mut self, name: &str, path: &str, own: Option<Unit>, units: Vec<Unit>, depth: usize) {
        let folder = path.rsplit_once('/').map_or("", |(p, _)| p);
        let (title, author) = split_author(name);
        let title_key = key(&title);
        let counted: Vec<Option<Counter>> = units.iter().map(|u| counter(base(&u.name))).collect();
        let group_key = |c: &Counter| {
            let k = key(&split_author(&c.prefix).0);
            if depth > 0 && (k.is_empty() || k == title_key || k == key(name)) {
                String::new()
            } else {
                k
            }
        };
        let is_main = |c: &Option<Counter>| {
            c.as_ref()
                .is_some_and(|c| depth > 0 && group_key(c).is_empty())
        };

        // Named but uncounted siblings two folders down (`作者/作品/灯りの坂`)
        // are chapters; one folder down (`作者/短編A`) they are works. The web
        // reader draws the same line (SIBLING_AUTOLOAD_MIN_DEPTH).
        let titled_chapters = depth >= 2 && units.len() > 1 && counted.iter().all(Option::is_none);

        if titled_chapters || counted.iter().any(is_main) {
            let mut mine: Vec<Book> = Vec::new();
            let mut others: Vec<(Unit, Option<Counter>)> = Vec::new();
            for (u, c) in units.into_iter().zip(counted) {
                if titled_chapters {
                    mine.push(u.book(strip_archive_suffix(&u.name).to_string(), Kind::Chapter));
                } else if is_main(&c) {
                    let c = c.expect("is_main");
                    mine.push(u.book(c.label, c.kind));
                } else {
                    others.push((u, c));
                }
            }
            mine.sort_by(|a, b| a.kind.cmp(&b.kind)); // stable: natural order within
            if let Some(own) = own {
                mine.insert(0, own.book(title.clone(), Kind::Extra));
            }
            // A side story with its own run (`外伝 第1巻…`) is its own work; a
            // single extra goes at the end of this one.
            let mut side: HashMap<String, usize> = HashMap::new();
            for (_, c) in &others {
                if let Some(c) = c {
                    *side.entry(group_key(c)).or_default() += 1;
                }
            }
            let (series, extras): (Vec<_>, Vec<_>) = others
                .into_iter()
                .partition(|(_, c)| c.as_ref().is_some_and(|c| side[&group_key(c)] > 1));
            mine.extend(
                extras
                    .iter()
                    .map(|(u, _)| u.book(strip_archive_suffix(&u.name).to_string(), Kind::Extra)),
            );
            self.out.push(Work {
                id: path.to_string(),
                title,
                author: author.clone(),
                folder: folder.to_string(),
                books: mine,
            });
            self.series(path, author, series);
            return;
        }

        if let Some(own) = own {
            self.out.push(Work {
                id: path.to_string(),
                title: title.clone(),
                author: author.clone(),
                folder: folder.to_string(),
                books: vec![own.book(title, Kind::Extra)],
            });
        }
        self.series(path, author, units.into_iter().zip(counted).collect());
    }

    /// Group by the text before the count; whatever counts nothing stands alone.
    fn series(&mut self, path: &str, author: Option<String>, units: Vec<(Unit, Option<Counter>)>) {
        let mut order: Vec<(String, Vec<(Unit, Option<Counter>)>)> = Vec::new();
        for (u, c) in units {
            let k = match &c {
                Some(c) if !key(&c.prefix).is_empty() => key(&split_author(&c.prefix).0),
                _ => format!("\0{}", u.path),
            };
            match order.iter_mut().find(|(have, _)| *have == k) {
                Some((_, g)) => g.push((u, c)),
                None => order.push((k, vec![(u, c)])),
            }
        }
        for (_, group) in order {
            let first = &group[0];
            let single = group.len() == 1;
            let whole = strip_archive_suffix(base(&first.0.name)).to_string();
            let (title, own_author) = split_author(match &first.1 {
                Some(c) if !c.prefix.is_empty() => &c.prefix,
                _ => &whole,
            });
            let id = if single {
                first.0.path.clone()
            } else {
                format!("{path}//{title}")
            };
            self.out.push(Work {
                id,
                author: own_author.or_else(|| author.clone()),
                folder: path.to_string(),
                books: group
                    .iter()
                    .map(|(u, c)| match c {
                        Some(c) if !c.prefix.is_empty() => u.book(c.label.clone(), c.kind),
                        _ => u.book(title.clone(), Kind::Extra),
                    })
                    .collect(),
                title,
            });
        }
    }
}

/// Every work in the library, in shelf-folder order.
pub fn resolve(fs: &FsDir, tree: &[Node]) -> Vec<Work> {
    let mut archives = HashMap::new();
    collect_archives(tree, "", &mut archives);
    let mut walk = Walk {
        archives,
        out: Vec::new(),
    };
    walk.visit("", "", fs);
    let mut works = walk.out;
    works.retain(|w| w.books.iter().any(|b| b.pages > 0));
    works
}

/// The book a stored position belongs to. Positions are keyed by the folder a
/// client had open; the web flattens a work with one volume into one folder
/// (`作品` for `作品/第1巻`), so a key that is no book any more finds the one
/// under it with as many pages.
pub fn book_for_position<'a>(
    by_part: &HashMap<&'a str, (&'a Work, &'a Book, usize)>,
    works: &'a [Work],
    folder: &str,
    total: usize,
) -> Option<(&'a Work, &'a Book, usize)> {
    if let Some(hit) = by_part.get(folder) {
        return Some(*hit);
    }
    let under = format!("{folder}/");
    works.iter().find_map(|w| {
        w.books.iter().find_map(|b| {
            b.parts
                .iter()
                .position(|p| p.path.starts_with(&under) && p.pages == total)
                .map(|i| (w, b, i))
        })
    })
}

/// Lookup used by [`book_for_position`]: part path → (work, book, part index).
pub fn parts_index(works: &[Work]) -> HashMap<&str, (&Work, &Book, usize)> {
    let mut map = HashMap::new();
    for w in works {
        for b in &w.books {
            for (i, p) in b.parts.iter().enumerate() {
                map.insert(p.path.as_str(), (w, b, i));
            }
        }
    }
    map
}

/// When a book arrived: the newer of its folder/archive mtimes, epoch seconds.
pub fn arrived(library: &Path, book: &Book) -> i64 {
    book.parts
        .iter()
        .filter_map(|p| {
            std::fs::metadata(library.join(&p.path))
                .ok()?
                .modified()
                .ok()
        })
        .filter_map(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_secs() as i64)
        .max()
        .unwrap_or(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn c(name: &str) -> Option<(Kind, String, String)> {
        counter(name).map(|c| (c.kind, c.prefix, c.label))
    }
    fn some(kind: Kind, prefix: &str, label: &str) -> Option<(Kind, String, String)> {
        Some((kind, prefix.into(), label.into()))
    }

    #[test]
    fn counts_what_people_write() {
        assert_eq!(c("第1巻"), some(Kind::Volume, "", "第1巻"));
        assert_eq!(
            c("潮風 第０２巻.zip"),
            some(Kind::Volume, "潮風", "第０２巻")
        );
        assert_eq!(c("潮風（3）"), some(Kind::Bare, "潮風", "（3）"));
        assert_eq!(
            c("潮風 03 (DL版).cbz"),
            some(Kind::Bare, "潮風", "03 (DL版)")
        );
        assert_eq!(c("潮風 12巻"), some(Kind::Volume, "潮風", "12巻"));
        assert_eq!(
            c("第十二話 灯りの坂"),
            some(Kind::Chapter, "", "第十二話 灯りの坂")
        );
        assert_eq!(c("第1.5話"), some(Kind::Chapter, "", "第1.5話"));
        assert_eq!(c("Shiokaze v03"), some(Kind::Volume, "Shiokaze", "v03"));
        assert_eq!(c("ch-12"), some(Kind::Chapter, "", "ch-12"));
        assert_eq!(c("潮風 下"), some(Kind::Volume, "潮風", "下"));
        assert_eq!(c("潮風 後編"), some(Kind::Volume, "潮風", "後編"));
        assert_eq!(c("03 灯りの坂"), some(Kind::Bare, "", "03 灯りの坂"));
        assert_eq!(c("007"), some(Kind::Bare, "", "007"));
        assert_eq!(c("短編集 夜更かし"), None);
        assert_eq!(c("地下"), None, "下 at the end of a word is not a volume");
        assert_eq!(c("千夜一夜物語"), None);
        assert_eq!(c("Vivid"), None);
    }

    fn leaf(n: usize) -> FsDir {
        FsDir {
            files: (1..=n).map(|i| format!("{i:03}.jpg")).collect(),
            archives: vec![],
            pdfs: vec![],
            subdirs: vec![],
        }
    }
    fn dir(children: Vec<(&str, FsDir)>) -> FsDir {
        FsDir {
            files: vec![],
            archives: vec![],
            pdfs: vec![],
            subdirs: children
                .into_iter()
                .map(|(n, d)| (n.to_string(), d))
                .collect(),
        }
    }
    fn shape(root: FsDir) -> Vec<(String, Vec<String>)> {
        resolve(&root, &[])
            .into_iter()
            .map(|w| (w.title, w.books.into_iter().map(|b| b.label).collect()))
            .collect()
    }
    fn work(title: &str, books: &[&str]) -> (String, Vec<String>) {
        (title.into(), books.iter().map(|s| s.to_string()).collect())
    }

    #[test]
    fn volumes_join_up_at_any_depth() {
        let volumes = || {
            dir(vec![
                ("第1巻", leaf(3)),
                ("第2巻", leaf(3)),
                ("第10巻", leaf(3)),
            ])
        };
        let want = work("潮風", &["第1巻", "第2巻", "第10巻"]);
        assert_eq!(shape(dir(vec![("潮風", volumes())])), vec![want.clone()]);
        assert_eq!(
            shape(dir(vec![(
                "堀田",
                dir(vec![("潮風", volumes()), ("別作", leaf(2))])
            )])),
            vec![want, work("別作", &["別作"])]
        );
    }

    #[test]
    fn one_volume_keeps_its_path_when_the_second_arrives() {
        let path = |root| resolve(&root, &[])[0].books[0].path.clone();
        let one = path(dir(vec![("潮風", dir(vec![("第1巻", leaf(3))]))]));
        let two = path(dir(vec![(
            "潮風",
            dir(vec![("第1巻", leaf(3)), ("第2巻", leaf(3))]),
        )]));
        assert_eq!(one, "潮風/第1巻");
        assert_eq!(one, two);
    }

    #[test]
    fn an_author_folder_is_not_a_work() {
        let root = dir(vec![(
            "春野",
            dir(vec![
                ("月のコンビニ 第1巻", leaf(3)),
                ("月のコンビニ 第2巻", leaf(3)),
                ("短編A", leaf(2)),
                ("短編B", leaf(2)),
            ]),
        )]);
        assert_eq!(
            shape(root),
            vec![
                work("月のコンビニ", &["第1巻", "第2巻"]),
                work("短編A", &["短編A"]),
                work("短編B", &["短編B"]),
            ]
        );
    }

    #[test]
    fn extras_follow_and_side_series_stand_alone() {
        let root = dir(vec![(
            "潮風",
            dir(vec![
                ("外伝 第1巻", leaf(1)),
                ("外伝 第2巻", leaf(1)),
                ("番外編", leaf(1)),
                ("第1巻", leaf(1)),
                ("第2巻", leaf(1)),
            ]),
        )]);
        assert_eq!(
            shape(root),
            vec![
                work("潮風", &["第1巻", "第2巻", "番外編"]),
                work("外伝", &["第1巻", "第2巻"]),
            ]
        );
    }

    #[test]
    fn chapters_inside_a_volume_are_its_parts() {
        let root = dir(vec![(
            "潮風",
            dir(vec![
                ("第1巻", dir(vec![("第1話", leaf(4)), ("第2話", leaf(5))])),
                ("第2巻", leaf(9)),
            ]),
        )]);
        let works = resolve(&root, &[]);
        assert_eq!(works.len(), 1);
        let first = &works[0].books[0];
        assert_eq!((first.path.as_str(), first.pages), ("潮風/第1巻", 9));
        assert_eq!(first.parts[1].path, "潮風/第1巻/第2話");
        assert_eq!(first.cover, "潮風/第1巻/第1話/001.jpg");
        assert_eq!(works[0].books[1].label, "第2巻");
    }

    #[test]
    fn titled_chapters_join_only_below_a_work_folder() {
        let named = || dir(vec![("灯りの坂", leaf(2)), ("雨宿り", leaf(2))]);
        assert_eq!(shape(dir(vec![("春野", named())])).len(), 2);
        assert_eq!(
            shape(dir(vec![("春野", dir(vec![("潮風", named())]))])),
            vec![work("潮風", &["灯りの坂", "雨宿り"])]
        );
    }

    #[test]
    fn a_folder_with_its_own_pages_is_never_unreachable() {
        let mut mixed = dir(vec![("第1話", leaf(2))]);
        mixed.files = vec!["cover.jpg".into()];
        let works = resolve(&dir(vec![("潮風", mixed)]), &[]);
        assert_eq!(works[0].books.len(), 2);
        assert_eq!(works[0].books[0].path, "潮風");
        assert_eq!(works[0].books[1].path, "潮風/第1話");
    }

    #[test]
    fn a_position_saved_under_the_flattened_folder_finds_its_volume() {
        let root = dir(vec![(
            "潮風",
            dir(vec![("第1巻", leaf(3)), ("第2巻", leaf(5))]),
        )]);
        let works = resolve(&root, &[]);
        let index = parts_index(&works);
        let find =
            |f: &str, n| book_for_position(&index, &works, f, n).map(|(_, b, _)| b.path.clone());
        assert_eq!(find("潮風/第2巻", 5).as_deref(), Some("潮風/第2巻"));
        assert_eq!(find("潮風", 3).as_deref(), Some("潮風/第1巻"));
        assert_eq!(find("潮風", 4), None);
    }
}
