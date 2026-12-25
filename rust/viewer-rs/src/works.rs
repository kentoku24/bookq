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
//! Three steps:
//!
//! 1. [`counter`]: does this name count something? Names that count and share
//!    what comes before the number are one work; a folder whose children are
//!    bare counters *is* the work ([`Walk`]).
//! 2. [`united`]: works of one title in one folder are one work, whichever
//!    way each of its volumes was filed.
//! 3. [`settle`]: put the books in reading order. Of several copies of a
//!    volume one is read; the others go to the end as [`Kind::Alternate`].
//!
//! Names are compared and shown composed (NFC); paths stay as they are on
//! disk.

use std::cell::LazyCell;
use std::cmp::Ordering;
use std::collections::{HashMap, HashSet};
use std::path::Path;

use bookq_core::FsDir;
use unicode_normalization::UnicodeNormalization;

use crate::tree::{FolderNode, Node};

/// What a name counts.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    Volume,
    Chapter,
    /// A number with no unit (`作品 03`, `03`).
    Bare,
    /// Belongs to the work but counts nothing (`番外編`).
    Extra,
    /// Another copy of something above it. Not part of the reading order.
    Alternate,
}

impl Kind {
    pub fn as_str(self) -> &'static str {
        match self {
            Kind::Volume => "volume",
            Kind::Chapter => "chapter",
            Kind::Bare => "number",
            Kind::Extra => "extra",
            Kind::Alternate => "alternate",
        }
    }
}

/// `prefix` counts-from `label`: `潮風 第2巻 坂` → prefix `潮風`, label
/// `第2巻 坂`, of which `第2巻` is the count.
#[derive(Clone, Debug, PartialEq)]
pub struct Counter {
    pub kind: Kind,
    pub prefix: String,
    pub label: String,
    count: String,
    from: f64,
    to: f64,
    /// Several at once: `第1-3巻`, `全12巻`.
    pack: bool,
    /// Only a dash says so: `vol.1-2` may as well be the second part of the
    /// first.
    loose: bool,
    /// Written as nobody ends a title: `（3）`, `03`.
    tagged: bool,
}

impl Counter {
    /// `上巻`, `後編`: a part of something.
    fn is_half(&self) -> bool {
        self.count.starts_with(['上', '中', '下', '前', '後'])
    }

    /// `vol.1-1`, `第1-1話`: the first part of the first.
    fn is_piece(&self) -> bool {
        begins_with_part(&self.label[self.count.len()..])
    }

    /// `3冊の本`: no more than the beginning of a title.
    fn goes_on(&self) -> bool {
        self.label[self.count.len()..].starts_with(char::is_alphanumeric)
    }

    /// `V6`, `ダンガンV3`: as likely a title as a volume, unless it is the first. Nobody
    /// ends one with `V02`.
    fn is_model(&self) -> bool {
        let number = self.count.strip_prefix('V').unwrap_or("");
        self.from > 1.0 && number.starts_with(|c| matches!(c, '1'..='9'))
    }

    /// `潮風v1 第1話`, `潮風 1部 第1話`: the volume at the end of the title, if that is what
    /// it is. `count` leaves it there.
    fn volume_in_title(&self) -> Option<Counter> {
        let is_one = |c: char| c == '部' || fold(c).is_ascii_digit();
        if self.kind != Kind::Chapter || !self.prefix.ends_with(is_one) {
            return None;
        }
        let v = counter(&self.prefix)?;
        let is_volume = v.kind == Kind::Volume && !v.pack && v.label == v.count;
        is_volume.then(|| Counter {
            label: format!("{} {}", v.count, self.label),
            ..v
        })
    }
}

/// Of a folder around a volume: `2001夜物語 1` is the first of that, and `単行本 第1巻` of
/// what the folder around it is called.
fn volume_counter(name: &str) -> Option<Counter> {
    let mut c = counter(name)?;
    // `[春野] 2001夜物語 1`
    let title = split_author(name).0;
    if c.goes_on() && counter(&title).is_some_and(|c| c.prefix.is_empty()) {
        c = Opening::of(&title, 0).and_then(|o| o.after).unwrap_or(c);
    }
    if is_no_title(&c.prefix) {
        c.prefix.clear();
    }
    Some(c)
}

/// Does a dash and a number come right after a count?
fn begins_with_part(rest: &str) -> bool {
    let mut rest = rest.trim_start().chars().map(fold);
    rest.next().is_some_and(|c| DASHES.contains(c))
        && rest.next().is_some_and(|c| c.is_ascii_digit())
}

/// A run of numbers after the first one.
struct Run {
    end: usize,
    to: f64,
    unit: Option<Kind>,
    loose: bool,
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
    /// For an [`Kind::Alternate`]: the book that is read in its place, or the
    /// last one when it takes several.
    pub of: Option<String>,
    /// 0 when the file is there but nothing in it can be read.
    pub pages: usize,
    /// Library path of the first page; empty when there is none.
    pub cover: String,
    pub parts: Vec<Part>,
    place: Place,
}

/// What decides where a book goes among the others of its work.
#[derive(Clone, Debug, Default, PartialEq)]
struct Place {
    /// The whole name, without what only says how it was filed.
    name: String,
    /// The beginning of the label that counts; empty when nothing does.
    count: String,
    from: f64,
    to: f64,
    pack: bool,
    loose: bool,
    tagged: bool,
    /// The folder it lies in is called what the work is.
    titled: bool,
    /// Which copy it is, where a folder or title above it says so.
    edition: String,
    /// Pages lying in the work's own folder.
    own: bool,
    /// It goes with the volume it lies next to.
    is_extra: bool,
    /// Label and kind before the book was settled among others.
    found: Option<(String, Kind)>,
}

impl Book {
    /// The label after its number.
    fn rest(&self) -> &str {
        self.label.get(self.place.count.len()..).unwrap_or("")
    }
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

/// macOS and some archivers write `ガ` as two characters.
fn composed(name: &str) -> String {
    name.nfc().collect()
}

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
        '［' => '[',
        '］' => ']',
        '＜' => '<',
        '＞' => '>',
        '－' | '−' => '-',
        '＿' => '_',
        _ => c.to_ascii_lowercase(),
    }
}

fn is_kanji_number(c: char) -> bool {
    "〇一二三四五六七八九十百千".contains(c)
}

fn is_number(c: char) -> bool {
    c.is_ascii_digit() || is_kanji_number(c)
}

/// `12`, `1.5`, `十二`, `一二`.
fn value(number: &[char]) -> f64 {
    if number.iter().any(char::is_ascii_digit) {
        return number.iter().collect::<String>().parse().unwrap_or(0.0);
    }
    let (mut sum, mut digit) = (0.0, 0.0);
    for c in number {
        let unit = match c {
            '十' => 10.0,
            '百' => 100.0,
            '千' => 1000.0,
            _ => {
                let d = "〇一二三四五六七八九".chars().position(|k| k == *c);
                digit = digit * 10.0 + d.unwrap_or(0) as f64;
                continue;
            }
        };
        sum += f64::max(digit, 1.0) * unit;
        digit = 0.0;
    }
    sum + digit
}

const VOLUME_UNITS: &str = "巻集冊部";
const CHAPTER_UNITS: &str = "話章回夜幕節";
/// Units that are words as well: `100回目の告白`, `第七夜`.
const WORD_UNITS: &str = "回夜幕節";
const DASHES: &str = "-~〜～–—‐";
const BRACKETS: &str = "()[]（）［］【】「」『』〈〉《》";

fn unit(c: Option<&char>) -> Option<Kind> {
    let c = *c?;
    if VOLUME_UNITS.contains(c) {
        Some(Kind::Volume)
    } else if CHAPTER_UNITS.contains(c) {
        Some(Kind::Chapter)
    } else {
        None
    }
}

/// Characters that only glue a prefix to its number.
fn is_glue(c: char) -> bool {
    c.is_whitespace() || "-−_.,・:：、。~〜～–—　".contains(c)
}

fn tidy(s: &str) -> String {
    s.trim_matches(is_glue).to_string()
}

/// `潮風 (第1巻)` and `【第1巻】坂` split inside the brackets: take both off.
/// `rest` is what follows the count.
fn unwrapped(prefix: String, rest: String) -> (String, String) {
    let close = match prefix.chars().last() {
        Some('(') => ')',
        Some('（') => '）',
        Some('[') => ']',
        Some('［') => '］',
        Some('【') => '】',
        Some('「') => '」',
        Some('『') => '』',
        Some('〈') => '〉',
        Some('《') => '》',
        _ => return (prefix, rest),
    };
    let Some((inside, after)) = rest.split_once(close) else {
        return (prefix, rest);
    };
    let rest = match after.trim_start() {
        "" => inside.to_string(),
        after => format!("{inside} {after}"),
    };
    let end = prefix.char_indices().last().map_or(0, |(i, _)| i);
    (tidy(&prefix[..end]), rest)
}

/// Closing-bracket notes at the end of a file name (`(DL版)`, `[雑誌]`) say
/// nothing about the count. `years`: neither does `(2024)`.
fn without_trailing_notes(chars: &[char], years: bool) -> usize {
    let mut end = chars.len();
    loop {
        while end > 0 && chars[end - 1].is_whitespace() {
            end -= 1;
        }
        let open = match chars.get(end.wrapping_sub(1)) {
            Some(')') => '(',
            Some(']') => '[',
            Some('】') => '【',
            Some('>') => '<',
            _ => return end,
        };
        let Some(at) = chars[..end - 1].iter().rposition(|&c| c == open) else {
            return end;
        };
        // `(2)` / `(上)` is the count itself, not a note about it.
        let inside = &chars[at + 1..end - 1];
        let counts = !inside.is_empty()
            && (inside.iter().all(|c| c.is_ascii_digit()) && !(years && is_year(value(inside)))
                || matches!(inside, ['上' | '中' | '下' | '前' | '後']));
        if at == 0 || counts {
            return end;
        }
        end = at;
    }
}

/// `2019` in brackets is when it came out.
fn is_year(n: f64) -> bool {
    (1900.0..2100.0).contains(&n)
}

/// A name being looked at for its count.
struct Scan {
    original: Vec<char>,
    chars: Vec<char>,
}

impl Scan {
    fn of(name: &str) -> Self {
        let original: Vec<char> = name.chars().collect();
        let chars = original.iter().map(|&c| fold(c)).collect();
        Scan { original, chars }
    }

    fn blanks(&self, i: usize) -> usize {
        let rest = self.chars[i.min(self.chars.len())..].iter();
        i + rest.take_while(|c| c.is_whitespace()).count()
    }

    /// Where the name begins after `(一般コミック) [作者] `.
    fn past_brackets(&self) -> usize {
        let mut i = self.blanks(0);
        while let Some(open) = self.chars.get(i) {
            let close = match open {
                '(' => ')',
                '[' => ']',
                '【' => '】',
                _ => break,
            };
            let Some(n) = self.chars[i..].iter().position(|&c| c == close) else {
                break;
            };
            i = self.blanks(i + n + 1);
        }
        i
    }

    /// The number at `i` and where it ends, `1.5` included.
    fn number(&self, i: usize) -> Option<(usize, f64)> {
        let n = self.chars.len();
        let mut e = i;
        while e < n && is_number(self.chars[e]) {
            e += 1;
        }
        if e == i {
            return None;
        }
        if e + 1 < n && self.chars[e] == '.' && self.chars[e + 1].is_ascii_digit() {
            e += 1;
            while e < n && self.chars[e].is_ascii_digit() {
                e += 1;
            }
        }
        Some((e, value(&self.chars[i..e])))
    }

    /// `-3巻`, `〜第3巻`, `-v05` right after the count of `from`. `closed`: that
    /// count has its unit already, so `-2` is a part of it (`第1話-2`).
    fn run(&self, i: usize, from: f64, kind: Option<Kind>, closed: bool) -> Option<Run> {
        let sign = self.blanks(i);
        let c = *self.chars.get(sign)?;
        let dash = DASHES.contains(c);
        if !dash && !"・、,&+".contains(c) {
            return None;
        }
        let mut j = self.blanks(sign + 1);
        let apart = j > sign + 1;
        let start = j;
        if self.chars.get(j) == Some(&'第') {
            j = self.blanks(j + 1);
        } else {
            let word = self.chars[j..].iter();
            let word = word.take_while(|c| c.is_ascii_alphabetic() || **c == '.');
            j += word.count();
        }
        let marked = j > start;
        let (e, to) = self.number(j)?;
        let u = self.blanks(e);
        let own = unit(self.chars.get(u));
        // `第1話 - 2人の坂` goes on with a title, and so does `第1話・100%の恋`.
        let ends = self.chars.get(e).is_none_or(|c| !c.is_alphanumeric());
        let plainly = own.is_some() || marked;
        if to <= from
            || (own.is_none() && !ends)
            || (!plainly && (apart || closed || (!dash && to != from + 1.0)))
        {
            return None;
        }
        if kind.is_some() && own.is_some() && kind != own {
            return None;
        }
        // `第1部-v04` is a volume of the part.
        if closed && "部章".contains(self.chars[i - 1]) && self.chars[start] == 'v' {
            return None;
        }
        Some(Run {
            end: if own.is_some() { u + 1 } else { e },
            to,
            unit: own.or(kind),
            loose: !plainly,
        })
    }

    /// `2024-01-05` at the end of the first `end` characters: the day a
    /// magazine came out.
    fn date(&self, end: usize) -> Option<(usize, f64)> {
        let mut at = end;
        let mut parts = [0.0; 3];
        let mut signs = [' '; 2];
        for (i, most) in [(2, 2), (1, 2), (0, 4)] {
            let digits = self.chars[..at].iter().rev();
            let n = digits.take_while(|c| c.is_ascii_digit()).count();
            if n == 0 || n > most {
                return None;
            }
            parts[i] = value(&self.chars[at - n..at]);
            at -= n;
            if i > 0 {
                signs[i - 1] = *self.chars.get(at.checked_sub(1)?)?;
                at -= 1;
            }
        }
        let [y, m, d] = parts;
        let is_date = is_year(y) && (1.0..13.0).contains(&m) && (1.0..32.0).contains(&d);
        (is_date && signs[0] == signs[1] && "-_./".contains(signs[0]))
            .then_some((at, y * 10000.0 + m * 100.0 + d))
    }

    fn found(&self, kind: Kind, at: std::ops::Range<usize>, from: f64, to: f64) -> Counter {
        let text = |r: std::ops::Range<usize>| self.original[r].iter().collect::<String>();
        let count = text(at.clone());
        let (prefix, rest) = unwrapped(tidy(&text(0..at.start)), text(at.end..self.chars.len()));
        Counter {
            kind,
            prefix,
            label: tidy(&format!("{count}{rest}")),
            count,
            from,
            to,
            pack: to > from,
            loose: false,
            tagged: false,
        }
    }

    /// The count of `kind` at `at`, and the run that begins with it.
    fn found_run(
        &self,
        kind: Kind,
        at: std::ops::Range<usize>,
        from: f64,
        run: Option<Run>,
    ) -> Counter {
        let Some(run) = run else {
            return self.found(kind, at, from, from);
        };
        Counter {
            loose: run.loose,
            ..self.found(kind, at.start..run.end, from, run.to)
        }
    }

    /// `全12巻`, `12巻セット`: how many there are, not which one it is.
    fn total(&self) -> Option<Counter> {
        for i in 0..self.chars.len() {
            let all = self.chars[i] == '全';
            let starts = self.chars[i].is_ascii_digit()
                && (i == 0 || !self.chars[i - 1].is_ascii_digit() && self.chars[i - 1] != '.');
            if !all && !starts {
                continue;
            }
            let Some((e, to)) = self.number(if all { self.blanks(i + 1) } else { i }) else {
                continue;
            };
            let Some(kind) = unit(self.chars.get(e)) else {
                continue;
            };
            let after: String = self.chars[e + 1..].iter().collect();
            // `第3巻 完結`, `03巻 完結`: which one it is, and that it is the last.
            let nth = self.chars[i] == '0'
                || self.chars[..i].iter().rfind(|c| !c.is_whitespace()) == Some(&'第');
            let word = ["セット", "完結", "まで", "分"].iter().find(|w| {
                let rest = after.trim_start().strip_prefix(**w);
                rest.is_some_and(|rest| match **w {
                    "完結" => !nth,
                    // `分冊版`, `分かれ道`
                    "分" => !rest.starts_with(char::is_alphanumeric),
                    _ => true,
                })
            });
            let end = match word {
                Some(w) => self.blanks(e + 1) + w.chars().count(),
                None if all => e + 1,
                None => continue,
            };
            return Some(Counter {
                pack: true,
                ..self.found(kind, i..end, 1.0, to)
            });
        }
        None
    }

    fn count(&self) -> Option<Counter> {
        // 第N巻 / 第N話, then N巻 / N話, then vol.3 / ch-12.
        let marked = self.with_unit(true);
        let plain = self.with_unit(false);
        let latin = self.with_word();
        let is_chapter = |f: &&(usize, Counter)| f.1.kind == Kind::Chapter;
        if let Some((at, _)) = marked.as_ref().or(plain.as_ref()).filter(is_chapter) {
            // `潮風 1巻 第1話`, `潮風 v01 第1話`: the volume it is in comes first. But
            // `3冊の本 第1話` and `ダンガンV3 第1話` are titles, and `2部 第1話` starts over.
            let volume = |f: &&(usize, Counter)| {
                let &(i, ref c) = *f;
                let end = i + c.count.chars().count();
                let ends = end == *at || self.chars.get(end).is_none_or(|c| !c.is_alphanumeric());
                let is_v = self.chars[i] == 'v' && !self.chars[i..].starts_with(&['v', 'o', 'l']);
                let is_apart = i > 0 && !self.chars[i - 1].is_alphanumeric();
                c.kind == Kind::Volume
                    && i < *at
                    && ends
                    && !c.count.ends_with('部')
                    && (!is_v || is_apart || self.chars[i + 1] == '0')
            };
            let volumes = [&plain, &latin].into_iter().flatten().filter(volume);
            if let Some((_, c)) = volumes.min_by_key(|(i, _)| *i) {
                return Some(c.clone());
            }
        }
        if let Some((_, c)) = marked.or(plain).or(latin) {
            return Some(c);
        }
        let end = without_trailing_notes(&self.chars, true);
        self.at_end(end).or_else(|| {
            let with_year = without_trailing_notes(&self.chars, false);
            (with_year > end).then(|| self.at_end(with_year)).flatten()
        })
    }

    /// The first `第N巻` / `第N話`, or without `marked` the first `N巻` / `N話`, and
    /// where it begins. ASCII digits only: 三巻 without 第 is rare and 千夜一夜 is a
    /// title.
    fn with_unit(&self, marked: bool) -> Option<(usize, Counter)> {
        let chars = &self.chars;
        for i in 0..chars.len() {
            let starts = if marked {
                chars[i] == '第'
            } else {
                chars[i].is_ascii_digit()
                    && (i == 0 || !chars[i - 1].is_ascii_digit() && chars[i - 1] != '.')
            };
            if !starts {
                continue;
            }
            let Some((e, from)) = self.number(if marked { self.blanks(i + 1) } else { i }) else {
                continue;
            };
            let u = if marked { self.blanks(e) } else { e };
            // `100回目の告白` is a title.
            if !marked && chars[u..].starts_with(&['回', '目']) {
                continue;
            }
            if let Some(kind) = unit(chars.get(u)) {
                let run = self.run(u + 1, from, Some(kind), true);
                return Some((i, self.found_run(kind, i..u + 1, from, run)));
            }
            // `潮風2 - 3巻` is the third of `潮風2`.
            let glued = !marked && i > 0 && chars[i - 1].is_alphanumeric();
            if glued && chars.get(e).is_some_and(|c| c.is_whitespace()) {
                continue;
            }
            // `第10-1話`: the first part of the tenth. Nothing runs backwards.
            if !glued && chars.get(e).is_some_and(|&c| DASHES.contains(c)) {
                let part = self.number(e + 1).filter(|&(_, part)| part <= from);
                let kind = part.and_then(|(p, _)| unit(chars.get(p)));
                if let Some(kind) = kind.filter(|&k| marked || k == Kind::Chapter) {
                    return Some((i, self.found(kind, i..e, from, from)));
                }
            }
            if let Some(run) = self.run(e, from, None, false) {
                if let Some(kind) = run.unit {
                    return Some((i, self.found_run(kind, i..e, from, Some(run))));
                }
            }
        }
        None
    }

    /// vol.3 / v03 / ch-12 / ep.4 / #7, and where it begins.
    fn with_word(&self) -> Option<(usize, Counter)> {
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
        let chars = &self.chars;
        let n = chars.len();
        for i in 0..n {
            if i > 0 && chars[i - 1].is_ascii_alphanumeric() && chars[i] != '#' {
                continue;
            }
            for (word, kind) in LATIN {
                let w: Vec<char> = word.chars().collect();
                if !chars[i..].starts_with(&w) {
                    continue;
                }
                let mut j = i + w.len();
                while j < n && matches!(chars[j], ' ' | '.' | '-' | '_') {
                    j += 1;
                }
                if j < n && chars[j].is_ascii_digit() {
                    let (e, from) = self.number(j)?;
                    let run = self.run(e, from, Some(*kind), false);
                    return Some((i, self.found_run(*kind, i..e, from, run)));
                }
            }
        }
        None
    }

    /// A count without a unit, at the end of the first `end` characters or at
    /// their beginning.
    fn at_end(&self, end: usize) -> Option<Counter> {
        let chars = &self.chars;
        let body = &chars[..end];
        // 上・中・下 / 前編・後編, standing on their own at the end.
        for (tail, nth) in [
            ("上巻", 1.0),
            ("中巻", 2.0),
            ("下巻", 3.0),
            ("前編", 1.0),
            ("中編", 2.0),
            ("後編", 3.0),
            ("上", 1.0),
            ("中", 2.0),
            ("下", 3.0),
        ] {
            let t: Vec<char> = tail.chars().collect();
            let close = match body.last() {
                Some(')') if t.len() == 1 => end - 1,
                _ => end,
            };
            if !body[..close].ends_with(&t) {
                continue;
            }
            let start = close - t.len();
            let alone = if close < end {
                start > 0 && chars[start - 1] == '('
            } else {
                start == 0 || is_glue(chars[start - 1]) || t.len() > 1
            };
            if alone {
                return Some(self.found(Kind::Volume, start..close, nth, nth));
            }
        }
        // 作品 03, 作品(3), 作品3, 作品 1.5, 作品 01-12
        let close = match body.last() {
            Some(')') => end - 1,
            _ => end,
        };
        let first_of = |close: usize| {
            let digits = body[..close].iter().rev();
            close - digits.take_while(|c| c.is_ascii_digit()).count()
        };
        if let Some((start, day)) = self.date(close) {
            if close == end || (start > 0 && chars[start - 1] == '(') {
                return Some(self.found(Kind::Bare, start..close, day, day));
            }
        }
        let mut start = first_of(close);
        if start < close {
            if start > 1 && chars[start - 1] == '.' && chars[start - 2].is_ascii_digit() {
                start = first_of(start - 1);
            }
            // `03v2`: the second try at the third.
            if start > 1 && chars[start - 1] == 'v' && chars[start - 2].is_ascii_digit() {
                let s = first_of(start - 1);
                let nth = value(&chars[s..start - 1]);
                return Some(self.found(Kind::Bare, s..start - 1, nth, nth));
            }
            let to = value(&chars[start..close]);
            let mut from = to;
            let mut at = close;
            if start > 1 && DASHES.contains(chars[start - 1]) {
                let s = first_of(start - 1);
                let before = value(&chars[s..start - 1]);
                let alone = s == 0
                    || !chars[s - 1].is_alphanumeric()
                        && !(DASHES.contains(chars[s - 1])
                            && s > 1
                            && chars[s - 2].is_ascii_digit());
                if s < start - 1 && alone && before < to && !is_year(to) {
                    (start, from) = (s, before);
                } else if (1..=3).contains(&(start - 1 - s)) && alone && to <= before {
                    // `2-1`, `10-10`: the first part of the second, the tenth of the tenth.
                    (at, start, from) = (start - 1, s, before);
                }
            }
            if close < end && (start == 0 || chars[start - 1] != '(') {
                return None;
            }
            let to = if at < close { from } else { to };
            return Some(Counter {
                loose: to > from,
                ..self.found(Kind::Bare, start..at, from, to)
            });
        }
        // 03 灯りの坂
        let lead = body.iter().take_while(|c| c.is_ascii_digit()).count();
        let ends = |c: &char| is_glue(*c) || "([【<".contains(*c);
        if lead > 0 && body.get(lead).is_some_and(ends) {
            let nth = value(&chars[..lead]);
            return Some(self.found(Kind::Bare, 0..lead, nth, nth));
        }
        self.amid(false)
    }

    /// The 1 of `ルート 66-1`, where 66 belongs to the title.
    fn after_dash(&self) -> Option<Counter> {
        let end = without_trailing_notes(&self.chars, true);
        let digits = self.chars[..end].iter().rev();
        let start = end - digits.take_while(|c| c.is_ascii_digit()).count();
        let before = start.checked_sub(2).map(|i| &self.chars[i..start])?;
        let is_second = before[0].is_ascii_digit() && DASHES.contains(before[1]);
        let nth = value(&self.chars[start..end]);
        (is_second && start < end).then(|| self.found(Kind::Bare, start..end, nth, nth))
    }

    /// 作品 (3) - 作者, 作品 3 - 灯りの坂, 作品 03 灯りの坂. With `any`, 作品 3 灯りの坂
    /// too, which may as well be a title.
    fn amid(&self, any: bool) -> Option<Counter> {
        let chars = &self.chars;
        for i in 1..chars.len() {
            let bracketed = chars[i - 1] == '(';
            let apart = chars[i - 1].is_whitespace() || chars[i - 1] == '_';
            if !chars[i].is_ascii_digit() || !(bracketed || apart) {
                continue;
            }
            let Some((e, nth)) = self.number(i) else {
                continue;
            };
            let closes = if bracketed {
                chars.get(e) == Some(&')')
            } else if any || (chars[i] == '0' && e > i + 1) {
                let ends = |c: &char| c.is_whitespace() || "_([【<".contains(*c);
                chars.get(e).is_some_and(ends)
            } else {
                matches!(chars.get(e..e + 3), Some([a, dash, b])
                    if a.is_whitespace() && DASHES.contains(*dash) && b.is_whitespace())
            };
            if closes && !is_year(nth) && (i > 1 || bracketed) {
                return Some(self.found(Kind::Bare, i..e, nth, nth));
            }
        }
        None
    }
}

/// A name that begins with a count. Most are chapters (`第3話 灯りの坂`), but there
/// are titles like that: `48幕の秘密 2巻`, `第七夜 第3巻`.
struct Opening {
    unit: char,
    nth: f64,
    /// Only `[作者]` stands before it.
    is_signed: bool,
    /// `第三章の女`: the sentence goes on, as it does in few names of chapters.
    is_title: bool,
    /// `2001夜物語`: so does the word.
    is_word: bool,
    /// What the name counts if it begins with a title.
    after: Option<Counter>,
    /// It does, whatever stands next to it.
    certain: bool,
}

impl Opening {
    /// `depth`: how many of them the name had before this.
    fn of(name: &str, depth: usize) -> Option<Self> {
        let scan = Scan::of(name);
        let chars = &scan.chars;
        let i = scan.past_brackets();
        let marked = *chars.get(i)? == '第';
        if !marked && !chars[i].is_ascii_digit() {
            return None;
        }
        let (e, nth) = scan.number(if marked { scan.blanks(i + 1) } else { i })?;
        let u = if marked { scan.blanks(e) } else { e };
        let unit = *chars.get(u).filter(|c| CHAPTER_UNITS.contains(**c))?;
        let from = u + 1;
        let gap = |c: &&char| c.is_whitespace() || **c == '_';
        let start = from + chars[from..].iter().take_while(gap).count();
        let words = &chars[start..];
        let glued = start == from && words.first().is_some_and(|c| c.is_alphanumeric());
        let goes_on = glued.then(|| words.strip_prefix(&['目']).unwrap_or(words));
        // `第1話のぞみ` is what that chapter is called.
        let is_title = goes_on.is_some_and(|w| {
            let is_hiragana = |c: &char| ('\u{3041}'..='\u{309f}').contains(c);
            matches!(w, ['の' | 'で', c, ..] if c.is_alphabetic() && !is_hiragana(c))
        });

        let opening = Opening {
            unit,
            nth,
            is_signed: i > 0,
            is_title,
            is_word: glued && !marked && WORD_UNITS.contains(unit),
            after: None,
            certain: false,
        };
        let rest: String = scan.original[start..].iter().collect();
        let Some(c) = counter_at(&rest, depth + 1) else {
            return Some(opening);
        };
        let bracketed = words.starts_with(&['(']);
        let is_volume = c.kind == Kind::Volume;
        let is_word = WORD_UNITS.contains(unit);
        // `第1夜-2` is a part of that night, and so is `第1夜 前編`. But no chapter
        // has an `上巻`.
        let is_half = c.is_half() && !c.count.ends_with('巻');
        let is_note = c.count.starts_with('全') && (!is_volume || bracketed);
        let certain = !is_half
            && !is_note
            && match unit {
                '夜' if c.kind != Kind::Bare => true,
                '夜' if c.prefix.is_empty() => start > from || bracketed,
                _ if c.prefix.is_empty() || !glued => false,
                // `2001夜物語 03`
                _ if is_word && !marked => is_volume || c.tagged,
                _ => is_volume && is_title,
            };
        let perhaps = glued
            && !c.prefix.is_empty()
            && if marked {
                !is_half && (is_word || is_volume && words[0] == 'の')
            } else {
                is_word || !is_half && c.kind != Kind::Chapter
            };
        let title = rest.find(&c.prefix).map_or(0, |at| at + c.prefix.len());
        let count: String = scan.original[..start].iter().collect();
        Some(Opening {
            after: (certain || perhaps || is_title).then(|| Counter {
                prefix: tidy(&format!("{count}{}", &rest[..title])),
                ..c
            }),
            certain,
            ..opening
        })
    }
}

/// No file system takes a longer name. Inside an archive there may be one.
const NAME_MAX: usize = 1024;

/// Nor does anybody begin a title with more counts than this.
const OPENINGS_MAX: usize = 3;

/// Find what `name` counts, if anything.
pub fn counter(name: &str) -> Option<Counter> {
    counter_at(name, 0)
}

fn counter_at(name: &str, depth: usize) -> Option<Counter> {
    if name.len() > NAME_MAX {
        return None;
    }
    let name = composed(name);
    let mut c = counted_in(strip_archive_suffix(&name), depth)?;
    let in_brackets =
        |(i, _): (usize, &str)| name[..i].trim_end().ends_with(['(', '（', '[', '［', '【']);
    c.tagged = name.match_indices(&c.count).any(in_brackets)
        || c.count.chars().count() > 1 && c.count.starts_with(['0', '０']);
    Some(c)
}

/// The number in `潮風 10 雨宿り`, if it is one.
fn perhaps_counter(name: &str) -> Option<Counter> {
    Scan::of(strip_archive_suffix(&composed(name))).amid(true)
}

fn counted_in(name: &str, depth: usize) -> Option<Counter> {
    // Behind every count that a name begins with there may be another.
    let opening = (depth < OPENINGS_MAX).then(|| Opening::of(name, depth));
    if let Some(title) = opening.flatten().filter(|o| o.certain) {
        return title.after;
    }
    let mut scan = Scan::of(name);
    let Some(total) = scan.total() else {
        return scan.count();
    };
    // `潮風 第3巻 (全12巻)` is the third.
    let at = total.count.chars().count();
    let from = (0..scan.original.len())
        .find(|&i| {
            scan.original[i..]
                .iter()
                .take(at)
                .copied()
                .eq(total.count.chars())
        })
        .unwrap_or(0);
    let mut masked = scan.chars.clone();
    masked[from..from + at].fill(' ');
    std::mem::swap(&mut scan.chars, &mut masked);
    // Nor is the `1-` of `1-12巻セット` a number of its own.
    match scan.count() {
        Some(c) if !DASHES.contains(scan.chars[from.saturating_sub(1)]) => Some(c),
        _ => {
            scan.chars = masked;
            Some(scan.count().filter(|c| c.pack).unwrap_or(total))
        }
    }
}

/// Grouping key: case, width, spacing, separators and the way a character is
/// put together do not make two works.
fn key(s: &str) -> String {
    s.nfkc().map(fold).filter(|c| !is_glue(*c)).collect()
}

/// `[作者] 作品`, `(一般コミック) [作者] 作品` → (作品, 作者).
fn split_author(name: &str) -> (String, Option<String>) {
    let whole = strip_archive_suffix(name).trim();
    let mut s = whole;
    while let Some((_, rest)) = s
        .strip_prefix(['(', '（'])
        .and_then(|s| s.split_once([')', '）']))
    {
        s = rest.trim_start();
    }
    if !s.starts_with(['[', '［', '【']) {
        s = whole;
    }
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

/// The title a folder gives, and its author: `潮風 全12巻` is about `潮風`.
fn split_title(name: &str) -> (String, Option<String>) {
    let (title, author) = split_author(name);
    match counter(&title) {
        Some(c) if c.pack && !c.prefix.is_empty() => (c.prefix, author),
        _ => (title, author),
    }
}

/// Words that tell one copy of a volume from another, and whether to rather
/// read that one. They mean something only where there *are* two: `修正` may
/// as well be the title of a chapter.
const COPIES: &[(&str, i8)] = &[
    ("高画質版", 1),
    ("高画質", 1),
    ("高解像度版", 1),
    ("高解像度", 1),
    ("修正版", 1),
    ("修正", 1),
    ("差し替え", 1),
    ("fixed", 1),
    ("fix", 1),
    ("hq", 1),
    ("電子版", 0),
    ("dl版", 0),
    ("別版", -1),
    ("旧版", -1),
    ("低画質版", -1),
    ("低画質", -1),
    ("のコピー", -1),
    ("コピー", -1),
    ("duplicate", -1),
    ("dup", -1),
    ("backup", -1),
    ("copy", -1),
    ("alt", -1),
    ("old", -1),
];

/// A name without the words of [`COPIES`], as a key.
struct Plain {
    key: String,
    words: String,
    rank: i8,
}

fn plain(s: &str) -> Plain {
    plain_where(s, |_, _| true)
}

/// Of a title, where such a word counts only when it was put after it or in
/// brackets: `潮風_old`, but not `Old Boy`.
fn plain_title(s: &str) -> Plain {
    plain_where(s, |chars, word| {
        let close = |c: &char| ")]】』」".contains(*c);
        let after = chars[word.end..].iter().find(|c| !c.is_whitespace());
        let before = chars[..word.start]
            .iter()
            .rfind(|c| !c.is_whitespace())
            .is_some_and(|c| "([【『「".contains(*c));
        (before && after.is_some_and(close))
            || !chars[word.end..].iter().any(|c| c.is_alphanumeric())
    })
}

fn plain_where(s: &str, counts: impl Fn(&[char], std::ops::Range<usize>) -> bool) -> Plain {
    let original: Vec<char> = s.nfc().collect();
    let mut chars: Vec<char> = original.iter().map(|&c| fold(c)).collect();
    let mut found: Vec<(usize, String)> = Vec::new();
    let mut rank = 0;
    // Once more after every find: the next word may stand at the end now.
    while let Some((at, better)) = COPIES.iter().find_map(|(word, better)| {
        let w: Vec<char> = word.chars().collect();
        let latin = w[0].is_ascii();
        // These are never the end of a longer word.
        let clear = ["版", "画質", "解像度"].iter().any(|e| word.ends_with(e)) || w[0] == 'の';
        let is_joined = |c: &char| {
            if latin {
                c.is_ascii_alphanumeric()
            } else {
                c.is_alphanumeric()
            }
        };
        (0..(chars.len() + 1).saturating_sub(w.len()))
            .map(|i| i..i + w.len())
            .find(|r| {
                chars[r.clone()] == w[..]
                    && (clear || r.start == 0 || !is_joined(&chars[r.start - 1]))
                    && !chars.get(r.end).is_some_and(is_joined)
                    && counts(&chars, r.clone())
            })
            .map(|r| (r, *better))
    }) {
        found.push((at.start, original[at.clone()].iter().collect()));
        chars[at].fill(' ');
        rank = if better < 0 || rank < 0 {
            -1
        } else {
            rank.max(better)
        };
    }
    found.sort();
    let words: Vec<String> = found.into_iter().map(|(_, w)| w).collect();
    let rest: String = chars
        .into_iter()
        .filter(|c| !BRACKETS.contains(*c))
        .collect();
    Plain {
        key: key(&rest),
        words: words.join(" "),
        rank,
    }
}

const FORMATS: &[&str] = &[
    "epub",
    "pdf",
    "zip",
    "cbz",
    "rar",
    "cbr",
    "jpg",
    "jpeg",
    "png",
    "webp",
    "avif",
    "image",
    "images",
    "画像",
    "単行本",
    "本編",
];

/// What else people call a folder for the pages or the volumes of the one it
/// lies in.
const WRAPPERS: &[&str] = &[
    "本",
    "本体",
    "本文",
    "中身",
    "漫画",
    "マンガ",
    "まんが",
    "コミック",
    "コミックス",
    "書籍",
    "電子書籍",
    "自炊",
    "スキャン",
    "データ",
    "元データ",
    "ファイル",
    "ページ",
    "原稿",
    "新しいフォルダ",
    "新しいフォルダー",
    "名称未設定フォルダ",
    "book",
    "books",
    "comic",
    "comics",
    "manga",
    "scan",
    "scans",
    "raw",
    "raws",
    "data",
    "file",
    "files",
    "page",
    "pages",
    "img",
    "imgs",
    "pic",
    "pics",
    "picture",
    "pictures",
    "content",
    "contents",
    "original",
    "originals",
    "download",
    "downloads",
    "folder",
    "newfolder",
    "untitledfolder",
    "tmp",
    "temp",
    "px",
    "dpi",
];

/// `短編A/scan`, `潮風/data/第1巻`: a folder that says nothing about what is in it.
/// Only its name tells, since `作者/作品` looks just the same: a word that is not
/// known here is taken for a title.
fn only_wraps(name: &str) -> bool {
    fn known(words: &str) -> bool {
        let known_after = |w: &&str| words.strip_prefix(w).is_some_and(known);
        words.is_empty() || FORMATS.iter().chain(WRAPPERS).any(|w| known_after(w))
    }
    // `スキャン画像 (2)`, `jpg_1200px`
    let mut words = plain(name).key;
    words.retain(|c| !c.is_ascii_digit());
    !words.is_empty() && known(&words)
}

/// `作品/epub/…`, `作品/高画質版/…`: a folder that says how its files were
/// made and nothing about what they are. Returns which copy that makes them.
fn only_files(name: &str) -> Option<String> {
    if FORMATS.contains(&key(name).as_str()) {
        return Some(String::new());
    }
    let p = plain(name);
    (p.key.is_empty() && !p.words.is_empty()).then_some(p.words)
}

/// `単行本 第1巻`, `Book 1`: what comes before the number says what is counted, not of
/// what.
fn is_no_title(prefix: &str) -> bool {
    const WORDS: &[&str] = &[
        "book",
        "books",
        "part",
        "season",
        "シーズン",
        "期",
        "第期",
        "tome",
        "t",
        "no",
        "volume",
        "巻",
        "コミックス",
        "一般コミック",
        "電子書籍",
        "文庫",
    ];
    let mut words = key(prefix);
    words.retain(|c| !BRACKETS.contains(c) && c != '.');
    // `1期 1巻`, but not `No.6 第1巻`.
    let season = words.trim_matches(|c: char| c.is_ascii_digit());
    let is_season = ["期", "season", "シーズン"].contains(&season);
    // `新装版 第1巻`
    let is_version = words.ends_with('版') && words.chars().count() <= 6;
    is_season
        || is_version
        || WORDS.contains(&&*words)
        || !words.is_empty() && (only_wraps(&words) || only_files(&words).is_some())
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
    edition: String,
    /// What it counts, and of what, by the folder it lies in: its name may tell less, as
    /// that of `v1/第1話` or of `潮風 第1巻/01` does.
    within: Option<Counter>,
    /// It goes with the volume it lies next to.
    is_extra: bool,
}

impl Unit {
    /// This in the folder called `name`, which `c` counts.
    fn within(mut self, name: &str, c: &Counter) -> Self {
        let own = base(&self.name);
        self.within = Some(Counter {
            label: tidy(&format!("{} {}", c.label, strip_archive_suffix(own))),
            ..c.clone()
        });
        self.name = format!("{name} {own}");
        self
    }

    fn pages(&self) -> usize {
        self.parts.iter().map(|p| p.pages).sum()
    }

    fn title(&self) -> String {
        strip_archive_suffix(base(&self.name)).to_string()
    }

    fn book(&self, label: String, kind: Kind) -> Book {
        Book {
            path: self.path.clone(),
            label,
            kind,
            of: None,
            pages: self.pages(),
            cover: self.cover.clone(),
            parts: self.parts.clone(),
            place: Place {
                name: self.title(),
                edition: self.edition.clone(),
                ..Place::default()
            },
        }
    }

    fn counted(&self, c: Counter) -> Book {
        let mut b = self.book(c.label, c.kind);
        b.place.count = c.count;
        (b.place.from, b.place.to) = (c.from, c.to);
        (b.place.pack, b.place.loose) = (c.pack, c.loose);
        b.place.tagged = c.tagged;
        b.place.is_extra = self.is_extra;
        b
    }
}

/// A folder as the walk sees it: without the folders below that have nothing to
/// read in them, and past those that only wrap another.
struct Dir<'a> {
    path: String,
    /// Where all this lies; deeper than `path` when there is nothing there but a
    /// folder that wraps it.
    at: String,
    files: &'a [String],
    archives: &'a [String],
    pdfs: &'a [String],
    subdirs: Vec<(&'a String, Dir<'a>)>,
}

impl<'a> Dir<'a> {
    /// The folder called `name` at `path`, unless it is empty.
    fn of(name: &str, path: &str, fs: &'a FsDir) -> Option<Self> {
        let subdirs = fs.subdirs.iter();
        let subdirs = subdirs.filter_map(|(n, d)| Some((n, Dir::of(n, &join(path, n), d)?)));
        let mut dir = Dir {
            path: path.to_string(),
            at: path.to_string(),
            files: &fs.files,
            archives: &fs.archives,
            pdfs: &fs.pdfs,
            subdirs: subdirs.collect(),
        };
        if dir.subdirs.is_empty() && !dir.has_files() {
            return None;
        }
        let is_wrapper = |(inner, d): &(&String, Dir)| !path.is_empty() && wraps(name, inner, d);
        while dir.lone().is_some_and(is_wrapper) {
            dir = Dir {
                path: dir.path,
                ..dir.subdirs.remove(0).1
            };
        }
        Some(dir)
    }

    fn has_files(&self) -> bool {
        !(self.files.is_empty() && self.archives.is_empty() && self.pdfs.is_empty())
    }

    /// What its folders, archives and documents are called.
    fn names(&self) -> impl Iterator<Item = &'a String> + '_ {
        let dirs = self.subdirs.iter().map(|(name, _)| *name);
        dirs.chain(self.archives).chain(self.pdfs)
    }

    /// The one folder in it, if there is nothing else.
    fn lone(&self) -> Option<&(&'a String, Dir<'a>)> {
        match &self.subdirs[..] {
            [only] if !self.has_files() => Some(only),
            _ => None,
        }
    }
}

/// Is all that is in the folder `outer`, the folder `inner`, only there to hold
/// what `outer` names? A name that says something else is that of a work, and
/// `outer` its author.
fn wraps(outer: &str, inner: &str, dir: &Dir) -> bool {
    if only_wraps(inner) || key(inner) == key(outer) {
        return true;
    }
    match (counter(outer), counter(inner)) {
        // `潮風 第1話/第1話`
        (Some(a), Some(b)) => {
            let of = |c: &Counter| key(&split_author(&c.prefix).0);
            // `第1巻/潮風 第1巻` has its title inside only.
            let is_same = b.prefix.is_empty() || of(&a) == of(&b);
            // Nor is `第三章の女/第三章の女 第1話` the third chapter.
            let is_title = a.label != a.count && key(inner).starts_with(&key(outer));
            is_same
                && !is_title
                && a.kind != Kind::Bare
                && a.kind == b.kind
                && key(&a.count) == key(&b.count)
        }
        // `第1話/灯りの坂`: no author is called that, so the pages in there are the
        // chapter. `10巻以上/潮風` is a shelf.
        (Some(c), None) => {
            let is_one = c.kind != Kind::Bare && !c.pack && !c.count.ends_with('部');
            let is_word = c.count.ends_with(|u| WORD_UNITS.contains(u));
            is_one && !is_word && c.label == c.count && Walk::is_leaf(dir)
        }
        _ => false,
    }
}

/// What lies in one folder.
#[derive(Default)]
struct Found {
    units: Vec<Unit>,
    /// Pages of the folder itself.
    own: Option<Unit>,
    /// There are works of their own among its subfolders.
    is_shelf: bool,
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

/// What opens a volume, in the order it is read in.
const FRONT: &[&str] = &[
    "カバー",
    "表紙",
    "cover",
    "口絵",
    "カラー",
    "扉",
    "はじめに",
    "まえがき",
    "目次",
];
const OPENING: &[&str] = &["プロローグ", "序章", "prologue"];

/// What closes it, in the order it is read in.
const CLOSING: &[&[&str]] = &[
    &["最終"],
    &["エピローグ", "終章", "epilogue"],
    EXTRAS,
    &["あとがき", "後書き", "奥付", "afterword"],
];

/// Where a chapter stands in its volume, going by its name.
struct Chapter {
    /// 0 for its chapters, less for what opens the volume, more for what closes it.
    place: isize,
    /// The name up to its `前編` or `上`.
    stem: String,
    half: f64,
}

impl Chapter {
    /// `is_shared` tells whether most of the others begin like that.
    fn of(name: &str, is_shared: impl Fn(&str) -> bool) -> Self {
        let name = composed(name);
        let count = counter(&name);
        // `第3話 おまけ` is the third, but `おまけ 第1話` is not the first.
        let title = count.as_ref().map_or(&*name, |c| &c.prefix).to_lowercase();
        let has = |words: &&[&str]| words.iter().any(|w| title.contains(w));
        // `00表紙`, `潮風_01プロローグ`: they are in order as they are. But `潮風01 プロローグ`
        // comes before `潮風01 第1話`.
        let of_volume = |number: Option<&str>| number.is_some_and(&is_shared);
        let first = {
            let text = name.trim_start_matches(|c| BRACKETS.contains(c) || is_glue(c));
            let rest = text.trim_start_matches(char::is_numeric);
            (rest.len() < text.len()).then(|| &name[..name.len() - rest.len()])
        };
        let before_opening = || {
            let lower = name.to_lowercase();
            let at = OPENING.iter().find_map(|word| lower.find(word))?;
            let before = name.get(..at)?.trim_end_matches(is_glue);
            let text = before.trim_end_matches(|c: char| c.is_ascii_digit());
            let is_number = before.len() > text.len() + 1 && before[text.len()..].starts_with('0');
            is_number.then_some(before)
        };
        let number = first.or_else(before_opening);
        let is_numbered = number.is_some() && !of_volume(number);
        // `カバー絵`, `カラー口絵`
        let known = key(&name);
        let is_front = |word: &&str| {
            let rest = known.strip_prefix(&key(word));
            rest.is_some_and(|rest| ["", "絵", "口絵", "ページ", "イラスト"].contains(&rest))
        };
        let place = if let Some(i) = CLOSING.iter().position(|words| has(words)) {
            i as isize + 1
        } else if is_numbered {
            0
        } else if let Some(i) = FRONT.iter().position(|word| is_front(&word)) {
            i as isize - FRONT.len() as isize - 1
        } else {
            -isize::from(has(&OPENING))
        };
        // `前編`, `第1話 灯りの坂 前編`, `第1話（前編）`
        let rest = match &count {
            Some(c) if !c.is_half() => &c.label[c.count.len()..],
            _ => &name,
        };
        let half = |rest: &str| counter(rest).filter(Counter::is_half);
        // `前編 (DL版)`, `（前編）`, `前編「坂」`, `坂（前編） 10P`
        let half = half(rest)
            .or_else(|| half(&rest.replace(|c| BRACKETS.contains(c), " ")))
            .or_else(|| {
                let is_end = |c: char| is_glue(c) || BRACKETS.contains(c);
                let mut words = rest.split(is_end);
                words.find_map(|w| half(w).filter(|h| h.count == w))
            });
        let end = half.as_ref().and_then(|h| name.rfind(&h.count));
        // `第1話（` is what is left of `第1話（前編）`.
        let stem = match end {
            Some(end) => name[..end].trim_end_matches(|c| is_glue(c) || BRACKETS.contains(c)),
            None => &name,
        };
        Chapter {
            place,
            stem: tidy(stem),
            half: half.map_or(0.0, |h| h.from),
        }
    }

    fn cmp(&self, other: &Self) -> Ordering {
        self.place
            .cmp(&other.place)
            .then_with(|| bookq_core::natural_cmp(&self.stem, &other.stem))
            .then(self.half.total_cmp(&other.half))
    }
}

/// The folders of a volume as they are read. Those that say nothing about it
/// stay as they are, which is by name.
fn as_read<T>(folders: impl Iterator<Item = T>, name: impl Fn(&T) -> &str) -> Vec<T> {
    let folders: Vec<T> = folders.collect();
    let names: Vec<String> = folders.iter().map(|f| composed(name(f))).collect();
    let is_shared = |head: &str| {
        let others = names.iter().filter(|n| n.starts_with(head));
        2 * others.count() > names.len().max(2)
    };
    let chapters: Vec<Chapter> = names.iter().map(|n| Chapter::of(n, is_shared)).collect();
    let mut all: Vec<(Chapter, T)> = chapters.into_iter().zip(folders).collect();
    all.sort_by(|(a, _), (b, _)| a.cmp(b));
    all.into_iter().map(|(_, f)| f).collect()
}

/// The folders in an archive, as they are read.
fn folders_in(node: &FolderNode) -> Vec<&FolderNode> {
    as_read(node.children.iter().filter_map(Node::as_folder), |f| {
        &f.name
    })
}

/// Whether the pages beside the folders of an archive come before all of these.
/// `None` when they are neither before nor after them.
fn loose_first(node: &FolderNode) -> Option<bool> {
    if !node.children.iter().any(Node::is_folder) {
        return Some(true);
    }
    // One look at each: there may be thousands of both.
    let bounds = |of_folders: bool| {
        let all = node.children.iter().filter(|c| c.is_folder() == of_folders);
        let end = if of_folders { "/" } else { "" };
        let mut all = all.map(|c| format!("{}{end}", c.name()));
        let first = all.next()?;
        Some(all.fold((first.clone(), first), |(low, high), name| {
            if bookq_core::natural_cmp(&name, &low) == Ordering::Less {
                (name, high)
            } else if bookq_core::natural_cmp(&name, &high) == Ordering::Greater {
                (low, name)
            } else {
                (low, high)
            }
        }))
    };
    let (Some(pages), Some(folders)) = (bounds(false), bounds(true)) else {
        return Some(true);
    };
    let precedes = |a: &str, b: &str| bookq_core::natural_cmp(a, b) == Ordering::Less;
    if precedes(&pages.1, &folders.0) {
        Some(true)
    } else if !precedes(&pages.0, &folders.1) {
        Some(false)
    } else {
        None
    }
}

/// The first of all pages below, going by their names alone.
fn first_by_name(node: &FolderNode) -> Option<String> {
    let first = |c: &Node| match c {
        Node::Image { .. } => Some(c.name().to_string()),
        Node::Folder(f) => Some(join(&f.name, &first_by_name(f)?)),
    };
    let all = node.children.iter().filter_map(first);
    all.min_by(|a, b| bookq_core::natural_cmp(a, b))
}

/// The page an archive opens with, as a library path: the first of [`parts_of`].
fn cover_of(node: &FolderNode, path: &str) -> Option<String> {
    let page = node.children.iter().find(|c| !c.is_folder());
    let page = page.map(|page| join(path, page.name()));
    let inside = || {
        let folders = folders_in(node).into_iter();
        folders
            .map(|f| cover_of(f, &join(path, &f.name)))
            .find_map(|c| c)
    };
    match loose_first(node) {
        Some(true) => page.or_else(inside),
        Some(false) => inside().or(page),
        None => first_by_name(node).map(|page| join(path, &page)),
    }
}

/// The folders of an archive that hold its pages. Their paths are those of the
/// tree: whoever browses it keeps the place in a book under them.
fn parts_of(node: &FolderNode, path: &str, title: &str) -> Vec<Part> {
    let part = |pages: usize| Part {
        path: path.to_string(),
        title: title.to_string(),
        pages,
    };
    let Some(first) = loose_first(node) else {
        // Pages between the folders: all of it is one run.
        return vec![part(count_images(node))];
    };
    let inner = folders_in(node);
    let loose = node.children.len() - inner.len();
    let own = (loose > 0 || inner.is_empty()).then(|| part(loose));
    let mut parts = Vec::new();
    for f in &inner {
        let name = composed(&f.name);
        let is_all = inner.len() == 1 && loose == 0;
        let title = if is_all { title } else { &name };
        parts.extend(parts_of(f, &join(path, &f.name), title));
    }
    let at = if first { 0 } else { parts.len() };
    parts.splice(at..at, own);
    parts
}

/// The volume that `潮風 1巻 第1話` and `潮風 1巻 第2話` say they are in, if all that
/// name one name the same.
fn volume_around<'n>(names: impl Iterator<Item = &'n str>) -> Option<f64> {
    let has_chapter =
        |c: &Counter| counter(&c.label[c.count.len()..]).is_some_and(|c| c.kind == Kind::Chapter);
    let mut nth = None;
    let mut has_chapters = false;
    for c in names.filter_map(counter) {
        if c.kind != Kind::Volume {
            continue;
        }
        if c.pack || c.is_half() || *nth.get_or_insert(c.from) != c.from {
            return None;
        }
        has_chapters |= has_chapter(&c);
    }
    nth.filter(|_| has_chapters)
}

/// A tankōbon has more pages than this, a chapter fewer.
const BOOK_PAGES: usize = 100;

impl Walk<'_> {
    fn archive_units(&self, name: &str, path: &str) -> Vec<Unit> {
        let Some(node) = self.archives.get(path) else {
            return Vec::new();
        };
        // `作品 全3巻.zip` holding volume folders is a folder in all but name.
        let inner: Vec<&FolderNode> = node.children.iter().filter_map(Node::as_folder).collect();
        let volumes = inner.len() > 1
            && inner.len() == node.children.len()
            && inner
                .iter()
                .all(|f| match counter(&f.name).map(|c| c.kind) {
                    Some(Kind::Volume) => true,
                    Some(Kind::Bare) => count_images(f) >= BOOK_PAGES,
                    _ => false,
                })
            && volume_around(inner.iter().map(|f| &*f.name)).is_none();
        if volumes {
            return inner
                .iter()
                .filter_map(|f| {
                    let p = join(path, &f.name);
                    Some(Unit {
                        name: composed(&f.name),
                        cover: cover_of(f, &p)?,
                        parts: parts_of(f, &p, &composed(base(&f.name))),
                        path: p,
                        edition: String::new(),
                        within: None,
                        is_extra: false,
                    })
                })
                .collect();
        }
        let name = composed(name);
        vec![Unit {
            path: path.to_string(),
            // Nothing to show: it is damaged, or holds no pictures.
            cover: cover_of(node, path).unwrap_or_default(),
            parts: parts_of(node, path, strip_archive_suffix(&name)),
            name,
            edition: String::new(),
            within: None,
            is_extra: false,
        }]
    }

    fn images_unit(name: &str, dir: &Dir) -> Option<Unit> {
        let first = dir.files.first()?;
        Some(Unit {
            name: name.to_string(),
            path: dir.at.clone(),
            cover: join(&dir.at, first),
            parts: vec![Part {
                path: dir.at.clone(),
                title: name.to_string(),
                pages: dir.files.len(),
            }],
            edition: String::new(),
            within: None,
            is_extra: false,
        })
    }

    fn is_leaf(dir: &Dir) -> bool {
        !dir.files.is_empty()
            && dir.subdirs.is_empty()
            && dir.archives.is_empty()
            && dir.pdfs.is_empty()
    }

    fn holds_volumes(name: &str, dir: &Dir) -> bool {
        // `上巻` and `後編` are parts of the volume they lie in.
        let is_volume = |c: Counter| c.kind == Kind::Volume && !c.is_half();
        // So are chapters that say once more which one that is.
        let is_around = |nth: f64| counter(name).is_some_and(|c| c.from == nth);
        dir.names().any(|n| counter(n).is_some_and(is_volume))
            && !volume_around(dir.names().map(String::as_str)).is_some_and(is_around)
    }

    /// One file or folder of pages after the other, no more folders below.
    fn is_flat(dir: &Dir) -> bool {
        dir.subdirs.iter().all(|(_, d)| Self::is_leaf(d))
            && dir.subdirs.len() + dir.archives.len() + dir.pdfs.len() > 0
    }

    /// A counted folder whose children are all plain chapter folders reads as
    /// one volume with chapters inside.
    fn volume_of_chapters(name: &str, dir: &Dir) -> Option<Unit> {
        counter(name).filter(|c| c.kind == Kind::Volume && !c.pack)?;
        // `第1巻/scan` has one part.
        let is_wrapped = Self::is_leaf(dir) && dir.at != dir.path;
        if (dir.subdirs.is_empty() && !is_wrapped)
            || !dir.archives.is_empty()
            || !dir.pdfs.is_empty()
            || !dir.subdirs.iter().all(|(_, d)| Self::is_leaf(d))
            || Self::holds_volumes(name, dir)
        {
            return None;
        }
        let mut parts = Vec::new();
        let mut cover = None;
        if let Some(own) = Self::images_unit(name, dir) {
            cover = Some(own.cover);
            parts.extend(own.parts);
        }
        for (child, d) in as_read(dir.subdirs.iter(), |(name, _)| name) {
            let unit = Self::images_unit(&composed(child), d)?;
            cover.get_or_insert(unit.cover);
            parts.extend(unit.parts);
        }
        Some(Unit {
            name: name.to_string(),
            path: dir.path.clone(),
            parts,
            cover: cover?,
            edition: String::new(),
            within: None,
            is_extra: false,
        })
    }

    /// `潮風/第1巻/潮風 第1巻.zip`: a folder around the one volume it names, and what
    /// goes with it. `title` is that of the folder it lies in, `has_next` tells whether
    /// there is another of a title in it.
    fn is_sleeve(
        name: &str,
        dir: &Dir,
        title: &str,
        has_next: impl Fn(&str, &Counter) -> bool,
    ) -> bool {
        let Some(a) = volume_counter(name).filter(|a| !a.pack) else {
            return false;
        };
        let of = |c: &Counter| key(&split_author(&c.prefix).0);
        let prefix = of(&a);
        // `作者/3冊の本/3冊の本.zip` is called that, and so is `作者/潮風2/潮風2.zip`,
        // unless there is a third.
        if prefix.is_empty() && a.goes_on()
            || !prefix.is_empty() && prefix != title && !has_next(&prefix, &a)
        {
            return false;
        }
        let is_part = |c: &Counter| c.count.ends_with('部');
        let is_it = |c: &Counter| {
            (a.from, a.to) == (c.from, c.to)
                && (a.kind == c.kind || [a.kind, c.kind].contains(&Kind::Bare))
                && is_part(&a) == is_part(c)
                && a.is_half() == c.is_half()
        };
        // Its pages may lie in the folder as they are.
        let (mut has_it, mut says_title) = (!dir.files.is_empty(), false);
        let is_companion = goes_with(dir, &a, title);
        for name in dir.names() {
            match volume_counter(name) {
                c if is_companion(name, c.as_ref()) => {}
                Some(c) if is_it(&c) => {
                    has_it = true;
                    says_title |= !title.is_empty() && of(&c) == title;
                }
                _ => return false,
            }
        }
        // `作者/86/86.zip` and `作者/第七夜/第七夜.zip`, too.
        let is_sure = a.kind != Kind::Bare && !a.count.ends_with(|u| WORD_UNITS.contains(u))
            // `07-GHOST` is a title.
            || a.tagged && a.label == a.count
            || !prefix.is_empty()
            || says_title
            || has_next("", &a);
        has_it && is_sure && dir.subdirs.iter().all(|(_, d)| Self::is_leaf(d))
    }

    /// Everything in `dir` that may be a volume of the folder called `name`.
    fn gather(&mut self, name: &str, dir: &Dir, edition: &str, found: &mut Found) {
        let title = key(&split_title(name).0);
        // `潮風/全12巻`, `潮風/潮風 第1-3巻`: a box around some of the volumes.
        let is_box = |other: &str| {
            counter(other).is_some_and(|c| {
                let of = key(&split_author(&c.prefix).0);
                c.pack && !name.is_empty() && (of.is_empty() || of == title || of == key(name))
            })
        };
        let counts = LazyCell::new(|| {
            let mut counts: HashMap<String, Vec<Counter>> = HashMap::new();
            for c in dir.names().filter_map(|n| volume_counter(n)) {
                let of = key(&split_author(&c.prefix).0);
                let of = if of == title { String::new() } else { of };
                if !of.is_empty() || !c.goes_on() {
                    counts.entry(of).or_default().push(c);
                }
            }
            counts
        });
        // What has no number, but is no folder of others either.
        let singles = LazyCell::new(|| -> HashSet<String> {
            let dirs = dir.subdirs.iter().filter(|(_, d)| Self::is_leaf(d));
            let all = dirs.map(|(n, _)| *n).chain(dir.archives).chain(dir.pdfs);
            let title = |n: &String| key(&split_author(strip_archive_suffix(n)).0);
            all.map(title).collect()
        });
        let has_next = |of: &str, c: &Counter| {
            let all = counts.get(of).map_or(&[][..], |all| all);
            let is_other = |o: &&Counter| o.from != c.from && o.is_half() == c.is_half();
            let mut others = all.iter().filter(is_other);
            // `86` has nothing to do with `1984`, but `5` may have with `1`.
            let is_near = |o: &Counter| (o.from - c.from).abs() < (2 * all.len()).max(10) as f64;
            if of.is_empty() {
                // `20` goes with `01`, `02`.
                let in_order = all.iter().filter(|o| o.tagged && o.label == o.count);
                let is_row = in_order.count() > 1;
                return others.any(|o| is_row || is_near(o));
            }
            // `潮風2` goes with `潮風` and with `潮風 第3巻`, unless there is a `潮風 第2巻`.
            let is_free = all.iter().all(|o| o.from != c.from || o.kind == c.kind);
            c.from == 2.0 && singles.contains(of)
                || others.any(|o| o.kind == c.kind || is_free && is_near(o))
        };
        let from = found.units.len();
        for file in dir.archives.iter().chain(dir.pdfs) {
            let p = join(&dir.at, file);
            let units = self.archive_units(file, &p);
            if units.len() > 1 && !is_box(file) {
                let name = composed(strip_archive_suffix(file));
                self.form(&name, &dir.path, &p, units.into(), 1);
            } else {
                found.units.extend(units);
            }
        }
        for (child, d) in &dir.subdirs {
            let child = composed(child);
            let is_edition = |words: &String| {
                let sibling = |n: &String| {
                    let of = |c: Counter| [String::new(), title.clone()].contains(&key(&c.prefix));
                    counter(n).is_some_and(of) || only_files(&composed(n)).is_some()
                };
                let dirs = dir
                    .subdirs
                    .iter()
                    .map(|(n, _)| *n)
                    .filter(|n| composed(n) != child);
                let mut others = dirs.chain(dir.archives).chain(dir.pdfs).peekable();
                words.is_empty() || others.peek().is_none() || others.any(sibling)
            };
            if let Some(words) = only_files(&child)
                .filter(|_| !name.is_empty() || !Self::is_leaf(d))
                .filter(|words| words.is_empty() || !name.is_empty())
                .filter(is_edition)
            {
                let words = tidy(&format!("{edition} {words}"));
                if let Some(mut own) = Self::images_unit(name, d) {
                    own.edition = words.clone();
                    if found.own.is_none() && !name.is_empty() {
                        found.own = Some(own);
                    } else {
                        found.units.push(own);
                    }
                }
                self.gather(name, d, &words, found);
                continue;
            }
            if let Some(volume) = Self::volume_of_chapters(&child, d) {
                found.units.push(volume);
                continue;
            }
            // `潮風/完全版` is not called `完全版`.
            let is_version =
                !name.is_empty() && child.ends_with('版') && child.chars().count() <= 5;
            let in_full = || format!("{} {child}", split_title(name).0);
            if Self::is_leaf(d) {
                // Nobody makes a folder like that for a chapter without a number.
                found.is_shelf |= d.at != d.path;
                let is_all = is_version && dir.lone().is_some();
                let name = if is_all { in_full() } else { child.clone() };
                found.units.extend(Self::images_unit(&name, d));
            } else if is_box(&child) {
                found.units.extend(Self::images_unit(&child, d));
                self.gather(name, d, edition, found);
            } else if Self::is_sleeve(&child, d, &title, has_next) {
                found.units.extend(Self::images_unit(&child, d));
                let from = found.units.len();
                self.gather(name, d, edition, found);
                let c = volume_counter(&child).expect("a sleeve counts");
                let mut inside = found.units.split_off(from);
                let is_companion = goes_with(d, &c, &title);
                let is_companion = |u: &Unit, own: Option<&Counter>| {
                    own.is_none() || is_companion(base(&u.name), own)
                };
                // `潮風 第1巻/01` says less than the folder does, but in `潮風 新装版` that
                // is enough, unless there is a `坂 第1巻` too.
                let titles = counts.keys().filter(|of| !of.is_empty() && !says_extra(of));
                let of_many = titles.count() > 1;
                let is_told = || {
                    // `潮風 (2019) 第1巻`
                    let of = split_title(&c.prefix).0;
                    let mut words = of.split(|c| BRACKETS.contains(c));
                    let of = words.find(|s| !s.trim().is_empty()).unwrap_or(&of);
                    key(name).contains(&plain_title(of).key)
                };
                let says_more = !c.prefix.is_empty() && (of_many || !is_told());
                let mut of = None;
                let mut extras = vec![false; inside.len()];
                for (u, is_extra) in inside.iter_mut().zip(&mut extras) {
                    let own = volume_counter(base(&u.name));
                    *is_extra = is_companion(u, own.as_ref());
                    let Some(own) = own.filter(|_| !*is_extra) else {
                        continue;
                    };
                    let of = of.get_or_insert(own.prefix.clone());
                    if own.prefix.is_empty() && says_more {
                        of.clone_from(&c.prefix);
                        u.within = Some(Counter {
                            prefix: c.prefix.clone(),
                            ..own
                        });
                    }
                }
                // `第2巻/おまけ` goes with the second of what that is.
                let c = Counter {
                    prefix: of.unwrap_or(c.prefix.clone()),
                    ..c.clone()
                };
                let inside = inside.into_iter().zip(extras);
                found
                    .units
                    .extend(inside.map(|(u, is_extra)| match is_extra {
                        true => Unit {
                            is_extra,
                            ..u.within(&child, &c)
                        },
                        false => u,
                    }));
            } else {
                let holds_volumes = Self::holds_volumes(&child, d);
                // `ダンガンV3/第1話`, `V6/V6 第1話`: that is what it is called.
                let is_title = |c: &Counter| {
                    let of = key(&split_author(&c.prefix).0);
                    let of = if of == title { "" } else { &*of };
                    let says_so =
                        |n: &String| counter(n).is_some_and(|c| key(&c.prefix) == key(&child));
                    let is_alone = || !of.is_empty() || name.is_empty() || d.names().any(says_so);
                    // `ダンガンV3 01` is the first of them. And the title of
                    // `ダンガンV3/T01 001` would be gone.
                    let is_whole = c.label == c.count;
                    let says_another = |n: &String| {
                        counter(n).is_some_and(|c| !c.prefix.is_empty()) && !says_so(n)
                    };
                    c.is_model()
                        && is_whole
                        && !has_next(of, c)
                        && is_alone()
                        && !d.names().any(says_another)
                };
                let volume = volume_counter(&child);
                let volume = volume.filter(|c| c.kind == Kind::Volume && !is_title(c));
                match volume.filter(|c| holds_volumes || (!c.pack && Self::is_flat(d))) {
                    // `第一部/第1巻`: the numbers start over in every part. And
                    // `第1巻/上巻.zip` is a piece of the first volume.
                    Some(c) if !holds_volumes || c.count.ends_with('部') => {
                        let mut part = Found::default();
                        found.units.extend(Self::images_unit(&child, d));
                        self.gather(&child, d, edition, &mut part);
                        found.units.extend(part.own);
                        for mut u in part.units {
                            // `潮風 1巻 第1話` says so itself.
                            let own = counter(base(&u.name));
                            let own = own.map(|o| o.volume_in_title().unwrap_or(o));
                            let says_so = |o: &Counter| {
                                let is_part = o.is_half() || c.count.ends_with('部');
                                // `ダンガンV3 03/03` is not the third of `ダンガン`.
                                let is_title = c.is_model() && c.label != c.count;
                                !is_part && !is_title && o.kind == c.kind && o.from == c.from
                            };
                            match own.filter(says_so) {
                                Some(own) => u.within = Some(own),
                                None => u = u.within(&child, &c),
                            }
                            found.units.push(u);
                        }
                        continue;
                    }
                    // `潮風 12巻/第1巻`: that is how many there are.
                    Some(c) if !c.pack && !c.prefix.is_empty() => {
                        self.visit(&c.prefix, &dir.path, d);
                    }
                    _ if is_version => self.visit(&in_full(), &dir.path, d),
                    _ => self.visit(&child, &dir.path, d),
                }
                found.is_shelf = true;
            }
        }
        if !edition.is_empty() {
            for u in &mut found.units[from..] {
                if u.edition.is_empty() {
                    u.edition = edition.to_string();
                }
            }
        }
    }

    fn visit(&mut self, name: &str, folder: &str, dir: &Dir) {
        let path = &dir.path;
        let mut found = Found {
            own: (!path.is_empty())
                .then(|| Self::images_unit(name, dir))
                .flatten(),
            ..Found::default()
        };
        self.gather(name, dir, "", &mut found);
        found
            .units
            .sort_by(|a, b| bookq_core::natural_cmp(&a.name, &b.name));
        let depth = if path.is_empty() {
            0
        } else {
            path.matches('/').count() + 1
        };
        self.form(name, folder, path, found, depth);
    }

    /// Turn what was found at `path`, in `folder`, into works.
    fn form(&mut self, name: &str, folder: &str, path: &str, found: Found, depth: usize) {
        let (title, author) = split_title(name);
        let title_key = key(&title);
        let plain_key = plain_title(&title).key;
        let Found {
            units,
            own,
            is_shelf,
        } = found;
        let count = |u: &Unit| u.within.clone().or_else(|| counter(base(&u.name)));
        let mut counted: Vec<Option<Counter>> = units.iter().map(count).collect();
        let own_keys = [&*title_key, &*plain_key];
        let own_keys = if depth > 0 { &own_keys[..] } else { &[] };
        titles_that_count(&units, &mut counted, depth > 0);
        titles_with_a_volume(&mut counted, own_keys, &title);
        titles_with_a_number(&units, &mut counted, own_keys);
        last_of_all(&units, &mut counted, own_keys);
        in_a_row(&units, &mut counted);
        // What the count is of; empty for this folder's own work.
        let group_key = |c: &Counter| {
            let k = key(&split_author(&c.prefix).0);
            if depth == 0 {
                return k;
            }
            let copy = || {
                let p = plain_title(&c.prefix);
                !p.words.is_empty() && (p.key.is_empty() || p.key == plain_key)
            };
            if k.is_empty() || k == title_key || k == key(name) || k == plain_key || copy() {
                String::new()
            } else {
                k
            }
        };
        let is_main = |c: &Option<Counter>| {
            c.as_ref()
                .is_some_and(|c| depth > 0 && group_key(c).is_empty())
        };

        let mut sizes: Vec<usize> = units.iter().map(Unit::pages).filter(|&n| n > 0).collect();
        sizes.sort_unstable();
        let are_books = sizes.get(sizes.len() / 2).is_some_and(|&n| n >= BOOK_PAGES);
        // Named but uncounted siblings two folders down (`作者/作品/灯りの坂`)
        // are chapters; one folder down (`作者/短編A`) they are works. The web
        // reader draws the same line (SIBLING_AUTOLOAD_MIN_DEPTH). Whole books
        // are no chapters, and neither is what lies next to other works.
        let titled_chapters = depth >= 2
            && units.len() > 1
            && counted.iter().all(Option::is_none)
            && !is_shelf
            && !are_books;

        let mains: Vec<&Counter> = counted.iter().filter(|c| is_main(c)).flatten().collect();
        // `7 つの坂` begins with a number like `07 灯りの坂` does, and `100回目の
        // 告白` with a count like `第100回`. Unless the title says so, it takes
        // company to tell that they count.
        let most = mains.len() * 2 > units.len();
        let says_so = |c: &&Counter| {
            let is_word = c.count.ends_with(|u| WORD_UNITS.contains(u))
                || !c.count.starts_with('第')
                    && c.label[c.count.len()..].starts_with(char::is_alphanumeric);
            !c.prefix.is_empty() || (c.kind != Kind::Bare && (!is_word || mains.len() > 1 || most))
        };
        let certain = mains.iter().any(says_so);
        let is_only_number = |c: &&&Counter| c.label == c.count;
        let numbers = mains.iter().filter(is_only_number).count();
        let all_bare = numbers == mains.len();
        let half = mains.len() * 2 >= units.len();
        // `03 灯りの坂`: nobody writes a title like that.
        let tagged = mains.iter().any(|c| c.tagged);
        let (low, high) = mains
            .iter()
            .fold((f64::MAX, 0f64), |(l, h), c| (l.min(c.from), h.max(c.to)));
        let close = mains.len() > 1 && high - low < 2.0 * mains.len() as f64;
        let is_work = !mains.is_empty()
            && (certain
                || numbers > 1 && close
                || half && (tagged || all_bare)
                || most && (!are_books || close));

        if titled_chapters || is_work {
            let mut mine: Vec<Book> = Vec::new();
            let mut others: Vec<(Unit, Option<Counter>)> = Vec::new();
            for (u, c) in units.into_iter().zip(counted) {
                if titled_chapters {
                    mine.push(u.book(u.title(), Kind::Chapter));
                } else if is_main(&c) {
                    let c = c.expect("is_main");
                    let words = plain_title(&c.prefix).words;
                    let mut b = u.counted(c);
                    b.place.titled = true;
                    if b.place.edition.is_empty() {
                        b.place.edition = words;
                    }
                    mine.push(b);
                } else {
                    others.push((u, c));
                }
            }
            if let Some(own) = own {
                let mut b = own.book(title.clone(), Kind::Extra);
                b.place.own = true;
                mine.push(b);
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
            mine.extend(extras.iter().map(|(u, _)| u.book(u.title(), Kind::Extra)));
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
        let id = |title: &str, author: Option<String>| {
            format!("{}\0{}", key(title), key(&author.unwrap_or_default()))
        };
        // `潮風 - 春野` comes before `潮風（2） - 春野`: the same name but for
        // the number.
        let mut unnumbered: HashMap<String, (String, String)> = HashMap::new();
        for c in units.iter().filter_map(|(_, c)| c.as_ref()) {
            let (title, by) = split_author(&c.prefix);
            let rest = c.label.get(c.count.len()..).unwrap_or("");
            if !key(&title).is_empty() {
                let whole = id(&format!("{title}{rest}"), by.clone());
                unnumbered.insert(whole, (id(&title, by), rest.to_string()));
            }
        }
        let mut order: Vec<(String, Vec<(Unit, Option<Counter>)>)> = Vec::new();
        let mut noise: HashMap<String, String> = HashMap::new();
        for (u, c) in units {
            let k = match &c {
                Some(c) if !key(&c.prefix).is_empty() => {
                    let (title, by) = split_author(&c.prefix);
                    id(&title, by)
                }
                _ => {
                    let (title, by) = split_author(&u.title());
                    match unnumbered.get(&id(&title, by)) {
                        Some((k, rest)) if c.is_none() => {
                            noise.insert(k.clone(), rest.clone());
                            k.clone()
                        }
                        _ => format!("\0{}", u.path),
                    }
                }
            };
            match order.iter_mut().find(|(have, _)| *have == k) {
                Some((_, g)) => g.push((u, c)),
                None => order.push((k, vec![(u, c)])),
            }
        }
        for (k, group) in order {
            let prefix = |(_, c): &(Unit, Option<Counter>)| {
                c.as_ref()
                    .map(|c| c.prefix.clone())
                    .filter(|p| !p.is_empty())
            };
            let named = group.iter().find_map(prefix);
            let (title, mut by) = split_author(&named.unwrap_or_else(|| group[0].0.title()));
            let rest = noise.get(&k).filter(|r| !key(r).is_empty());
            if let Some(r) =
                rest.filter(|r| r.trim_start().starts_with(|c| DASHES.contains(fold(c))))
            {
                by.get_or_insert(tidy(r));
            }
            let by = by.or_else(|| author.clone());
            // Another author may have a work of that title here.
            let id = match &by {
                _ if group.len() == 1 => group[0].0.path.clone(),
                Some(by) => format!("{path}//{title}//{by}"),
                None => format!("{path}//{title}"),
            };
            self.out.push(Work {
                id,
                author: by,
                folder: path.to_string(),
                books: group
                    .into_iter()
                    .map(|(u, c)| match c {
                        Some(c) if !c.prefix.is_empty() => u.counted(c),
                        _ => u.book(title.clone(), Kind::Extra),
                    })
                    .collect(),
                title,
            });
        }
    }
}

/// `ルート 66-1`, `ルート 66-2`: where there is no other number before the dash, that
/// one belongs to the title. `own`: what the folder they lie in is called.
fn titles_with_a_number(units: &[Unit], counted: &mut [Option<Counter>], own: &[&str]) {
    // Few libraries have any.
    if !(counted.iter().flatten()).any(|c| c.kind == Kind::Bare && c.from >= 10.0 && c.is_piece()) {
        return;
    }
    let mut alike: HashMap<String, Vec<usize>> = HashMap::new();
    for (i, c) in counted.iter().enumerate() {
        if let Some(c) = c.as_ref().filter(|c| !c.prefix.is_empty()) {
            let title = key(&split_author(&c.prefix).0);
            alike.entry(title).or_default().push(i);
        }
    }
    for (title, all) in alike.into_iter().filter(|(_, all)| all.len() > 1) {
        let of = |i: usize| counted[i].as_ref().expect("counted");
        let first = of(all[0]).from;
        // `潮風 (完結)/潮風 12-1` is a part of the twelfth, but not `ルート 66/ルート 66-1`.
        let says_so = |own: &&str| {
            let rest = own.strip_prefix(&*title);
            rest.is_some_and(|rest| !rest.starts_with(&first.to_string()))
        };
        if own.iter().any(says_so) {
            continue;
        }
        // `潮風 11-15` alone may be five of them.
        let has_part = all.iter().any(|&i| of(i).is_piece());
        let is_same = |&i: &usize| of(i).kind == Kind::Bare && of(i).from == first;
        if first < 10.0 || !has_part || !all.iter().all(is_same) {
            continue;
        }
        let after_dash = |&i: &usize| {
            let name = composed(base(&units[i].name));
            Some((i, Scan::of(strip_archive_suffix(&name)).after_dash()?))
        };
        if let Some(parts) = all.iter().map(after_dash).collect::<Option<Vec<_>>>() {
            parts.into_iter().for_each(|(i, c)| counted[i] = Some(c));
        }
    }
}

/// `潮風 v1 第1話`, `潮風 v2 第2話`: the volume they are in comes first. `ダンガンV3 第1話`
/// is called that where there is no other, and `潮風 2部 第1話` starts over next to
/// `潮風 第1話`. `own`: what the folder they lie in is called, which is `title`.
fn titles_with_a_volume(counted: &mut [Option<Counter>], own: &[&str], title: &str) {
    let of = |c: &Counter| match key(&split_author(&c.prefix).0) {
        title if own.contains(&&*title) => String::new(),
        title => title,
    };
    let mut volumes: HashMap<String, HashSet<u64>> = HashMap::new();
    let mut chapters: HashSet<String> = HashSet::new();
    let mut found = Vec::new();
    for (i, c) in counted.iter().enumerate() {
        let Some(c) = c else {
            continue;
        };
        let inside = c.volume_in_title();
        if let Some(v) = inside.as_ref().or((c.kind == Kind::Volume).then_some(c)) {
            volumes.entry(of(v)).or_default().insert(v.from.to_bits());
        } else if c.kind == Kind::Chapter {
            chapters.insert(of(c));
        }
        found.extend(inside.map(|v| (i, v)));
    }
    for (i, v) in found {
        let of = of(&v);
        let is_part = v.count.ends_with('部');
        let is_volume = match is_part {
            true => !chapters.contains(&of),
            false => !v.is_model() || volumes[&of].len() > 1,
        };
        // `V6 第1話`, `V8 第1話` on a shelf of their own.
        if of.is_empty() && own.is_empty() {
            continue;
        }
        if is_volume {
            counted[i] = Some(v);
        } else if is_part && v.prefix.is_empty() {
            // `潮風/2部 第1話`
            let c = counted[i].as_mut().expect("counted");
            c.prefix = format!("{title} {}", c.prefix);
        }
    }
}

/// `潮風 10巻 完結` next to the ninth is the tenth, unless it has the pages of many.
/// Where there is no ninth the pages have to tell. `own`: what the folder they lie in is
/// called.
fn last_of_all(units: &[Unit], counted: &mut [Option<Counter>], own: &[&str]) {
    let is_last = |c: &Counter| c.pack && c.count.ends_with("完結") && !c.count.starts_with('全');
    if !counted.iter().flatten().any(is_last) {
        return;
    }
    let of = |c: &Counter| match key(&split_author(&c.prefix).0) {
        title if own.contains(&&*title) => (String::new(), c.kind.as_str()),
        title => (title, c.kind.as_str()),
    };
    let mut single: HashMap<_, Vec<(i64, usize)>> = HashMap::new();
    for (u, c) in units.iter().zip(counted.iter()) {
        if let Some(c) = c.as_ref().filter(|c| !c.pack) {
            let volumes = single.entry(of(c)).or_default();
            volumes.push((c.from as i64, u.pages()));
        }
    }
    for (u, c) in units.iter().zip(counted) {
        let Some(c) = c.as_mut().filter(|c| is_last(c)) else {
            continue;
        };
        let others = single.get(&of(c)).map_or(&[][..], |all| all);
        let has_ninth = others.iter().any(|&(nth, _)| nth == c.to as i64 - 1);
        let most = others.iter().map(|&(_, n)| n).max().unwrap_or(0);
        if if most > 0 {
            u.pages() < 2 * most
        } else {
            has_ninth
        } {
            (c.from, c.pack) = (c.to, false);
        }
    }
}

/// `潮風 10 雨宿り` may be called that. Next to a ninth or an eleventh `潮風` it
/// is the tenth.
fn in_a_row(units: &[Unit], counted: &mut [Option<Counter>]) {
    let of = |c: &Counter| key(&split_author(&c.prefix).0);
    let mut perhaps: HashMap<String, Vec<(usize, Counter)>> = HashMap::new();
    for (i, u) in units
        .iter()
        .enumerate()
        .filter(|(i, _)| counted[*i].is_none())
    {
        if let Some(c) = perhaps_counter(base(&u.name)) {
            perhaps.entry(of(&c)).or_default().push((i, c));
        }
    }
    let mut taken: HashMap<String, HashSet<i64>> = HashMap::new();
    let sure = counted.iter().flatten();
    for c in sure.chain(perhaps.values().flatten().map(|(_, c)| c)) {
        taken.entry(of(c)).or_default().insert(c.from as i64);
    }
    for (title, some) in perhaps {
        for (i, c) in some {
            let n = c.from as i64;
            if [n - 1, n + 1].iter().any(|n| taken[&title].contains(n)) {
                counted[i] = Some(c);
            }
        }
    }
}

/// `48幕の秘密 2` may be the second of `48幕の秘密` or a part of the 48th act. It is
/// the second where there is a third, unless there is a 47th or 49th act too.
/// `is_work`: the folder they lie in has a name of its own.
fn titles_that_count(units: &[Unit], counted: &mut [Option<Counter>], is_work: bool) {
    let openings: Vec<Option<Opening>> = units
        .iter()
        .map(|u| Opening::of(strip_archive_suffix(base(&u.name)), 0))
        .collect();
    let mut taken: HashSet<(char, i64)> = HashSet::new();
    let mut alike: HashMap<String, HashSet<&str>> = HashMap::new();
    for o in openings.iter().flatten() {
        taken.insert((o.unit, o.nth as i64));
        if let Some(c) = &o.after {
            alike.entry(key(&c.prefix)).or_default().insert(&c.count);
        }
    }
    // `第1-2話` begins with no single one.
    for c in counted.iter().flatten().filter(|c| c.pack) {
        if let Some(unit) = c.count.chars().last() {
            taken.extend([(unit, c.from as i64), (unit, c.to as i64)]);
        }
    }
    // The first volume often has no number.
    for u in units {
        if let Some(counts) = alike.get_mut(&key(&u.title())) {
            counts.insert("");
        }
    }
    for ((o, counted), u) in openings.iter().zip(counted).zip(units) {
        let Some(o) = o.as_ref().filter(|_| u.within.is_none()) else {
            continue;
        };
        let n = o.nth as i64;
        let in_a_row = [n - 1, n + 1].iter().any(|&n| taken.contains(&(o.unit, n)));
        let has_company = |c: &Counter| alike[&key(&c.prefix)].len() > 1;
        if in_a_row {
            continue;
        }
        // `第3話の風` is the third next to a first or a fifth, and `潮風/第1話の坂`
        // may be all there is so far.
        let others = || taken.iter().any(|&(unit, m)| unit == o.unit && m != n);
        let is_chapter = || others() || is_work && units.len() == 1 && o.after.is_none();
        if o.is_title && !is_chapter() || n > 1 && o.after.as_ref().is_some_and(has_company) {
            counted.clone_from(&o.after);
        } else if o.after.is_none()
            && (o.is_signed && WORD_UNITS.contains(o.unit) || o.is_word && n > 1 && !others())
        {
            // `[作者] 2001夜物語` is a title: there is no other to count for.
            *counted = None;
        }
    }
}

impl From<Vec<Unit>> for Found {
    fn from(units: Vec<Unit>) -> Self {
        Found {
            units,
            ..Found::default()
        }
    }
}

// ── one work of many parts ───────────────────────────────────────────────────

/// Works of the same title in the same folder become one: volumes that were
/// filed in different ways, spelled in different ways, or `作品_alt` next to
/// `作品`.
fn united(works: Vec<Work>) -> Vec<Work> {
    let mut out: Vec<Work> = Vec::new();
    let mut at: HashMap<(String, String), Vec<usize>> = HashMap::new();
    let fits = |a: &Work, b: &Work| match (&a.author, &b.author) {
        (Some(a), Some(b)) => key(a) == key(b),
        _ => true,
    };
    for w in works {
        let same = at.entry((composed(&w.folder), key(&w.title))).or_default();
        match same.iter().find(|&&i| fits(&out[i], &w)) {
            Some(&i) => {
                out[i].author = out[i].author.take().or(w.author);
                out[i].books.extend(w.books);
            }
            None => {
                same.push(out.len());
                out.push(w);
            }
        }
    }
    let names: Vec<Plain> = out.iter().map(|w| plain_title(&w.title)).collect();
    let mut plainly: HashMap<(String, &str), Vec<usize>> = HashMap::new();
    for (j, q) in names.iter().enumerate().filter(|(_, q)| q.words.is_empty()) {
        let at = (composed(&out[j].folder), q.key.as_str());
        plainly.entry(at).or_default().push(j);
    }
    for (i, p) in names.iter().enumerate() {
        if p.words.is_empty() || p.key.is_empty() {
            continue;
        }
        let of = plainly
            .get(&(composed(&out[i].folder), p.key.as_str()))
            .and_then(|all| all.iter().find(|&&j| fits(&out[i], &out[j])).copied());
        if let Some(j) = of {
            let mut books = std::mem::take(&mut out[i].books);
            for b in &mut books {
                b.place.edition = tidy(&format!("{} {}", p.words, b.place.edition));
            }
            out[j].books.append(&mut books);
        }
    }
    out.retain(|w| !w.books.is_empty());
    out
}

/// Which volume of a part it is: the second for `第一部 v02`.
fn in_part(b: &Book) -> Option<f64> {
    let rest = b.rest().trim_start_matches(|c: char| !c.is_alphanumeric());
    let digits: String = rest.chars().map(fold).collect();
    let digits = digits.strip_prefix('v')?.trim_start_matches([' ', '.']);
    let end = digits.find(|c: char| !c.is_ascii_digit() && c != '.');
    let digits = &digits[..end.unwrap_or(digits.len())];
    let nth = digits.trim_end_matches('.').parse().ok()?;
    b.place.count.ends_with(['部', '章']).then_some(nth)
}

/// What the label says besides the number, for telling copies apart.
fn tail(b: &Book) -> Plain {
    if b.place.count.is_empty() {
        return plain_title(&b.label);
    }
    let rest = b.rest();
    let mut p = plain(rest);
    let digits = |s: &str| !s.is_empty() && s.chars().all(|c| c.is_ascii_digit());
    // `第1巻 copy 2`
    if digits(&p.key) && !p.words.is_empty() {
        p.key.clear();
        p.rank = -1;
    }
    if p.key.strip_prefix('v').is_some_and(digits) {
        if let Some(nth) = in_part(b) {
            // A volume, most often. [`settle`] knows the others.
            p.key = format!("v{nth}");
        } else {
            // `03v2`
            p.key.clear();
            p.rank = p.rank.max(1);
        }
    }
    // `第5巻 特装版`: the fifth in another coat.
    let bare = rest.replace(|c| BRACKETS.contains(c), " ");
    let bare = bare.trim();
    let (before, last) = bare.rsplit_once(char::is_whitespace).unwrap_or(("", bare));
    if p.key.ends_with('版') && last.ends_with('版') {
        p = plain(before);
        p.words = tidy(&format!("{} {}", p.words, tidy(last)));
    }
    p
}

/// What there is of a volume besides the volume.
const EXTRAS: &[&str] = &[
    "おまけ",
    "オマケ",
    "番外",
    "特典",
    "外伝",
    "付録",
    "小冊子",
    "ペーパー",
    "描き下ろし",
    "書き下ろし",
    "設定",
    "extra",
    "omake",
    "bonus",
    "special",
];

/// What may lie next to the pages of a volume and be no volume.
const LEAVES: &[&str] = &["カバー", "表紙", "cover", "口絵", "イラスト"];

/// `001 番外地`, `c002 A Special Day`: the number of the chapter that is called so, but
/// none in `10周年記念特典`.
fn chapter_number(name: &str) -> Option<f64> {
    let name = name.to_lowercase();
    let name = name.trim_start_matches(|c: char| !c.is_alphanumeric());
    let marks = ["chapter", "ch", "c", "episode", "ep", "第"];
    let after = marks.iter().find_map(|m| name.strip_prefix(m));
    let is_glued = |c: char| !c.is_alphanumeric();
    let marked = after.map(|s| s.trim_start_matches(is_glued));
    let marked = marked.filter(|s| s.starts_with(char::is_numeric));
    let digits: String = marked.unwrap_or(name).chars().map(fold).collect();
    let end = digits
        .find(|c: char| !c.is_ascii_digit())
        .unwrap_or(digits.len());
    let (number, rest) = digits.split_at(end);
    let is_word = rest.starts_with(char::is_alphanumeric);
    let is_one = marked.is_some() || number.starts_with('0') || !is_word;
    number.parse().ok().filter(|_| is_one)
}

/// Does `rest` of a label say that it is an extra? `第1話 特別な夜` is a chapter, and
/// `上 特典付き` a half.
fn is_named_extra(rest: &str) -> bool {
    let rest = rest.to_lowercase();
    let at = EXTRAS.iter().filter_map(|w| rest.find(w)).min();
    let is_glued = |c: char| BRACKETS.contains(c) || c.is_whitespace();
    let is_none = |s: &str| counter(s.trim_end_matches(is_glued)).is_none();
    at.is_some_and(|at| !rest[..at].contains(char::is_numeric) && is_none(&rest[..at]))
}

/// `おまけ`, `カバー裏`, `10周年記念特典`: what may lie next to a volume.
fn says_extra(name: &str) -> bool {
    let name = name.to_lowercase();
    EXTRAS.iter().chain(LEAVES).any(|w| name.contains(w))
}

/// `name` without `title`, which is a key, at the beginning.
fn after_title<'a>(name: &'a str, title: &str) -> &'a str {
    if title.is_empty() || !key(name).starts_with(title) {
        return name;
    }
    let mut ends = name.char_indices().map(|(i, c)| i + c.len_utf8());
    let end = ends.find(|&end| key(&name[..end]) == title);
    end.map_or(name, |end| &name[end..])
}

/// Which of the names in `dir`, a folder that `volume` counts in one called `title`, are
/// of what goes with that volume: `おまけ`, `おまけ2`, `カバー裏`.
fn goes_with<'a>(
    dir: &Dir<'_>,
    volume: &'a Counter,
    title: &'a str,
) -> impl Fn(&str, Option<&Counter>) -> bool + 'a {
    let is_companion = move |name: &str, c: Option<&Counter>| match c {
        Some(c) => {
            let of = key(&c.prefix);
            of != title && of != key(&volume.prefix) && says_extra(&of)
        }
        // `潮風 1 おまけ` goes with the first, but `c002 A Special Day` is a chapter.
        None => {
            let is_chapter = || {
                let own = after_title(name, title);
                let own = after_title(own, &key(&volume.prefix));
                chapter_number(own).is_some_and(|n| n != volume.from)
            };
            says_extra(name) && !is_chapter()
        }
    };
    // `潮風/第1巻/外伝 第1巻` is all there is.
    let is_volume = |name: &String| counter(name).is_some_and(|c| !is_companion(name, Some(&c)));
    let has_volume = !dir.files.is_empty() || dir.names().any(is_volume);
    move |name, c| (has_volume || c.is_none()) && is_companion(name, c)
}

/// Put the books of a work in reading order, each volume once. Whoever leaves
/// some of them out has the rest settled again: a copy may have to be read now.
pub fn settle(w: &mut Work) {
    let mut had_others = false;
    for b in &mut w.books {
        if let Some((label, kind)) = b.place.found.take() {
            (b.label, b.kind, b.of) = (label, kind, None);
            had_others = true;
        }
    }
    // One book that ends in a number is called that: `区画13`.
    if let [b] = &mut w.books[..] {
        let is_name = b.place.name != b.label && !had_others;
        if b.kind == Kind::Bare && !b.place.titled && !b.place.tagged && is_name {
            w.title = split_author(&b.place.name).0;
            b.label = w.title.clone();
        }
        return;
    }
    let title = plain_title(&w.title).key;
    // The first volume was the only one when it got its name.
    let covers = |n: f64| {
        w.books
            .iter()
            .any(|b| !b.place.count.is_empty() && b.place.from <= n && n <= b.place.to)
    };
    if covers(2.0) && !covers(1.0) {
        let first = w
            .books
            .iter_mut()
            .find(|b| b.kind == Kind::Extra && !b.place.own && plain_title(&b.label).key == title);
        if let Some(b) = first {
            b.kind = Kind::Bare;
            (b.place.from, b.place.to) = (1.0, 1.0);
        }
    }

    // A number without a unit counts what the others do.
    let has = |k: Kind| w.books.iter().any(|b| b.kind == k);
    let bare = if has(Kind::Chapter) && !has(Kind::Volume) {
        2
    } else {
        1
    };
    let group = |b: &Book| match b.kind {
        _ if b.place.own => 0,
        Kind::Volume => 1,
        Kind::Bare => bare,
        Kind::Chapter => 2,
        Kind::Extra | Kind::Alternate => 3,
    };
    // `第1巻 上`, `中`, `下`.
    let half = |b: &Book| {
        let c = counter(b.rest()).filter(|_| !b.place.count.is_empty());
        c.filter(Counter::is_half).map_or(0.0, |c| c.from)
    };
    let nth = |b: &Book| in_part(b).unwrap_or(0.0);
    let is_piece = |b: &Book| begins_with_part(b.rest());
    // `第1巻`, `第1巻 おまけ`.
    let is_extra = |b: &Book| {
        let is_counted = !b.place.count.is_empty();
        is_counted && is_named_extra(b.rest())
    };
    let in_order = |a: &Book, b: &Book| -> Ordering {
        group(a)
            .cmp(&group(b))
            .then(a.place.from.total_cmp(&b.place.from))
            .then_with(|| a.place.is_extra.cmp(&b.place.is_extra))
            .then_with(|| is_extra(a).cmp(&is_extra(b)))
            .then_with(|| half(a).total_cmp(&half(b)))
            .then_with(|| nth(a).total_cmp(&nth(b)))
            .then_with(|| {
                let name = |b: &Book| b.place.name.nfkc().collect::<String>();
                bookq_core::natural_cmp(&name(a), &name(b))
            })
    };
    w.books.sort_by(in_order);

    let n = w.books.len();
    let mut tails: Vec<Plain> = w.books.iter().map(tail).collect();
    // `第1巻 (1)` next to `第1巻` was downloaded twice; next to `第1巻 (2)` it
    // is the first half.
    for i in 0..n {
        let inside = w.books[i].rest().trim().strip_prefix(['(', '（']);
        let inside = inside.and_then(|r| r.strip_suffix([')', '）']));
        let place = |b: &Book| (group(b), b.place.from.to_bits(), b.place.to.to_bits());
        if inside.is_some_and(|r| r.chars().all(|c| fold(c).is_ascii_digit()))
            && (0..n).any(|j| tails[j].key.is_empty() && place(&w.books[j]) == place(&w.books[i]))
        {
            tails[i].key.clear();
            tails[i].rank = -1;
        }
    }
    // `第1部 v2` next to `第1部` is the same again, unless there are more of them or the
    // other is only a cover.
    let mut parts: HashMap<(i32, u64, u64), (Vec<usize>, usize)> = HashMap::new();
    for (i, b) in w.books.iter().enumerate() {
        let id = (group(b), b.place.from.to_bits(), b.place.to.to_bits());
        let (volumes, pages) = parts.entry(id).or_default();
        if in_part(b).is_some() {
            volumes.push(i);
        } else if tails[i].key.is_empty() {
            *pages = b.pages.max(*pages);
        }
    }
    for (volumes, pages) in parts.values() {
        let Some(&first) = volumes.first() else {
            continue;
        };
        let nth = in_part(&w.books[first]);
        // There may be copies of that one, too.
        let is_one = volumes.iter().all(|&i| in_part(&w.books[i]) == nth);
        let most = volumes.iter().map(|&i| w.books[i].pages).max();
        if is_one && nth != Some(1.0) && *pages > 0 && Some(pages * 2) >= most {
            // `第1部 v2 前編` is half of it.
            let whole = nth.map(|nth| format!("v{nth}")).unwrap_or_default();
            for &i in volumes {
                if tails[i].key == whole {
                    tails[i].key.clear();
                    tails[i].rank = tails[i].rank.max(1);
                }
            }
        }
    }
    let counted = |i: &usize| !w.books[*i].place.count.is_empty();
    // What every volume says after its number says nothing about any of them:
    // most often it is the author.
    let named: Vec<usize> = (0..n)
        .filter(|i| counted(i) && !tails[*i].key.is_empty() && !is_piece(&w.books[*i]))
        .collect();
    let mut common = None;
    if let [first, .., last] = named[..] {
        let set_off = |i: usize| {
            let c = w.books[i].rest().trim_start().chars().next();
            c.is_some_and(|c| DASHES.contains(fold(c)) || BRACKETS.contains(c))
        };
        let word = &tails[first].key;
        let all = (0..n).filter(counted).count();
        // Next to the same number without that word it may be another copy, or
        // something that goes with it. Then it takes as many pages to be one.
        let place = |b: &Book| (group(b), b.place.from.to_bits(), b.place.to.to_bits());
        let mut twins: Vec<(usize, usize)> = Vec::new();
        for &i in &named {
            let twin =
                |j: &usize| tails[*j].key.is_empty() && place(&w.books[*j]) == place(&w.books[i]);
            let of = (0..n).filter(counted).filter(twin);
            twins.extend(of.map(|j| (w.books[i].pages, w.books[j].pages)));
        }
        let alike = twins
            .iter()
            .all(|&(a, b)| a == 0 || b == 0 || a.abs_diff(b) * 10 <= a.max(b));
        if named.iter().all(|&i| tails[i].key == *word)
            && w.books[first].place.from != w.books[last].place.from
            && !EXTRAS.iter().any(|e| word.contains(e))
            && (all == named.len()
                || set_off(first) && alike && (!twins.is_empty() || named.len() * 3 >= all * 2))
        {
            common = Some(word.clone());
            let by = named.iter().find(|&&i| tails[i].words.is_empty());
            let by = by.filter(|_| all == named.len() || !twins.is_empty());
            let by = by.filter(|&&i| in_part(&w.books[i]).is_none());
            let by = by.map(|&i| w.books[i].rest().trim());
            if let Some(by) = by.filter(|r| r.starts_with(|c| DASHES.contains(fold(c)))) {
                w.author.get_or_insert(tidy(by));
            }
        }
    }
    let author = w.author.as_deref().map(key);
    let says_nothing =
        |k: &str| k.is_empty() || Some(k) == common.as_deref() || Some(k) == author.as_deref();

    // Several files of one volume: the best of them is the volume.
    let mut copy = vec![false; n];
    let mut of: Vec<Option<usize>> = vec![None; n];
    let mut same: Vec<((i32, u64, u64, &str), Vec<usize>)> = Vec::new();
    for (i, b) in w.books.iter().enumerate().filter(|(_, b)| !b.place.own) {
        let what = match tails[i].key.as_str() {
            k if b.place.count.is_empty() => Some(k),
            k => Some(k).filter(|k| !says_nothing(k)),
        };
        // Nothing left to tell it by.
        if b.place.count.is_empty() && what == Some("") {
            continue;
        }
        let (from, to) = (b.place.from.to_bits(), b.place.to.to_bits());
        let id = (group(b), from, to, what.unwrap_or(""));
        match same.iter_mut().find(|(have, _)| *have == id) {
            Some((_, files)) => files.push(i),
            None => same.push((id, vec![i])),
        }
    }
    for (_, files) in same.iter().filter(|(_, files)| files.len() > 1) {
        let most = files.iter().map(|&i| w.books[i].pages).max().unwrap_or(0);
        let merit = |i: usize| {
            let b = &w.books[i];
            let edition = plain(&b.place.edition).rank;
            let rank = match tails[i].rank.min(edition) {
                worse if worse < 0 => worse,
                _ => tails[i].rank.max(edition),
            };
            // A `fix` may hold nothing but the pages that were fixed.
            (b.pages > 0 && b.pages * 5 >= most * 4, rank)
        };
        let mut best = files[0];
        for &i in files {
            if merit(i) > merit(best) {
                best = i;
            }
        }
        for &i in files {
            copy[i] = i != best;
            of[i] = Some(best);
        }
    }
    // With `vol.1-1` next to it `vol.1-2` is no pack.
    let has_pieces = (0..n).filter(counted).any(|i| is_piece(&w.books[i]));
    let within = |i: usize, j: usize| {
        let (b, q, p) = (&w.books[j], &w.books[j].place, &w.books[i].place);
        j != i
            && !q.count.is_empty()
            && b.pages > 0
            && group(b) == group(&w.books[i])
            && p.from <= q.from
            && q.to <= p.to
    };
    // It has to have the pages, too: nothing is taken out of the reading order
    // because of a name alone.
    // Nor is `第1-2話` next to `第1-1話`.
    let is_split = |i: usize| {
        let has_unit = |b: &Book| unit(b.place.count.chars().last().as_ref()).is_some();
        (0..n).filter(counted).any(|j| {
            let (b, o) = (&w.books[i], &w.books[j]);
            is_piece(o) && !has_unit(o) && (group(o), o.place.from) == (group(b), b.place.from)
        })
    };
    let is_pack = |i: usize| {
        let (b, p) = (&w.books[i], &w.books[i].place);
        if !p.pack || (p.loose && has_pieces) || is_split(i) {
            return false;
        }
        let single = |j: &usize| within(i, *j) && !w.books[*j].place.pack;
        let mut each: Vec<usize> = (0..n).filter(single).map(|j| w.books[j].pages).collect();
        each.sort_unstable();
        let need = each.get(each.len() / 2).copied().unwrap_or(0) as f64 * (p.to - p.from + 1.0);
        b.pages as f64 >= need * if p.loose { 0.8 } else { 0.4 }
    };
    let is_pack: Vec<bool> = (0..n).map(is_pack).collect();
    let end = |i: usize| {
        let p = &w.books[i].place;
        if p.pack && !is_pack[i] {
            p.from
        } else {
            p.to
        }
    };
    // A pack and the volumes in it: whichever is complete.
    let mut packs: Vec<usize> = (0..n)
        .filter(|&i| is_pack[i] && !copy[i] && w.books[i].pages > 0)
        .collect();
    let wide = |i: usize| w.books[i].place.to - w.books[i].place.from;
    packs.sort_by(|&a, &b| wide(b).total_cmp(&wide(a)));
    for i in packs {
        if copy[i] {
            continue;
        }
        let p = &w.books[i].place;
        let inside: Vec<usize> = (0..n).filter(|&j| !copy[j] && within(i, j)).collect();
        let mut nth = p.from;
        let mut last = None;
        while let Some(&j) = inside
            .iter()
            .find(|&&j| w.books[j].place.from <= nth && nth <= end(j))
        {
            let next = end(j).floor() + 1.0;
            // Beyond what a number can tell apart.
            if next <= nth {
                break;
            }
            nth = next;
            last = Some(j);
        }
        if nth > p.to {
            copy[i] = true;
            of[i] = last;
        } else {
            inside.into_iter().for_each(|j| copy[j] = true);
        }
    }

    let alike = |f: &dyn Fn(usize) -> String| {
        let mut all = (0..n).filter(counted).map(f).peekable();
        let first = all.next().unwrap_or_default();
        !first.is_empty() && all.peek().is_some() && all.all(|r| r == first)
    };
    let all_alike = alike(&|i| key(w.books[i].rest()));
    let labels: Vec<String> = (0..n)
        .map(|i| {
            let (b, t) = (&w.books[i], &tails[i]);
            let has_copy = same.iter().any(|(_, f)| f.len() > 1 && f.contains(&i));
            // `第1-1話`, `第2-1話`: the number does not end where the count does.
            if b.place.count.is_empty() || is_piece(b) {
                b.label.clone()
            } else if all_alike || (has_copy && !copy[i] && says_nothing(&t.key)) {
                b.place.count.clone()
            } else if !t.key.is_empty() && says_nothing(&t.key) {
                tidy(&format!("{} {}", b.place.count, t.words))
            } else {
                b.label.clone()
            }
        })
        .collect();
    let paths: Vec<String> = w.books.iter().map(|b| b.path.clone()).collect();
    // The best of several copies may itself be part of a pack.
    let stands_for = |i: usize| of[i].filter(|&j| !copy[j]).map(|j| paths[j].clone());
    let mut books = Vec::with_capacity(n);
    let mut copies = Vec::new();
    for (i, mut b) in std::mem::take(&mut w.books).into_iter().enumerate() {
        let label = std::mem::replace(&mut b.label, labels[i].clone());
        b.place.found = Some((label, b.kind));
        if !copy[i] {
            books.push(b);
            continue;
        }
        if !b.place.edition.is_empty() {
            b.label = format!("{} {}", b.label, b.place.edition);
        }
        if (0..n).any(|j| !copy[j] && labels[j] == b.label) {
            b.label.push_str(" 別版");
        }
        b.kind = Kind::Alternate;
        b.of = stands_for(i);
        copies.push(b);
    }
    books.append(&mut copies);
    w.books = books;
}

/// Every work in the library, in shelf-folder order. `is_empty` tells whether
/// a file has no bytes at all: that one is damaged, where an archive without
/// pages may simply hold something else.
pub fn resolve(fs: &FsDir, tree: &[Node], is_empty: impl Fn(&str) -> bool) -> Vec<Work> {
    let mut archives = HashMap::new();
    collect_archives(tree, "", &mut archives);
    let mut walk = Walk {
        archives,
        out: Vec::new(),
    };
    if let Some(root) = Dir::of("", "", fs) {
        walk.visit("", "", &root);
    }
    // Something unreadable is worth a word when it is certainly damaged, or
    // when a volume is missing where it lies.
    for w in &mut walk.out {
        let is_read = w.books.iter().any(|b| b.pages > 0);
        w.books
            .retain(|b| b.pages > 0 || is_read && !b.place.count.is_empty() || is_empty(&b.path));
    }
    walk.out.retain(|w| !w.books.is_empty());
    let mut works = united(walk.out);
    works.iter_mut().for_each(settle);
    works
}

/// When a book arrived: the newer of its folder/archive mtimes, epoch seconds.
pub fn arrived(library: &Path, book: &Book) -> i64 {
    book.parts
        .iter()
        .filter_map(|p| {
            // A folder in an archive came with it.
            let at = crate::serve::resolve_archive(library, &p.path)
                .map_or_else(|| library.join(&p.path), |(archive, _)| archive);
            std::fs::metadata(at).ok()?.modified().ok()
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
        assert_eq!(c("潮風（3）"), some(Kind::Bare, "潮風", "3"));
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

    #[test]
    fn no_name_is_too_long() {
        // Only an archive has room for these, and none may end the server.
        for count in ["1話", "第1巻", "v1 ", "1-", "(1)", "上"] {
            let name = count.repeat(20_000);
            assert_eq!(counter(&name), None);
            Chapter::of(&name, |_| false);
            let node = folder("潮風.zip", vec![archive(&name, 1), archive("第2話", 1)]);
            let fs = FsDir {
                archives: vec!["潮風.zip".into()],
                ..dir(vec![])
            };
            let works = resolve(&fs, &[node], |_| false);
            assert_eq!(works[0].books[0].pages, 2);
        }
        // Nor may they keep it busy.
        let start = std::time::Instant::now();
        let many = |f: &dyn Fn(usize) -> Node| (0..4_000).map(f).collect::<Vec<_>>();
        let mut children = many(&|i| image(&format!("0_{i}.jpg")));
        children.extend(many(&|i| archive(&format!("a{i}"), 1)));
        children.extend((0..50).map(|i| archive(&format!("{}{i}", "1話".repeat(240)), 1)));
        assert_eq!(inside(children).1.len(), 4_051);
        assert!(start.elapsed().as_secs() < 10, "{:?}", start.elapsed());
        // What a file system allows is read.
        let name = format!("{} 第3巻", "潮".repeat(80));
        assert_eq!(c(&name).unwrap().2, "第3巻");
    }

    #[test]
    fn brackets_around_the_number_belong_to_neither_side() {
        assert_eq!(c("【第一部】"), some(Kind::Volume, "", "第一部"));
        assert_eq!(c("潮風 (第1巻)"), some(Kind::Volume, "潮風", "第1巻"));
        assert_eq!(
            c("潮風［第１巻］.zip"),
            some(Kind::Volume, "潮風", "第１巻")
        );
        assert_eq!(
            c("【第2話】灯りの坂 (前)"),
            some(Kind::Chapter, "", "第2話 灯りの坂 (前)")
        );
        assert_eq!(c("潮風 [v03] 坂"), some(Kind::Volume, "潮風", "v03 坂"));
        assert_eq!(
            shape(dir(vec![(
                "三部作",
                dir(vec![("【第一部】", leaf(3)), ("【第二部】", leaf(3))])
            )])),
            [work("三部作", &["第一部", "第二部"])]
        );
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
        resolve(&root, &[], |_| false)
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
        let path = |root| resolve(&root, &[], |_| false)[0].books[0].path.clone();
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
        let works = resolve(&root, &[], |_| false);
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
        let works = resolve(&dir(vec![("潮風", mixed)]), &[], |_| false);
        assert_eq!(works[0].books.len(), 2);
        assert_eq!(works[0].books[0].path, "潮風");
        assert_eq!(works[0].books[1].path, "潮風/第1話");
    }

    // ── shapes met in a real library ─────────────────────────────────────────

    /// Leaves by path; the folders between them come from the slashes.
    fn files(paths: &[(&str, usize)]) -> FsDir {
        let mut root = dir(vec![]);
        for (path, pages) in paths {
            let mut at = &mut root;
            for name in path.split('/') {
                let i = at.subdirs.iter().position(|(n, _)| n == name);
                let i = i.unwrap_or_else(|| {
                    at.subdirs.push((name.to_string(), dir(vec![])));
                    at.subdirs.len() - 1
                });
                at = &mut at.subdirs[i].1;
            }
            *at = leaf(*pages);
        }
        root
    }

    #[test]
    fn one_title_spelled_in_two_normal_forms_is_one_work() {
        // ガ as one character, and as カ with a combining mark.
        let (nfc, nfd) = ("ガラスの坂", "カ\u{3099}ラスの坂");
        assert_ne!(nfc, nfd);
        let loose = files(&[
            (&format!("{nfc} 第1巻"), 180),
            (&format!("{nfc} 第2巻"), 180),
            (&format!("{nfd} 第3巻"), 180),
            (&format!("{nfd} 第10巻"), 180),
        ]);
        let want = [work(nfc, &["第1巻", "第2巻", "第3巻", "第10巻"])];
        assert_eq!(shape(loose), want);
        // Two folders that look alike in every listing.
        let folders = files(&[
            (&format!("{nfd}/第3巻"), 180),
            (&format!("{nfd}/第10巻"), 180),
            (&format!("{nfc}/第1巻"), 180),
            (&format!("{nfc}/第2巻"), 180),
        ]);
        let works = resolve(&folders, &[], |_| false);
        assert_eq!(shape(folders), want);
        // Paths stay as they are on disk.
        assert_eq!(works[0].books[2].path, format!("{nfd}/第3巻"));
    }

    #[test]
    fn a_folder_named_after_a_format_is_not_a_work() {
        let books = &["1", "2", "10"];
        let names = |at: &str| [1, 2, 10].map(|n| (format!("{at}潮風（{n}） - 春野"), 180));
        for at in ["潮風/epub/", "少年/潮風/epub/", "epub/", "少年/EPUB/"] {
            let n = names(at);
            let root = files(&n.each_ref().map(|(p, c)| (p.as_str(), *c)));
            assert_eq!(shape(root), [work("潮風", books)], "{at}");
        }
        assert_eq!(
            shape(files(&[("潮風/jpg", 180)])),
            [work("潮風", &["潮風"])]
        );
    }

    #[test]
    fn a_number_in_brackets_counts_whatever_follows_it() {
        let n: Vec<String> = ["１", "２", "３", "１０", "１１"]
            .iter()
            .map(|n| format!("少年/潮風（{n}） - 春野"))
            .collect();
        let root = files(&n.iter().map(|p| (p.as_str(), 180)).collect::<Vec<_>>());
        let works = resolve(&root, &[], |_| false);
        assert_eq!(
            shape(root),
            [work("潮風", &["１", "２", "３", "１０", "１１"])]
        );
        assert_eq!(works[0].author.as_deref(), Some("春野"));
        // What differs from book to book is worth keeping, a year is no count.
        assert_eq!(
            shape(files(&[
                ("潮風 (1) - 灯りの坂", 9),
                ("潮風 (2) - 雨宿り", 9)
            ])),
            [work("潮風", &["1 - 灯りの坂", "2 - 雨宿り"])]
        );
        assert_eq!(c("潮風 (2019) - 春野"), None);
    }

    #[test]
    fn unrelated_books_in_a_category_stay_apart() {
        // One title happens to begin with a number.
        assert_eq!(
            shape(files(&[
                ("少年/7 つの坂", 190),
                ("少年/潮風", 200),
                ("少年/夜更かし", 180),
            ])),
            [
                work("7 つの坂", &["7 つの坂"]),
                work("夜更かし", &["夜更かし"]),
                work("潮風", &["潮風"]),
            ]
        );
        // Two folders down, too: these are books, not chapters.
        assert_eq!(
            shape(files(&[
                ("漫画/少年/潮風", 200),
                ("漫画/少年/夜更かし", 180)
            ]))
            .len(),
            2
        );
        // Works next to them say what the folder is.
        assert_eq!(
            shape(files(&[
                ("漫画/少年/潮風", 40),
                ("漫画/少年/夜更かし", 40),
                ("漫画/少年/月のコンビニ/第1巻", 180),
                ("漫画/少年/月のコンビニ/第2巻", 180),
            ]))
            .len(),
            3
        );
        // Numbered chapters with a title still make a work.
        assert_eq!(
            shape(files(&[
                ("潮風/01 灯りの坂", 20),
                ("潮風/02 雨宿り", 20),
                ("潮風/おまけ", 4)
            ])),
            [work("潮風", &["01 灯りの坂", "02 雨宿り", "おまけ"])]
        );
    }

    #[test]
    fn how_many_there_are_is_not_which_one_it_is() {
        assert!(counter("潮風 全12巻").unwrap().pack);
        assert!(!counter("潮風 第3巻 (全12巻)").unwrap().pack);
        for name in [
            "潮風 全3巻",
            "潮風 [全3巻]",
            "潮風 3巻セット",
            "潮風 第1-3巻",
            "潮風 v01-03",
            "潮風 3巻",
            "潮風/1-3",
        ] {
            assert_eq!(
                shape(files(&[
                    (&format!("少年/{name}/第1巻"), 180),
                    (&format!("少年/{name}/第2巻"), 180),
                    (&format!("少年/{name}/第3巻"), 180),
                    ("少年/夜更かし", 180),
                ])),
                [
                    work("潮風", &["第1巻", "第2巻", "第3巻"]),
                    work("夜更かし", &["夜更かし"])
                ],
                "{name}"
            );
        }
    }

    #[test]
    fn volumes_start_over_in_every_part() {
        for part in ["潮風【第一部】", "潮風/第一部"] {
            let second = part.replace('一', "二");
            assert_eq!(
                shape(files(&[
                    (&format!("{part}/第1巻"), 180),
                    (&format!("{part}/第2巻"), 180),
                    (&format!("{second}/第1巻"), 180),
                ])),
                [work(
                    "潮風",
                    &["第一部 第1巻", "第一部 第2巻", "第二部 第1巻"]
                )],
                "{part}"
            );
        }
    }

    #[test]
    fn a_v_after_a_part_is_a_volume_of_it() {
        for (one, two) in [("第一部", "第二部"), ("第1部", "第2部"), ("第1章", "第2章")]
        {
            for sep in ["/", " "] {
                if sep == "/" && one.ends_with('章') {
                    continue;
                }
                for v in ["v0", "v", "V"] {
                    let name = |part: &str, n: usize| format!("潮風{sep}{part}{sep}{v}{n}");
                    let names = [
                        name(one, 1),
                        name(one, 2),
                        name(one, 3),
                        name(two, 1),
                        name(two, 2),
                    ];
                    let all: Vec<_> = names.iter().map(|n| (&**n, 180)).collect();
                    let label = |part: &str, n: usize| format!("{part} {v}{n}");
                    let labels = [
                        label(one, 1),
                        label(one, 2),
                        label(one, 3),
                        label(two, 1),
                        label(two, 2),
                    ];
                    let labels: Vec<_> = labels.iter().map(|l| &**l).collect();
                    assert_eq!(shape(files(&all)), [work("潮風", &labels)], "{names:?}");
                }
            }
        }
        // The first is missing: still no two of one.
        assert_eq!(
            shape(files(&[("潮風/第一部/v02", 180), ("潮風/第一部/v03", 180)])),
            [work("潮風", &["第一部 v02", "第一部 v03"])]
        );
        // The numbers go on, and the cover of the second part lies next to them.
        let (first, second) = ([1, 2], [3, 4, 5]);
        let dirs = |of: &[usize]| {
            let names: Vec<_> = of.iter().map(|n| format!("v0{n}")).collect();
            dir(names.iter().map(|n| (&**n, leaf(180))).collect())
        };
        let mut with_cover = dirs(&second);
        with_cover.files = vec!["cover.jpg".into()];
        let parts = dir(vec![("第一部", dirs(&first)), ("第二部", with_cover)]);
        let works = resolve(&dir(vec![("潮風", parts)]), &[], |_| false);
        let read = works[0].books.iter().filter(|b| b.kind != Kind::Alternate);
        let read: Vec<_> = read.filter(|b| b.pages > 1).map(|b| &*b.label).collect();
        let all = [
            "第一部 v01",
            "第一部 v02",
            "第二部 v03",
            "第二部 v04",
            "第二部 v05",
        ];
        assert_eq!(read, all);
        let works = resolve(
            &files(&[
                ("潮風 第1部", 180),
                ("潮風 第1部 v2", 180),
                ("潮風 第1部 v2 (fix)", 180),
                ("潮風 第2部", 180),
            ]),
            &[],
            |_| false,
        );
        let read = works[0].books.iter().filter(|b| b.kind == Kind::Volume);
        assert_eq!(read.count(), 2, "each part is there once");
        // Its halves are no copies of each other.
        for (one, other) in [("前編", "後編"), ("上", "下"), ("旅立ち", "帰郷")] {
            let halves = [one, other].map(|half| format!("潮風 第1部 v2 {half}"));
            let names = ["潮風 第1部", &halves[0], &halves[1], "潮風 第2部"];
            let works = resolve(&files(&names.map(|n| (n, 180))), &[], |_| false);
            let read = works[0].books.iter().filter(|b| b.kind == Kind::Volume);
            assert_eq!(read.count(), 4, "{one}");
        }
        // Only a cover beside the one volume there is.
        let works = resolve(
            &files(&[
                ("潮風 第1部 v01", 180),
                ("潮風 第2部", 1),
                ("潮風 第2部 v02", 180),
            ]),
            &[],
            |_| false,
        );
        assert!(works[0].books.iter().all(|b| b.kind == Kind::Volume));
        // However they are written.
        let names = [
            "第1部 v01",
            "第1部_v02",
            "第1部 v03",
            "第1部-v04",
            "第1部v05",
            "第1部 v5.5",
            "第1部 v10",
            "第1部 v55",
        ];
        let all: Vec<_> = names.iter().map(|n| format!("潮風 {n}")).collect();
        let works = resolve(
            &files(&all.iter().map(|n| (&**n, 180)).collect::<Vec<_>>()),
            &[],
            |_| false,
        );
        let read: Vec<_> = works[0].books.iter().map(|b| &*b.path).collect();
        assert_eq!(read, all);
        let works = resolve(
            &files(&[
                ("潮風 第1章-v2", 20),
                ("潮風 第2章-v2", 20),
                ("潮風 第3章 v 2", 20),
                ("潮風 第3章 v 3", 20),
            ]),
            &[],
            |_| false,
        );
        assert!(works[0].books.iter().all(|b| b.kind == Kind::Chapter));
        // Nor is it a name when they all say so.
        let all = [("潮風 第1章-v2", 20), ("潮風 第2章-v2", 20)];
        assert_eq!(resolve(&files(&all), &[], |_| false)[0].author, None);
        // The part itself, scanned again.
        let again = files(&[
            ("潮風 第1部", 180),
            ("潮風 第1部 v2", 180),
            ("潮風 第2部", 180),
        ]);
        let works = resolve(&again, &[], |_| false);
        let read = works[0].books.iter().filter(|b| b.kind != Kind::Alternate);
        let read: Vec<_> = read.map(|b| &*b.path).collect();
        assert_eq!(read, ["潮風 第1部 v2", "潮風 第2部"]);
    }

    #[test]
    fn a_pack_takes_the_place_of_the_volumes_it_holds() {
        assert_eq!(
            shape(files(&[
                ("潮風/潮風 第1-3巻", 540),
                ("潮風/潮風 第4巻", 180),
                ("潮風/潮風 第5巻", 180),
            ])),
            [work("潮風", &["第1-3巻", "第4巻", "第5巻"])]
        );
        // Not when they are all there one by one.
        let works = resolve(
            &files(&[
                ("潮風 第1巻", 180),
                ("潮風 第2巻", 180),
                ("潮風 第3巻", 180),
                ("潮風 第1〜2巻", 360),
            ]),
            &[],
            |_| false,
        );
        assert_eq!(works.len(), 1);
        let kinds: Vec<_> = works[0]
            .books
            .iter()
            .map(|b| (b.label.as_str(), b.kind))
            .collect();
        assert_eq!(
            kinds,
            [
                ("第1巻", Kind::Volume),
                ("第2巻", Kind::Volume),
                ("第3巻", Kind::Volume),
                ("第1〜2巻", Kind::Alternate),
            ]
        );
    }

    #[test]
    fn a_volume_is_read_once_however_many_copies_there_are() {
        let books = |paths: &[&str]| -> Vec<(String, Kind, String)> {
            let works = resolve(
                &files(&paths.iter().map(|p| (*p, 180)).collect::<Vec<_>>()),
                &[],
                |_| false,
            );
            assert_eq!(works.len(), 1, "{paths:?}");
            let b = works[0].books.iter();
            b.map(|b| (b.label.clone(), b.kind, b.path.clone()))
                .collect()
        };
        let row = |label: &str, kind, path: &str| (label.to_string(), kind, path.to_string());
        use Kind::{Alternate, Volume};
        // The better copy is read, the other one stays within reach.
        assert_eq!(
            books(&[
                "潮風/第1巻",
                "潮風/第2巻",
                "潮風/第2巻 (高画質版)",
                "潮風/第1巻_dup"
            ]),
            [
                row("第1巻", Volume, "潮風/第1巻"),
                row("第2巻", Volume, "潮風/第2巻 (高画質版)"),
                row("第1巻_dup", Alternate, "潮風/第1巻_dup"),
                row("第2巻 別版", Alternate, "潮風/第2巻"),
            ]
        );
        // A whole second edition next to the first.
        assert_eq!(
            books(&[
                "潮風/第1巻",
                "潮風/第2巻",
                "潮風_alt/第1巻",
                "潮風_alt/第2巻"
            ]),
            [
                row("第1巻", Volume, "潮風/第1巻"),
                row("第2巻", Volume, "潮風/第2巻"),
                row("第1巻 alt", Alternate, "潮風_alt/第1巻"),
                row("第2巻 alt", Alternate, "潮風_alt/第2巻"),
            ]
        );
        assert_eq!(
            books(&["潮風 第1巻", "潮風 第2巻", "潮風 第2巻 fix"]),
            [
                row("第1巻", Volume, "潮風 第1巻"),
                row("第2巻", Volume, "潮風 第2巻 fix"),
                row("第2巻 別版", Alternate, "潮風 第2巻"),
            ]
        );
        // What the system or a browser calls the second download.
        assert_eq!(
            books(&[
                "潮風 第1巻",
                "潮風 第1巻 (1)",
                "潮風 第2巻",
                "潮風 第2巻 - コピー",
                "潮風 第2巻 copy 2"
            ])
            .iter()
            .map(|b| (b.0.as_str(), b.1))
            .collect::<Vec<_>>(),
            [
                ("第1巻", Volume),
                ("第2巻", Volume),
                ("第1巻 (1)", Alternate),
                ("第2巻 - コピー", Alternate),
                ("第2巻 copy 2", Alternate),
            ]
        );
        for halves in [
            ["潮風 第1巻 (1)", "潮風 第1巻 (2)"],
            ["潮風 第1巻 (1-2)", "潮風 第1巻 (2-2)"],
            ["潮風 第1巻 上", "潮風 第1巻 下"],
        ] {
            assert!(
                books(&halves).iter().all(|b| b.1 != Alternate),
                "{halves:?}"
            );
        }
        // Same number, different content.
        assert_eq!(
            books(&["潮風/第2巻 前編", "潮風/第2巻 後編"])
                .iter()
                .filter(|b| b.1 == Alternate)
                .count(),
            0
        );
        // The same volumes named in two ways.
        assert_eq!(
            shape(files(&[
                ("潮風/第1巻", 180),
                ("潮風/第2巻", 180),
                ("潮風/第3巻", 180),
                ("潮風/epub/潮風（1） - 春野", 180),
                ("潮風/epub/潮風（2） - 春野", 180),
            ])),
            [work("潮風", &["1", "2", "第3巻", "第1巻", "第2巻"])]
        );
        // A `fix` of a few pages does not take the place of the volume.
        let works = resolve(
            &files(&[
                ("潮風/第1巻", 180),
                ("潮風/第1巻 fix", 6),
                ("潮風/第2巻", 180),
            ]),
            &[],
            |_| false,
        );
        assert_eq!(works[0].books[0].path, "潮風/第1巻");
        // Another edition of the whole work is a work of its own.
        assert_eq!(
            shape(files(&[
                ("潮風/第1巻", 180),
                ("潮風/第2巻", 180),
                ("潮風/完全版/第1巻", 300),
                ("潮風/完全版/第2巻", 300),
            ])),
            [
                work("潮風 完全版", &["第1巻", "第2巻"]),
                work("潮風", &["第1巻", "第2巻"])
            ]
        );
        // Only one copy: the word may well be part of the title.
        assert_eq!(
            shape(files(&[("潮風/第1話 灯り", 20), ("潮風/第2話 コピー", 20)])),
            [work("潮風", &["第1話 灯り", "第2話 コピー"])]
        );
        assert_eq!(
            shape(files(&[("The Fix 第1巻", 180), ("The Fix 第2巻", 180)])),
            [work("The Fix", &["第1巻", "第2巻"])]
        );
    }

    #[test]
    fn the_first_volume_often_has_no_number() {
        assert_eq!(
            shape(files(&[("潮風", 180), ("潮風 2", 180), ("潮風 3", 180)])),
            [work("潮風", &["潮風", "2", "3"])]
        );
        assert_eq!(
            shape(files(&[("区画13", 180), ("潮風", 180)])),
            [work("区画13", &["区画13"]), work("潮風", &["潮風"])],
            "a number at the end of a lone title belongs to it"
        );
        assert_eq!(
            shape(files(&[("潮風 - 春野", 180), ("潮風（2） - 春野", 180)])),
            [work("潮風", &["潮風", "2"])]
        );
    }

    #[test]
    fn volumes_named_by_different_hands_are_in_one_order() {
        assert_eq!(
            shape(files(&[
                ("潮風/第1巻", 180),
                ("潮風/潮風 02", 180),
                ("潮風/潮風 v03", 180),
                ("潮風/第十巻", 180),
                ("潮風/潮風（４）", 180),
            ])),
            [work("潮風", &["第1巻", "02", "v03", "４", "第十巻"])]
        );
    }

    /// An archive as the tree lists it.
    fn archive(name: &str, pages: usize) -> Node {
        let image = |i| Node::Image {
            name: format!("{i:03}.jpg").into(),
        };
        Node::Folder(Box::new(FolderNode {
            name: name.into(),
            children: (1..=pages).map(image).collect(),
            thumb: (pages > 0).then(|| "001.jpg".into()),
            thumbs: vec![],
            archive: true,
            pdf: false,
            has_metadata: false,
            metadata: None,
        }))
    }

    fn folder(name: &str, children: Vec<Node>) -> Node {
        let mut node = archive(name, 0);
        let Node::Folder(f) = &mut node else {
            unreachable!()
        };
        f.children = children;
        node
    }

    fn image(name: &str) -> Node {
        Node::Image { name: name.into() }
    }

    #[test]
    fn halves_are_read_from_the_first_to_the_last() {
        for names in [["上", "中", "下"], ["前編", "中編", "後編"]] {
            // As they come from the disk.
            let mut halves: Vec<_> = names.map(|n| (n, leaf(2))).into();
            halves.sort_by(|a, b| bookq_core::natural_cmp(a.0, b.0));
            let volumes = dir(vec![("第1巻", dir(halves)), ("第2巻", leaf(9))]);
            let works = resolve(&dir(vec![("潮風", volumes)]), &[], |_| false);
            let book = &works[0].books[0];
            let titles: Vec<_> = book.parts.iter().map(|p| p.title.as_str()).collect();
            assert_eq!(titles, names);
            assert_eq!(book.cover, format!("潮風/第1巻/{}/001.jpg", names[0]));
        }
    }

    /// The one book of a library that is the archive `b.zip`: its cover, then
    /// where its parts are, what they are called and how many pages they have.
    fn inside(children: Vec<Node>) -> (String, Vec<(String, String, usize)>) {
        let fs = FsDir {
            archives: vec!["b.zip".into()],
            ..dir(vec![])
        };
        let mut works = resolve(&fs, &[folder("b.zip", children)], |_| false);
        assert_eq!((works.len(), works[0].books.len()), (1, 1));
        let book = works.remove(0).books.remove(0);
        assert_eq!(book.path, "b.zip");
        assert_eq!(
            book.pages,
            book.parts.iter().map(|p| p.pages).sum::<usize>()
        );
        let parts = book.parts.into_iter();
        let parts = parts.map(|p| (p.path, p.title, p.pages)).collect();
        (book.cover, parts)
    }

    #[test]
    fn the_parts_of_an_archive_are_its_folders_of_pages() {
        let part = |path: &str, title: &str, n| (path.to_string(), title.to_string(), n);
        let flat = archive("b.zip", 3);
        let flat = flat.as_folder().unwrap().children.iter();
        let flat = flat.map(|c| image(c.name())).collect();
        let all = ("b.zip/001.jpg".to_string(), vec![part("b.zip", "b", 3)]);
        assert_eq!(inside(flat), all);
        // One folder around everything, however deep.
        assert_eq!(
            inside(vec![folder("潮風 第1巻", vec![archive("scan", 3)])]),
            (
                "b.zip/潮風 第1巻/scan/001.jpg".into(),
                vec![part("b.zip/潮風 第1巻/scan", "b", 3)]
            )
        );
        assert_eq!(
            inside(vec![archive("第1話", 2), archive("第2話", 3)]),
            (
                "b.zip/第1話/001.jpg".into(),
                vec![
                    part("b.zip/第1話", "第1話", 2),
                    part("b.zip/第2話", "第2話", 3)
                ]
            )
        );
        // Pages of the book itself, before the chapters and after them.
        let chapters = || vec![archive("ch1", 2), archive("ch2", 3)];
        let with = |name: &str| {
            let mut children = chapters();
            children.insert(0, image(name));
            inside(children)
        };
        let (ch1, ch2) = (part("b.zip/ch1", "ch1", 2), part("b.zip/ch2", "ch2", 3));
        let own = part("b.zip", "b", 1);
        let (cover, parts) = with("000.jpg");
        assert_eq!(cover, "b.zip/000.jpg");
        assert_eq!(parts, [own.clone(), ch1.clone(), ch2.clone()]);
        // The cover is the first page that is read.
        let (cover, parts) = with("zzz.jpg");
        assert_eq!(cover, "b.zip/ch1/001.jpg");
        assert_eq!(parts, [ch1, ch2, own]);
        // Between them: it can only be read as one.
        let (cover, parts) = with("ch1a.jpg");
        assert_eq!(cover, "b.zip/ch1/001.jpg");
        assert_eq!(parts, [part("b.zip", "b", 6)]);
    }

    #[test]
    fn extras_close_the_volume_they_are_in() {
        for names in [
            &["第1話", "第2話", "第10話", "おまけ"][..],
            &[
                "第1話",
                "第2話",
                "最終話",
                "エピローグ",
                "番外編",
                "あとがき",
            ],
            &[
                "プロローグ",
                "第1話",
                "第2話",
                "Epilogue",
                "Extra",
                "Afterword",
            ],
            &["前編", "中編", "後編", "番外 雨の坂"],
            &[
                "第1話 前編",
                "第1話 後編",
                "第2話 前編",
                "第2話 中編",
                "第2話 後編",
            ],
            &[
                "第1話 坂 前編",
                "第1話 坂 後編",
                "第2話 おまけの日",
                "第3話",
            ],
            &["01 雨", "02 風", "03 坂"],
            &["プロローグ", "1話", "2話"],
            &["表紙", "口絵", "プロローグ", "第1話", "あとがき"],
            &["カラー", "プロローグ", "第1話"],
            &["カバー絵", "カラー口絵", "プロローグ", "第1話"],
            &["扉", "目次", "第1話"],
            &["はじめに", "目次", "第1話"],
            &["潮風_00表紙", "潮風_01プロローグ", "潮風_02第1話"],
            &[
                "1日目 プロローグ",
                "1日目 第1話",
                "2日目 プロローグ",
                "2日目 第2話",
            ],
            // That is the number of the volume.
            &["潮風01 プロローグ", "潮風01 1話", "潮風01 2話"],
            // They say themselves in which order they are.
            &["00表紙", "01プロローグ", "02第1話"],
            &["[00]表紙", "[01]プロローグ", "[02]第1話"],
            &["①表紙", "②プロローグ", "③第1話"],
            &["上 (DL版)", "中 (DL版)", "下 (DL版)", "おまけ"],
            &[
                "潮風 上 (2019)",
                "潮風 中 (2019)",
                "潮風 下 (2019)",
                "おまけ",
            ],
            &[
                "第2話 前編 (DL版)",
                "第2話 中編 (DL版)",
                "第2話 後編 (DL版)",
            ],
            &["第2話 前編「坂」", "第2話 中編「雨」", "第2話 後編「夜」"],
            &[
                "第2話 坂(前編)[春野]",
                "第2話 坂(中編)[春野]",
                "第2話 坂(後編)[春野]",
            ],
            &["Prologue", "Chapter 1", "Chapter 2", "Epilogue"],
            &[
                "第1話",
                "第2話（前編）",
                "第2話（中編）",
                "第2話（後編）",
                "第3話",
            ],
            &[
                "潮風_第1話",
                "潮風_第2話前編",
                "潮風_第2話後編",
                "潮風_第3話",
            ],
            &["潮風第1話", "潮風第2話 前編", "潮風第2話 後編", "潮風第3話"],
            &[
                "潮風-第1話",
                "潮風-第2話-前編",
                "潮風-第2話-後編",
                "潮風-第3話",
            ],
            &[
                "【第1話】坂",
                "【第2話】風 前編",
                "【第2話】風 後編",
                "【第3話】雨",
            ],
        ] {
            let mut sorted = names.to_vec();
            sorted.sort_by(|a, b| bookq_core::natural_cmp(a, b));
            // In an archive.
            let (cover, parts) = inside(sorted.iter().map(|n| archive(n, 2)).collect());
            let titles: Vec<_> = parts.iter().map(|(_, title, _)| title.as_str()).collect();
            assert_eq!(titles, names);
            assert_eq!(cover, format!("b.zip/{}/001.jpg", names[0]));
            // On the disk.
            let chapters = sorted.iter().map(|n| (*n, leaf(2))).collect();
            let volumes = dir(vec![("第1巻", dir(chapters)), ("第2巻", leaf(9))]);
            let works = resolve(&dir(vec![("潮風", volumes)]), &[], |_| false);
            let book = &works[0].books[0];
            let titles: Vec<_> = book.parts.iter().map(|p| p.title.as_str()).collect();
            assert_eq!(titles, names);
            assert_eq!(book.cover, format!("潮風/第1巻/{}/001.jpg", names[0]));
        }
    }

    #[test]
    fn a_book_that_cannot_be_opened_is_not_passed_over_in_silence() {
        let shelf = |files: &[(&str, usize)]| {
            let fs = FsDir {
                archives: files.iter().map(|(n, _)| n.to_string()).collect(),
                ..dir(vec![])
            };
            let tree: Vec<Node> = files.iter().map(|(n, p)| archive(n, *p)).collect();
            resolve(&fs, &tree, |path| path.contains("空"))
        };
        // The second volume is damaged.
        let works = shelf(&[
            ("潮風 第1巻.zip", 180),
            ("潮風 第2巻.zip", 0),
            ("潮風 第3巻.zip", 180),
        ]);
        let books: Vec<_> = works[0]
            .books
            .iter()
            .map(|b| (b.label.as_str(), b.pages))
            .collect();
        assert_eq!(books, [("第1巻", 180), ("第2巻", 0), ("第3巻", 180)]);
        assert_eq!(works[0].books[1].cover, "");
        // A file without a single byte is damaged for certain; one without
        // pictures may hold a novel.
        let works = shelf(&[("空の坂.cbz", 0), ("小説.epub", 0)]);
        assert_eq!(works.len(), 1);
        assert_eq!(works[0].title, "空の坂");
        // It never takes the place of a copy that can be read.
        let works = shelf(&[
            ("潮風 第1巻.zip", 0),
            ("潮風 第1巻 fix.zip", 180),
            ("潮風 第2巻.zip", 180),
        ]);
        assert_eq!(works[0].books[0].path, "潮風 第1巻 fix.zip");
        assert_eq!(works[0].books[0].label, "第1巻");
    }

    #[test]
    fn a_copy_knows_what_is_read_in_its_place() {
        let works = resolve(
            &files(&[
                ("潮風/第1巻", 180),
                ("潮風/第2巻", 180),
                ("潮風/第2巻 dup", 180),
                ("潮風/第1-2巻", 360),
                ("潮風/第3-4巻", 360),
                ("潮風/第3巻", 180),
            ]),
            &[],
            |_| false,
        );
        let of = |label: &str| {
            let b = works[0].books.iter().find(|b| b.label == label).unwrap();
            assert_eq!(b.kind, Kind::Alternate, "{label}");
            b.of.as_deref()
        };
        assert_eq!(of("第2巻 dup"), Some("潮風/第2巻"));
        assert_eq!(of("第1-2巻"), Some("潮風/第2巻"));
        // Going on after the pack would skip what the pack has after this.
        assert_eq!(of("第3巻"), None);
    }

    #[test]
    fn a_copy_is_read_once_the_others_are_left_out() {
        let mut works = resolve(
            &files(&[
                ("潮風/第1巻", 180),
                ("潮風/第2巻", 180),
                ("潮風/第2巻 別版", 180),
                ("潮風/第1-2巻", 360),
                ("潮風/第3巻", 180),
            ]),
            &[],
            |_| false,
        );
        let w = &mut works[0];
        let told = |w: &Work| -> Vec<(String, Kind, Option<String>)> {
            let books = w.books.iter();
            books
                .map(|b| (b.label.clone(), b.kind, b.of.clone()))
                .collect()
        };
        let all = told(w);
        settle(w);
        assert_eq!(told(w), all, "nothing was left out");

        w.books.retain(|b| b.path != "潮風/第2巻");
        settle(w);
        let row = |label: &str, kind, of: Option<&str>| (label.into(), kind, of.map(Into::into));
        assert_eq!(
            told(w),
            [
                row("第1巻", Kind::Volume, None),
                row("第2巻 別版", Kind::Volume, None),
                row("第3巻", Kind::Volume, None),
                row("第1-2巻", Kind::Alternate, Some("潮風/第2巻 別版")),
            ]
        );
        w.books.retain(|b| b.path.ends_with("-2巻"));
        settle(w);
        assert_eq!(told(w), [row("第1-2巻", Kind::Volume, None)]);
        assert_eq!(w.title, "潮風");
    }

    // ── nothing leaves the reading order without good reason ─────────────────

    /// The works, each with what is read one after the other.
    fn order(paths: &[(&str, usize)]) -> Vec<(String, Vec<String>)> {
        resolve(&files(paths), &[], |_| false)
            .into_iter()
            .map(|w| {
                let read = w.books.into_iter().filter(|b| b.kind != Kind::Alternate);
                (w.title, read.map(|b| b.label).collect())
            })
            .collect()
    }

    #[test]
    fn the_second_part_of_a_chapter_is_no_pack() {
        let of = |names: &[&str], pages: usize| {
            let paths: Vec<String> = names.iter().map(|n| format!("潮風/{n}")).collect();
            let paths: Vec<_> = paths.iter().map(|p| (p.as_str(), pages)).collect();
            order(&paths)
        };
        for names in [
            &[
                "第1話-1",
                "第1話-2",
                "第1話-3",
                "第2話-1",
                "第2話-2",
                "第2話-3",
                "第3話-1",
            ][..],
            &["第1巻-1", "第1巻-2", "第2巻-1", "第2巻-2"],
            &["vol.1-1", "vol.1-2", "vol.2-1", "vol.2-2"],
            &["1-1", "1-2", "1-3", "2-1", "2-2"],
            &["第1話・100%の恋", "第2話 雨", "第3話 坂"],
            &["第1話・2人の坂", "第2話 雨", "第3話 坂"],
        ] {
            assert_eq!(of(names, 20), [work("潮風", names)]);
        }
        for names in [
            &["9-1", "9-2", "10-1", "10-2", "11"][..],
            &["01-1", "01-2", "02-1", "02-2", "03-1", "03-2"],
            &["100-1", "100-2", "101-1"],
            &["第9話", "第10-1話", "第10-2話", "第11話"],
            &["第9話", "第10－1話", "第10－2話", "第11話"],
            &["第9話 雨", "第10-1話 坂", "第10-2話 灯り", "第11話 風"],
            &["9話", "10-1話", "10-2話", "11話"],
            &["第9話", "第10−1話", "第10−2話", "第11話"],
            &["第1-1話", "第2-1話", "第3-1話"],
            &["10-1", "11-1", "12-1"],
            &["01-01", "01-02", "02-01", "02-02", "03-03"],
            &["9-1", "9-10", "10-1", "10-9", "10-10", "10-11"],
            &["第9巻", "第10-1巻", "第10-2巻", "第11巻"],
            // Of these `第1-2話` runs forwards, which alone would make it a pack.
            &[
                "第1-1話",
                "第1-2話",
                "第1-3話",
                "第2-1話",
                "第2-2話",
                "第2-3話",
                "第3-1話",
            ],
            &[
                "第5-1話",
                "第5-2話",
                "第5-3話",
                "第6-1話",
                "第6-2話",
                "第6-3話",
            ],
        ] {
            assert_eq!(of(names, 20), [work("潮風", names)]);
        }
        // A pack is one because it has the pages.
        assert_eq!(
            order(&[("潮風/v01-03", 540), ("潮風/v02", 180), ("潮風/v04", 180)]),
            [work("潮風", &["v01-03", "v04"])]
        );
        assert_eq!(
            order(&[("潮風/v01-03", 180), ("潮風/v02", 180), ("潮風/v04", 180)]),
            [work("潮風", &["v01-03", "v02", "v04"])]
        );
    }

    #[test]
    fn a_number_and_a_dash_may_still_be_something_else() {
        assert_eq!(
            order(&[
                ("潮風/第1-2巻", 360),
                ("潮風/第1巻", 180),
                ("潮風/第2巻", 180),
                ("潮風/第3巻", 180)
            ]),
            [work("潮風", &["第1巻", "第2巻", "第3巻"])],
            "a pack of the first two"
        );
        for (paths, want) in [
            (
                ["サイボーグ009-1巻.zip", "サイボーグ009-2巻.zip"],
                "サイボーグ009: 1巻, 2巻",
            ),
            (
                ["モブサイコ100 第1-1話.zip", "モブサイコ100 第1-2話.zip"],
                "モブサイコ100: 第1-1話, 第1-2話",
            ),
            (["86/86-1.zip", "86/86-2.zip"], "86: 86-1, 86-2"),
            // Without another number before the dash that one is a name.
            (["ルート 66-1.zip", "ルート 66-2.zip"], "ルート 66: 1, 2"),
            (["ルート 66-9.zip", "ルート 66-67.zip"], "ルート 66: 9, 67"),
            (["雑誌 24-12.zip", "雑誌 25-1.zip"], "雑誌: 24-12, 25-1"),
            // The folder says what the title is.
            (
                ["潮風/潮風 12-1.zip", "潮風/潮風 12-2.zip"],
                "潮風: 12-1, 12-2",
            ),
            (["潮風/11.zip", "潮風/潮風 12-1.zip"], "潮風: 11, 12-1"),
            (
                ["潮風 (完結)/潮風 12-1.zip", "潮風 (完結)/潮風 12-2.zip"],
                "潮風: 12-1, 12-2",
            ),
            (
                ["ルート 66/ルート 66-1.zip", "ルート 66/ルート 66-2.zip"],
                "ルート 66: 1, 2",
            ),
        ] {
            assert_eq!(told(&paths), [want]);
        }
        let year: Vec<_> = (1..=12).map(|n| format!("雑誌 24-{n}.zip")).collect();
        let year = told(&year.iter().map(String::as_str).collect::<Vec<_>>());
        assert_eq!(year, ["雑誌 24: 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12"]);
    }

    #[test]
    fn a_magazine_goes_by_its_date() {
        let issues = [
            "2024-01-05",
            "2024-01-12",
            "2024-01-19",
            "2024-02-02",
            "2024-02-09",
        ];
        for name in ["雑誌/週刊潮 ", "雑誌/週刊潮/", "雑誌/週刊潮/週刊潮 "] {
            let paths: Vec<String> = issues.iter().map(|d| format!("{name}{d}")).collect();
            let paths: Vec<_> = paths.iter().map(|p| (p.as_str(), 400)).collect();
            assert_eq!(order(&paths), [work("週刊潮", &issues)], "{name}");
        }
        assert_eq!(
            c("潮風 2024-13-05").map(|c| c.1),
            Some("潮風 2024-13".into())
        );
    }

    #[test]
    fn halves_belong_to_the_volume_they_lie_in() {
        let two = work("潮風", &["第1巻", "第2巻"]);
        for (volume, halves) in [
            ("少年/潮風 第", ["上巻", "下巻"]),
            ("潮風/第", ["前編", "後編"]),
            ("潮風/第", ["灯り", "雨宿り 前編"]),
        ] {
            let paths: Vec<String> = (1..=2)
                .flat_map(|n| halves.map(|h| format!("{volume}{n}巻/{h}")))
                .collect();
            let paths: Vec<_> = paths.iter().map(|p| (p.as_str(), 90)).collect();
            assert_eq!(order(&paths), [two.clone()], "{volume} {halves:?}");
        }
        assert_eq!(
            order(&[
                ("潮風/第1巻/灯り", 30),
                ("潮風/第1巻/雨宿り 前編", 30),
                ("潮風/第1巻/雨宿り 後編", 30),
                ("潮風/第2巻", 90),
            ]),
            [two]
        );
        // As files they stay books of their own, one after the other.
        let volume = |names: &[&str]| FsDir {
            archives: names.iter().map(|n| n.to_string()).collect(),
            ..dir(vec![])
        };
        let node = |name: &str, inner: Vec<Node>| {
            Node::Folder(Box::new(FolderNode {
                name: name.into(),
                children: inner,
                thumb: None,
                thumbs: vec![],
                archive: false,
                pdf: false,
                has_metadata: false,
                metadata: None,
            }))
        };
        let halves = ["上巻.zip", "下巻.zip", "中巻.zip"];
        let volumes = ["潮風 第1巻", "潮風 第2巻"];
        let tree = vec![node(
            "少年",
            volumes
                .iter()
                .map(|v| node(v, halves.iter().map(|h| archive(h, 90)).collect()))
                .collect(),
        )];
        let fs = dir(vec![(
            "少年",
            dir(volumes.iter().map(|v| (*v, volume(&halves))).collect()),
        )]);
        let works = resolve(&fs, &tree, |_| false);
        assert_eq!(works.len(), 1);
        let labels: Vec<_> = works[0].books.iter().map(|b| b.label.as_str()).collect();
        assert_eq!(
            labels,
            [
                "第1巻 上巻",
                "第1巻 中巻",
                "第1巻 下巻",
                "第2巻 上巻",
                "第2巻 中巻",
                "第2巻 下巻"
            ]
        );
        assert!(works[0].books.iter().all(|b| b.kind != Kind::Alternate));
    }

    #[test]
    fn a_few_numbers_among_many_extras_are_a_work() {
        let extras = [
            ("少年/潮風/番外編", 180),
            ("少年/潮風/画集", 60),
            ("少年/潮風/特典", 20),
        ];
        let mut all = vec![("少年/潮風/01", 180), ("少年/潮風/02", 180)];
        all.extend(extras);
        assert_eq!(
            order(&all),
            [work("潮風", &["01", "02", "特典", "画集", "番外編"])]
        );
        assert_eq!(
            order(&[("少年/潮風/03 灯り", 180), ("少年/潮風/10 雨宿り", 180)]),
            [work("潮風", &["03 灯り", "10 雨宿り"])]
        );
        assert_eq!(
            order(&[("少年/潮風/01 灯り", 180)]),
            [work("潮風", &["01 灯り"])]
        );
        // A title that begins with a count, next to other titles.
        for title in ["100回目の告白", "第七夜", "7話で終わる恋", "007 灯り"] {
            let works = order(&[
                (&format!("少年/{title}"), 180),
                ("少年/夜更かし", 180),
                ("少年/潮風", 180),
            ]);
            assert_eq!(works.len(), 3, "{title}");
        }
        assert_eq!(
            order(&[("潮風/第1話", 20), ("潮風/番外編", 20), ("潮風/設定集", 20)]),
            [work("潮風", &["第1話", "番外編", "設定集"])]
        );
    }

    #[test]
    fn what_goes_with_a_volume_is_not_a_copy_of_it() {
        let works = resolve(
            &files(&[
                ("潮風/第5話", 20),
                ("潮風/第5話 - おまけ", 4),
                ("潮風/第6話", 20),
                ("潮風/第10話", 20),
                ("潮風/第10話 - おまけ", 4),
            ]),
            &[],
            |_| false,
        );
        assert!(works[0].books.iter().all(|b| b.kind != Kind::Alternate));
        assert_eq!(works[0].author, None);
        for extra in ["【番外編】", "(特典)", " - 雨宿り"] {
            // The last one could be an author, but not with half the pages.
            let pages = if extra.contains('-') { 90 } else { 180 };
            assert_eq!(
                order(&[
                    ("潮風/第1巻", 180),
                    ("潮風/第2巻", 180),
                    (&format!("潮風/第1巻{extra}"), pages),
                    (&format!("潮風/第2巻{extra}"), pages),
                ])[0]
                    .1
                    .len(),
                4,
                "{extra}"
            );
        }
        assert_eq!(
            order(&[
                ("潮風/第1巻", 180),
                ("潮風/第2巻", 180),
                ("潮風/設定資料集 限定版", 60),
                ("潮風/ドラマ台本 特装版", 60),
            ])[0]
                .1
                .len(),
            4
        );
        assert_eq!(
            order(&[
                ("潮風/第1巻", 180),
                ("潮風/第1巻 特装版", 200),
                ("潮風/第1巻 灯りの坂 特装版", 200),
            ])[0]
                .1
                .len(),
            2
        );
    }

    #[test]
    fn words_that_tell_copies_apart_occur_in_titles_too() {
        assert_eq!(
            order(&[
                ("少年/BOY 第1巻", 180),
                ("少年/BOY 第2巻", 180),
                ("少年/OLD BOY 第1巻", 180),
                ("少年/OLD BOY 第2巻", 180),
            ]),
            [
                work("BOY", &["第1巻", "第2巻"]),
                work("OLD BOY", &["第1巻", "第2巻"])
            ]
        );
        assert_eq!(
            order(&[("少年/キャット", 180), ("少年/コピーキャット", 180)]).len(),
            2
        );
        for copy in [
            "潮風_old",
            "潮風 (修正版)",
            "潮風のコピー",
            "潮風 コピー",
            "潮風高画質版",
        ] {
            let works = order(&[("少年/潮風", 180), (&format!("少年/{copy}"), 180)]);
            assert_eq!(works.len(), 1, "{copy}");
            assert_eq!(works[0].1.len(), 1, "{copy}");
        }
    }

    #[test]
    fn a_large_library_takes_no_time() {
        let names: Vec<String> = (0..4000)
            .map(|i| {
                let title: String = format!("{i:04}")
                    .bytes()
                    .map(|b| char::from_u32(0x3042 + u32::from(b)).unwrap())
                    .collect();
                format!("少年/作品{title} 修正版")
            })
            .collect();
        let fs = files(&names.iter().map(|n| (n.as_str(), 180)).collect::<Vec<_>>());
        let start = std::time::Instant::now();
        assert_eq!(resolve(&fs, &[], |_| false).len(), 4000);
        // Half a minute when every title was held against every other.
        assert!(start.elapsed().as_secs() < 5, "{:?}", start.elapsed());
        // Numbers that no longer grow by one.
        let huge = "潮風/1800000000000000001";
        let run = format!("{huge}-1800000000000009999");
        assert_eq!(order(&[(huge, 180), (&run, 180)]).len(), 1);
    }

    #[test]
    fn pages_lying_beside_the_volumes_are_not_lost() {
        for folder in ["第1-2巻", "第一部"] {
            let mut volume = files(&[("第1巻", 180), ("第2巻", 180)]);
            volume.files = (1..=5).map(|i| format!("{i:03}.jpg")).collect();
            let works = resolve(
                &dir(vec![(
                    "少年",
                    dir(vec![("潮風", dir(vec![(folder, volume)]))]),
                )]),
                &[],
                |_| false,
            );
            assert_eq!(works.len(), 1, "{folder}");
            let books = &works[0].books;
            assert_eq!(books.len(), 3, "{folder}");
            assert_eq!(books[0].path, format!("少年/潮風/{folder}"));
            assert_eq!(books[0].pages, 5);
        }
    }

    #[test]
    fn a_single_volume_is_called_what_its_folder_is() {
        assert_eq!(
            order(&[("少年/潮風/潮風 01", 180)]),
            [work("潮風", &["01"])]
        );
        assert_eq!(
            order(&[("潮風/第1話 灯りの坂", 20), ("潮風/番外編", 20)]),
            [work("潮風", &["第1話 灯りの坂", "番外編"])]
        );
    }

    #[test]
    fn the_last_volume_may_say_so_right_after_its_number() {
        for over in ["<完>", "＜完＞", "(完)", "（完）", "【完】", "[完]"] {
            let last = format!("潮風/02{over}");
            assert_eq!(
                order(&[("潮風/01", 180), (&last, 180), ("潮風/おまけ", 180)]),
                [work("潮風", &["01", &last["潮風/".len()..], "おまけ"])],
                "{over}"
            );
        }
        assert_eq!(counter("潮風<新装版>"), None);
    }

    #[test]
    fn a_volume_that_ends_the_work_is_a_volume_all_the_same() {
        for names in [
            &["第01巻", "第02巻", "第03巻 完結"][..],
            &["第1巻", "第2巻", "第3巻完結"],
            &["01巻", "02巻", "03巻 完結"],
            &["第1話 坂", "第2話 分かれ道", "第3話 雨"],
            &["08巻", "09巻", "10巻 完結"],
            &["1巻", "2巻", "3巻完結"],
            // There is no fourth, but no room for all of them either.
            &["1巻", "2巻", "3巻", "5巻 完結"],
        ] {
            let paths: Vec<_> = names.iter().map(|n| format!("潮風 {n}.zip")).collect();
            let paths: Vec<_> = paths.iter().map(String::as_str).collect();
            assert_eq!(told(&paths), [format!("潮風: {}", names.join(", "))]);
        }
        assert_eq!(
            told(&["潮風 第1巻 分冊版.zip", "潮風 第2巻 分冊版.zip"]),
            ["潮風: 第1巻, 第2巻"]
        );
        assert_eq!(
            told(&["潮風/9巻.zip", "潮風/潮風 10巻 完結.zip"]),
            ["潮風: 9巻, 10巻 完結"]
        );
        // The third is damaged.
        let all = [
            ("潮風/1巻", 180),
            ("潮風/2巻", 180),
            ("潮風/3巻", 1),
            ("潮風/4巻 完結", 180),
        ];
        assert_eq!(
            order(&all),
            [work("潮風", &["1巻", "2巻", "3巻", "4巻 完結"])]
        );
        // With the pages of all of them it is all of them.
        let all = [("潮風/1巻", 180), ("潮風/2巻", 180), ("潮風/3巻 完結", 540)];
        assert_eq!(order(&all), [work("潮風", &["3巻 完結"])]);
        // Here it is how many there are.
        for all in ["3巻完結", "全3巻 完結", "3巻分", "3巻 分"] {
            let c = counter(&format!("潮風 {all}")).unwrap();
            assert_eq!((c.from, c.to), (1.0, 3.0), "{all}");
        }
    }

    // ── folders that say nothing, titles that seem to count ──────────────────
    // ── folders that say nothing, titles that seem to count ──────────────────

    /// The works as `[author] title: book, book`. A path that ends with a slash
    /// is an empty folder.
    fn told(paths: &[&str]) -> Vec<String> {
        let book = |p: &&str| match p.strip_suffix('/') {
            Some(empty) => (empty.to_string(), 0),
            None => (p.to_string(), 180),
        };
        let (fs, tree) = library(&paths.iter().map(book).collect::<Vec<_>>());
        let mut all: Vec<_> = resolve(&fs, &tree, |_| false)
            .into_iter()
            .map(|w| {
                let by = w.author.map_or(String::new(), |a| format!("[{a}] "));
                let books: Vec<_> = w.books.into_iter().map(|b| b.label).collect();
                format!("{by}{}: {}", w.title, books.join(", "))
            })
            .collect();
        all.sort();
        all
    }

    #[test]
    fn a_folder_with_nothing_to_read_in_it_changes_nothing() {
        let volumes = ["潮風/第1巻/第1話", "潮風/第2巻/第1話"];
        for empty in [
            "潮風/第1巻/空/",
            "潮風/第1巻/空/中/奥/",
            "潮風/第2巻/第2話/",
            "潮風/第3巻/",
            "潮風/第1巻/第1話/空/",
            "潮風/空/",
            "空/中/",
        ] {
            let paths = [volumes[0], volumes[1], empty];
            assert_eq!(told(&paths), ["潮風: 第1巻, 第2巻"], "{empty}");
        }
        assert_eq!(told(&["短編A/scan", "短編A/空/"]), ["短編A: 短編A"]);
        assert_eq!(
            told(&["潮風/第1巻/第1話.zip", "潮風/第2巻", "潮風/第1巻/空/"]),
            told(&["潮風/第1巻/第1話.zip", "潮風/第2巻"])
        );
        assert_eq!(told(&["空/中/", "何もない/"]), [""; 0]);
    }

    #[test]
    fn a_folder_that_only_wraps_another_is_no_title() {
        for (paths, want) in [
            (&["短編A/本"][..], "短編A: 短編A"),
            (&["短編A/scan"], "短編A: 短編A"),
            (&["短編A/Scans (2)"], "短編A: 短編A"),
            (&["短編A/スキャン画像"], "短編A: 短編A"),
            (&["短編A/新しいフォルダー/jpg_1200px"], "短編A: 短編A"),
            (&["短編A/短編A"], "短編A: 短編A"),
            (&["作者/短編A/scan"], "短編A: 短編A"),
            (&["[春野] 短編A/data"], "[春野] 短編A: 短編A"),
            (&["潮風/data/第1巻"], "潮風: 第1巻"),
            (&["潮風/data/第1巻.zip"], "潮風: 第1巻"),
            (
                &["潮風/data/第1巻", "潮風/data/第2巻"],
                "潮風: 第1巻, 第2巻",
            ),
            (
                &["潮風/scan/本/第1巻/jpg", "潮風/scan/本/第2巻/jpg"],
                "潮風: 第1巻, 第2巻",
            ),
            (
                &["潮風/第1巻/第1巻", "潮風/第2巻/第2巻"],
                "潮風: 第1巻, 第2巻",
            ),
            (
                &["潮風/第1話/scan", "潮風/第2話/scan"],
                "潮風: 第1話, 第2話",
            ),
            (
                &["潮風/第1話/雨宿り", "潮風/第2話/始まりの朝"],
                "潮風: 第1話, 第2話",
            ),
            (
                &["潮風 第1巻/scan", "潮風 第2巻/scan"],
                "潮風: 第1巻, 第2巻",
            ),
        ] {
            assert_eq!(told(paths), [want], "{paths:?}");
        }
    }

    /// `作者/作品` looks just like `作品/本`: only the names tell them apart.
    #[test]
    fn the_inner_folder_is_the_title_where_it_says_more() {
        for (paths, want) in [
            (&["冬木/潮風"][..], &["潮風: 潮風"][..]),
            (&["冬木/潮風/第1巻"], &["潮風: 第1巻"]),
            (&["冬木/orange"], &["orange: orange"]),
            (&["冬木/ソラニン/第1巻"], &["ソラニン: 第1巻"]),
            (&["冬木/本の虫"], &["本の虫: 本の虫"]),
            (&["冬木/Scandal"], &["Scandal: Scandal"]),
            // Neither a year nor the number of an event is called what lies in it.
            (&["2024/潮風"], &["潮風: 潮風"]),
            (&["第101回/潮風"], &["潮風: 潮風"]),
            // A number is a volume.
            (&["潮風/第1巻"], &["潮風: 第1巻"]),
            (&["潮風/01"], &["潮風: 01"]),
            // Only the inner one has the title.
            (&["2024/01/潮風 01"], &["潮風: 01"]),
            (&["第1巻/潮風 第1巻"], &["潮風: 第1巻"]),
            (
                &["冬木/第三章の女/第三章の女 第1話"],
                &["第三章の女: 第1話"],
            ),
            (
                &["2024/年鑑 2024/第1巻", "2024/年鑑 2024/第2巻"],
                &["年鑑 2024: 第1巻, 第2巻"],
            ),
            // A shelf may be called by a number of volumes.
            (
                &["10巻以上/潮風/潮風 01.zip", "10巻以上/潮風/潮風 02.zip"],
                &["潮風: 01, 02"],
            ),
            (&["10巻以上/潮風/01", "10巻以上/潮風/02"], &["潮風: 01, 02"]),
            (
                &["vol1/冬木/潮風/第1話", "vol1/冬木/潮風/第2話"],
                &["潮風: 第1話, 第2話"],
            ),
            // There is more than what the folder wraps.
            (&["冬木/本", "冬木/潮風"], &["本: 本", "潮風: 潮風"]),
        ] {
            assert_eq!(told(paths), want, "{paths:?}");
        }
    }

    #[test]
    fn past_a_wrapper_paths_are_those_on_disk() {
        let read = |paths: &[(&str, usize)]| {
            let w = resolve(&files(paths), &[], |_| false).remove(0);
            let b = &w.books[0];
            let parts: Vec<_> = b.parts.iter().map(|p| p.path.clone()).collect();
            (w.title, w.folder, b.path.clone(), b.cover.clone(), parts)
        };
        let of = |title: &str, folder: &str, path: &str, part: &str| {
            let cover = format!("{part}/001.jpg");
            let [title, folder, path] = [title, folder, path].map(str::to_string);
            (title, folder, path, cover, vec![part.to_string()])
        };
        assert_eq!(
            read(&[("作者/短編A/scan", 3)]),
            of("短編A", "作者", "作者/短編A/scan", "作者/短編A/scan")
        );
        assert_eq!(
            read(&[("潮風/data/第1巻", 3)]),
            of("潮風", "", "潮風/data/第1巻", "潮風/data/第1巻")
        );
        // A volume keeps the path that reading positions know it by.
        assert_eq!(
            read(&[("潮風/第1巻/scan", 3)]),
            of("潮風", "", "潮風/第1巻", "潮風/第1巻/scan")
        );
        // Works lie side by side in the folder that has a name, so that they
        // are one where they are the same.
        assert_eq!(
            told(&["冬木/漫画/潮風 第1巻", "冬木/漫画/[冬木] 潮風/第2巻"]),
            ["[冬木] 潮風: 第1巻, 第2巻"]
        );
        let paths = [("冬木/漫画/潮風/第1巻", 3), ("冬木/漫画/短編A", 3)];
        let works = resolve(&files(&paths), &[], |_| false);
        assert_eq!(works.len(), 2);
        assert!(works.iter().all(|w| w.folder == "冬木"));
    }

    #[test]
    fn a_title_may_begin_with_a_count() {
        for title in [
            "2001夜物語",
            "千一夜物語",
            "第七夜",
            "48幕の秘密",
            "第三章の女",
            "7話で終わる恋",
            "一話完結",
            "8回目のプロポーズ",
            "第8回目のプロポーズ",
        ] {
            let pair = |a: &str, b: &str| {
                let paths = [a, b].map(|n| format!("{title}{n}"));
                told(&paths.each_ref().map(String::as_str))
            };
            for (a, b) in [
                (" 1巻", " 2巻"),
                (" 第1巻", " 第2巻"),
                ("_第01巻.zip", "_第02巻.zip"),
                (" 01.zip", " 02.zip"),
                (" 上巻", " 下巻"),
                ("/第1巻", "/第2巻"),
            ] {
                let label = |s: &str| strip_archive_suffix(s)[1..].to_string();
                let want = format!("{title}: {}, {}", label(a), label(b));
                assert_eq!(pair(a, b), [want], "{title}{a}");
            }
            // Alone, by its author, and among other books.
            assert_eq!(told(&[&format!("{title} 1巻")]), [format!("{title}: 1巻")]);
            assert_eq!(
                told(&[&format!("[春野] {title} 1巻.zip")]),
                [format!("[春野] {title}: 1巻")]
            );
            assert_eq!(
                told(&[&format!("[春野] {title}.zip"), "潮風.zip"]),
                [format!("[春野] {title}: {title}"), "潮風: 潮風".to_string()]
            );
            let beside = told(&[&format!("春野/{title} 1巻"), "春野/潮風", "春野/短編A"]);
            assert!(beside.contains(&format!("{title}: 1巻")), "{beside:?}");
            assert_eq!(beside.len(), 3, "{beside:?}");
        }
        // A bare number counts once there is another, as in every other title.
        for title in ["潮風", "千一夜物語", "2001夜物語"] {
            let names = [1, 2].map(|n| format!("{title} {n}"));
            assert_eq!(told(&[&names[0]]), [format!("{title} 1: {title} 1")]);
            assert_eq!(told(&[&names[0], &names[1]]), [format!("{title}: 1, 2")]);
        }
        for (paths, want) in [
            (
                &["100話物語 1巻", "100話物語 2巻"][..],
                "100話物語: 1巻, 2巻",
            ),
            (
                &["100話物語 01.zip", "100話物語 02.zip"],
                "100話物語: 01, 02",
            ),
            // Below the name of the author.
            (&["春野/2001夜物語.zip"], "2001夜物語: 2001夜物語"),
            (
                &["春野/2001夜物語.zip", "春野/2001夜物語 2.zip"],
                "2001夜物語: 2001夜物語, 2",
            ),
            (
                &["春野/2001夜物語 1巻.zip", "春野/2001夜物語 2巻.zip"],
                "2001夜物語: 1巻, 2巻",
            ),
        ] {
            assert_eq!(told(paths), [want]);
        }
    }

    #[test]
    fn a_chapter_that_goes_on_after_its_count_is_still_a_chapter() {
        for name in [
            "第1話 はじまり",
            "第1話はじまり",
            "第1話のぞみ",
            "1話",
            "12話「題」",
            "第三幕",
            "第三幕 夜の部",
            "第1章 第1話",
            "第1夜-1",
            "第1夜 前編",
            "第3話 2人の約束",
            "第1話 v2",
        ] {
            let (kind, prefix, label) = c(name).unwrap();
            assert_eq!((kind, prefix.as_str()), (Kind::Chapter, ""), "{name}");
            assert_eq!(label, name);
        }
        // One after the other, they count whatever they are called.
        for names in [
            ["第1章の女", "第2章の男", "第3章の家"],
            [
                "第1章旅立ち編 第1巻",
                "第2章帰郷編 第1巻",
                "第3章再会編 第1巻",
            ],
            ["第1話はじまり 前編", "第1話はじまり 後編", "第2話"],
            // Some are missing, some come in a pack.
            ["第1話", "第3話の風", "第5話"],
            ["第1話の坂", "第3話の風", "第5話の海"],
            ["第1-2話", "第3話の風", "第4-5話"],
        ] {
            let paths = names.map(|n| format!("潮風/{n}"));
            assert_eq!(
                told(&paths.each_ref().map(String::as_str)),
                [format!("潮風: {}", names.join(", "))]
            );
        }
        // The first is there before the second.
        assert_eq!(told(&["潮風/第1話の坂.zip"]), ["潮風: 第1話の坂"]);
        assert_eq!(
            told(&["潮風/1回戦.zip", "潮風/2回戦.zip", "潮風/4回戦.zip"]),
            ["潮風: 1回, 2回, 4回"]
        );
    }

    #[test]
    fn chapters_packed_one_by_one_stay_in_their_volume() {
        for empty in ["潮風/第1巻/空/", "潮風/第3巻/"] {
            let paths = [
                "潮風/第1巻/第1話.zip",
                "潮風/第1巻/第2話.zip",
                "潮風/第2巻/第3話.zip",
                "潮風/第3巻.zip",
                empty,
            ];
            let want = "潮風: 第1巻 第1話, 第1巻 第2話, 第2巻 第3話, 第3巻";
            assert_eq!(told(&paths), [want]);
        }
    }

    #[test]
    fn a_folder_around_a_single_volume_is_no_work() {
        let both = |folder: &str, file: &str| {
            [1, 2].map(|n| {
                let name = |s: &str| s.replace('N', &n.to_string());
                format!("潮風/{}/{}", name(folder), name(file))
            })
        };
        let mut wrong = Vec::new();
        for (folder, file, want) in [
            ("第N巻", "潮風 第N巻.zip", "第1巻, 第2巻"),
            ("v0N", "潮風 v0N.cbz", "v01, v02"),
            ("第N巻", "第N巻.zip", "第1巻, 第2巻"),
            ("第N章", "第N話.zip", "第1話, 第2話"),
            ("第N巻", "潮風 第N巻.pdf", "第1巻, 第2巻"),
            ("0N", "0N.zip", "01, 02"),
            ("潮風 0N", "潮風 0N.zip", "01, 02"),
            ("第N話", "潮風 第N話.zip", "第1話, 第2話"),
            ("第N巻", "潮風 第N巻", "第1巻, 第2巻"),
        ] {
            let paths = both(folder, file);
            let got = told(&paths.each_ref().map(String::as_str));
            if got != [format!("潮風: {want}")] {
                wrong.push(format!("{folder}/{file} -> {got:?}"));
            }
        }
        // The fourth came in a folder of its own.
        let got = told(&["潮風/潮風 第3巻.zip", "潮風/第4巻/潮風 第4巻.zip"]);
        if got != ["潮風: 第3巻, 第4巻"] {
            wrong.push(format!("mixed -> {got:?}"));
        }
        // With a loose cover beside each file.
        let mut paths: Vec<(String, usize)> = Vec::new();
        for n in [1, 2] {
            paths.push((format!("潮風/第{n}巻"), 1));
            paths.push((format!("潮風/第{n}巻/潮風 第{n}巻.zip"), 180));
        }
        let want = [1, 2].map(|n| format!("潮風/第{n}巻/潮風 第{n}巻.zip"));
        let got = read_in(&paths);
        if got != [("潮風".to_string(), want.to_vec())] {
            wrong.push(format!("covers -> {got:?}"));
        }
        assert!(wrong.is_empty(), "{}", wrong.join("\n"));
        // The number is not that of the folder: a work in a series of them.
        assert_eq!(
            told(&["潮風/第1部/第3巻.zip", "潮風/第2部/第4巻.zip"]).len(),
            1
        );
        assert_eq!(
            told(&["棚/01 潮風/潮風 第3巻.zip", "棚/02 坂/坂 第1巻.zip"]).len(),
            2
        );
        // What goes with a volume, or a second copy, does not take it away.
        let volumes = [1, 2, 3].map(|n| format!("潮風/第{n}巻/潮風 第{n}巻.epub"));
        for (other, want) in [
            ("おまけ.zip", "潮風: 第1巻, 第2巻, 第2巻 おまけ, 第3巻"),
            ("潮風 第2巻.pdf", "潮風: 第1巻, 第2巻, 第3巻, 第2巻 別版"),
        ] {
            let other = format!("潮風/第2巻/{other}");
            assert_eq!(
                told(&[&volumes[0], &volumes[1], &other, &volumes[2]]),
                [want]
            );
        }
        // Titles that end in a number, or are one.
        for (paths, want) in [
            (
                &[
                    "春野/潮風/第1巻.zip",
                    "春野/潮風/第2巻.zip",
                    "春野/潮風2/潮風2.zip",
                ][..],
                &["潮風2: 潮風2", "潮風: 第1巻, 第2巻"][..],
            ),
            (&["春野/潮風2/第2巻.zip"], &["潮風2: 第2巻"]),
            (
                &["春野/86/86.zip", "春野/1984/1984.zip", "春野/坂.zip"],
                &["1984: 1984", "86: 86", "坂: 坂"],
            ),
            (&["春野/3冊の本/3冊の本.zip"], &["3冊の本: 3冊の本"]),
            (
                &["春野/第七夜/第七夜.zip", "春野/坂.zip"],
                &["坂: 坂", "第七夜: 第七夜"],
            ),
            // The first part is not the first volume.
            (
                &["潮風/第1部/第1巻.zip", "潮風/第1巻.zip"],
                &["潮風: 第1巻, 第1部 第1巻"],
            ),
            (&["潮風/1/1.zip", "潮風/2/2.zip"], &["潮風: 1, 2"]),
            (
                &["潮風/1/1.zip", "潮風/2/2.zip", "潮風/5/5.zip"],
                &["潮風: 1, 2, 5"],
            ),
            // Without the volume there is nothing to wrap.
            (
                &["潮風/第1巻/おまけ.zip", "潮風/第2巻/潮風 第2巻.zip"],
                &["潮風: 第1巻 おまけ, 第2巻"],
            ),
        ] {
            assert_eq!(told(paths), want);
        }
        // Each in a folder called like it: there are others of that title.
        for shelf in ["", "春野/", "春野/潮風/", "春野/潮風 (完結)/"] {
            for name in [
                "潮風 0N",
                "潮風 (N)",
                "潮風（N）",
                "潮風_0N",
                "潮風N",
                "潮風 第N話",
                "潮風 N話",
                "潮風 第N巻",
                "潮風 第N夜",
                "潮風 #N",
                "[春野] 潮風 0N",
                "潮風 0N (DL版)",
            ] {
                let path = |n: &str| {
                    let name = name.replace('N', n);
                    format!("{shelf}{name}/{name}.zip")
                };
                let paths = ["1", "2", "3"].map(path);
                let found = read_in(&paths.each_ref().map(|p| (p.clone(), 180)));
                assert_eq!(
                    found,
                    [("潮風".to_string(), paths.to_vec())],
                    "{shelf}{name}"
                );
            }
        }
    }

    #[test]
    fn what_goes_with_a_volume_stays_next_to_it() {
        for (volume, extra) in [
            ("潮風/第N巻", "潮風/第N巻/おまけ.zip"),
            ("潮風/第N巻", "潮風/第N巻/特典.pdf"),
            ("潮風/第N巻/潮風 第N巻.epub", "潮風/第N巻/おまけ.zip"),
            ("潮風/第N巻/潮風 第N巻", "潮風/第N巻/おまけ"),
            // Whatever they sort like.
            ("雨/第N巻/雨 第N巻.zip", "雨/第N巻/おまけ.zip"),
            ("銀河/Vol.N/銀河 Vol.N.zip", "銀河/Vol.N/おまけ.zip"),
            ("潮風/0N/潮風 0N.zip", "潮風/0N/おまけ.zip"),
            ("潮風/第N巻/第N巻 第1話.zip", "潮風/第N巻/おまけ.zip"),
            // The pages lie in the folder itself.
            ("潮風/0N", "潮風/0N/おまけ"),
            ("潮風/第N話", "潮風/第N話/おまけ.zip"),
            ("潮風/(N)", "潮風/(N)/特典"),
            // The volume says the title, or its folder does.
            (
                "潮風 (完結)/第N巻/潮風 第N巻.zip",
                "潮風 (完結)/第N巻/おまけ.zip",
            ),
            ("春野/潮風 第N巻/0N.zip", "春野/潮風 第N巻/おまけ.zip"),
            ("潮風/第N巻/潮風 第N巻.zip", "潮風/第N巻/おまけ1.zip"),
            ("潮風/第N巻/潮風 第N巻.zip", "潮風/第N巻/カバー裏"),
        ] {
            let nth = |s: &str, n: &str| s.replace('N', n);
            let of = |n: &str| [(nth(volume, n), 180), (nth(extra, n), 10)];
            let all = [of("1"), of("2")].concat();
            let want: Vec<_> = all.iter().map(|(p, _)| p.clone()).collect();
            let found: Vec<_> = read_in(&all).into_iter().map(|(_, books)| books).collect();
            assert_eq!(found, [want], "{extra}");
        }
    }

    #[test]
    fn a_word_in_the_name_of_a_chapter_makes_it_no_extra() {
        for names in [
            &[
                "Shiokaze/v01 c001 A Special Day.zip",
                "Shiokaze/v01 c002 Rain.zip",
            ][..],
            &["潮風/v01/c001.zip", "潮風/v01/c002 A Special Day.zip"],
            &["潮風/第1巻/001 番外地.zip", "潮風/第1巻/002.zip"],
            &[
                "潮風/第1巻/第1話 (おまけ漫画付き).zip",
                "潮風/第1巻/第2話.zip",
            ],
            &["潮風/第1巻/第一話 特別な夜.zip", "潮風/第1巻/第二話.zip"],
            &["潮風/第1巻 上 特典付き.zip", "潮風/第1巻 下.zip"],
            &["潮風/第1巻 上 (特典付き).zip", "潮風/第1巻 下.zip"],
            &["潮風/第1巻 前編 おまけ付き.zip", "潮風/第1巻 後編.zip"],
            &["潮風/第1-1話 おまけ付き.zip", "潮風/第1-2話.zip"],
            &[
                "潮風 v3 (完)/c005 A Special Day.zip",
                "潮風 v3 (完)/c006 坂.zip",
            ],
        ] {
            let all: Vec<_> = names.iter().map(|n| (n.to_string(), 20)).collect();
            let found: Vec<_> = read_in(&all).into_iter().map(|(_, books)| books).collect();
            assert_eq!(found, [names], "{names:?}");
        }
    }

    #[test]
    fn a_folder_around_a_volume_says_what_it_is_of() {
        for (paths, want) in [
            (
                &[
                    "春野/潮風 第1巻/01.zip",
                    "春野/潮風 第2巻/02.zip",
                    "春野/坂 第1巻/01.zip",
                    "春野/坂 第2巻/02.zip",
                ][..],
                &["坂: 01, 02", "潮風: 01, 02"][..],
            ),
            (
                &["潮風 第1巻/第1巻.zip", "潮風 第2巻/第2巻.zip"],
                &["潮風: 第1巻, 第2巻"],
            ),
            // Next to one that is named in another way.
            (
                &["春野/潮風 1/潮風 1.zip", "春野/潮風 第2巻/潮風 第2巻.zip"],
                &["潮風: 1, 第2巻"],
            ),
            (
                &["春野/潮風.zip", "春野/潮風2/潮風2.zip"],
                &["潮風: 潮風, 2"],
            ),
            (
                &["潮風/01/01.zip", "潮風/02/02.zip", "潮風/20/20.zip"],
                &["潮風: 01, 02, 20"],
            ),
            (
                &[
                    "春野/潮風/第1巻.zip",
                    "春野/潮風/第2巻.zip",
                    "春野/潮風2/潮風2.zip",
                ],
                &["潮風2: 潮風2", "潮風: 第1巻, 第2巻"],
            ),
            (
                &["外伝 第1巻/外伝 第1巻.zip", "外伝 第2巻/外伝 第2巻.zip"],
                &["外伝: 第1巻, 第2巻"],
            ),
            (
                &[
                    "カバーガール/第1巻/カバーガール 第1巻.zip",
                    "カバーガール/第2巻/カバーガール 第2巻.zip",
                ],
                &["カバーガール: 第1巻, 第2巻"],
            ),
            (
                &[
                    "潮風/外伝/第1巻/外伝 第1巻.zip",
                    "潮風/外伝/第2巻/外伝 第2巻.zip",
                ],
                &["外伝: 第1巻, 第2巻"],
            ),
            (
                &[
                    "2001夜物語 1/2001夜物語 1.zip",
                    "2001夜物語 2/2001夜物語 2.zip",
                ],
                &["2001夜物語: 1, 2"],
            ),
            (
                &[
                    "春野/[春野] 2001夜物語 1/[春野] 2001夜物語 1.zip",
                    "春野/[春野] 2001夜物語 2/[春野] 2001夜物語 2.zip",
                ],
                &["[春野] 2001夜物語: 1, 2"],
            ),
            // What goes with it may be called like it, or count something else.
            (
                &[
                    "潮風/潮風 1/潮風 1.zip",
                    "潮風/潮風 1/潮風 1 おまけ.zip",
                    "潮風/潮風 2/潮風 2.zip",
                    "潮風/潮風 2/潮風 2 おまけ.zip",
                ],
                &["潮風: 1, 1 潮風 1 おまけ, 2, 2 潮風 2 おまけ"],
            ),
            (
                &[
                    "潮風/第1巻/潮風 第1巻.zip",
                    "潮風/第1巻/10周年記念特典.zip",
                    "潮風/第2巻/潮風 第2巻.zip",
                    "潮風/第2巻/番外編 第1話.zip",
                ],
                &["潮風: 第1巻, 第1巻 10周年記念特典, 第2巻, 第2巻 番外編 第1話"],
            ),
            (
                &[
                    "春野/20世紀の坂 01/20世紀の坂 01.zip",
                    "春野/20世紀の坂 01/20世紀の坂 特典.zip",
                    "春野/20世紀の坂 02/20世紀の坂 02.zip",
                ],
                &["20世紀の坂: 01, 01 20世紀の坂 特典, 02"],
            ),
            (
                &[
                    "潮風/Vol.1/潮風 Vol.1 特典付き.zip",
                    "潮風/Vol.1/おまけ1.zip",
                    "潮風/Vol.2/潮風 Vol.2.zip",
                ],
                &["潮風: Vol.1 特典付き, Vol.1 おまけ1, Vol.2"],
            ),
            (
                &["07-GHOST/07-GHOST.zip", "07-GHOST/表紙.zip"],
                &["07-GHOST: 07-GHOST, 表紙"],
            ),
            // It says no title.
            (
                &["潮風/新装版 第1巻/第1巻.zip", "潮風/新装版 第2巻/第2巻.zip"],
                &["潮風: 第1巻, 第2巻"],
            ),
            (
                &[
                    "潮風/(一般コミック) 第1巻/01.zip",
                    "潮風/(一般コミック) 第2巻/02.zip",
                    "潮風/03.zip",
                ],
                &["潮風: 01, 02, 03"],
            ),
            (
                &["潮風/1期1巻/01.zip", "潮風/1期2巻/02.zip"],
                &["潮風: 01, 02"],
            ),
            (
                &["春野/No.6 第1巻/01.zip", "春野/No.6 第2巻/02.zip"],
                &["No.6: 01, 02"],
            ),
            (
                &["潮風/Book 1/1.epub", "潮風/Book 2/2.epub", "潮風/3.epub"],
                &["潮風: 1, 2, 3"],
            ),
            (
                &["潮風/単行本 第1巻/第1巻.zip", "潮風/単行本 第2巻/第2巻.zip"],
                &["潮風: 第1巻, 第2巻"],
            ),
            // Or less than the folder around it.
            (
                &[
                    "潮風 新装版/潮風 第1巻/01.zip",
                    "潮風 新装版/潮風 第2巻/02.zip",
                ],
                &["潮風 新装版: 01, 02"],
            ),
            (
                &[
                    "潮風 (2019)/潮風 第1巻/01.zip",
                    "潮風 (2019)/潮風 第2巻/02.zip",
                    "潮風 (2019)/03.zip",
                ],
                &["潮風 (2019): 01, 02, 03"],
            ),
            (
                &[
                    "潮風/潮風 (2019) 第1巻/01.zip",
                    "潮風/潮風 (2019) 第2巻/02.zip",
                    "潮風/潮風 第3巻.zip",
                ],
                &["潮風: 01, 02, 第3巻"],
            ),
            // What follows without a number of the same kind is another.
            (
                &[
                    "春野/潮風 上.zip",
                    "春野/潮風 下.zip",
                    "春野/潮風2/潮風2.zip",
                ],
                &["潮風2: 潮風2", "潮風: 上, 下"],
            ),
        ] {
            assert_eq!(told(paths), want);
        }
    }

    #[test]
    fn a_volume_or_part_of_few_letters_is_no_title() {
        for name in [
            "潮風/vN/第M話.zip",
            "潮風/vN 第M話.zip",
            "潮風vN 第M話.zip",
            "潮風/潮風vN/第M話.zip",
            "潮風/N部/第M話.zip",
            "潮風/N部 第M話.zip",
            "潮風 N部 第M話.zip",
            "潮風/上巻/第M話.zip",
        ] {
            let path = |(n, m): (&str, &str)| (name.replace('N', n).replace('M', m), 20);
            for volumes in [&["1", "1", "2"][..], &["1", "1"]] {
                let all: Vec<_> = volumes.iter().copied().zip(["1", "2", "3"]).collect();
                let all: Vec<_> = all.into_iter().map(path).collect();
                let want = all.iter().map(|(p, _)| p.clone()).collect();
                assert_eq!(read_in(&all), [("潮風".to_string(), want)], "{name}");
            }
        }
        // Folders of pages, an archive and pages of its own next to each other.
        let mixed = [
            ("潮風/v1/第1話.zip", 20),
            ("潮風/v2", 180),
            ("潮風/v3.zip", 180),
        ];
        let mixed = mixed.map(|(p, n)| (p.to_string(), n));
        let want = mixed.each_ref().map(|(p, _)| p.clone()).to_vec();
        assert_eq!(read_in(&mixed), [("潮風".to_string(), want)]);
        // These are called that.
        for (paths, want) in [
            (
                &["ダンガンV3 第1話.zip", "ダンガンV3 第2話.zip"][..],
                &["ダンガンV3: 第1話, 第2話"][..],
            ),
            (&["V6 第1話.zip", "V6 第2話.zip"], &["V6: 第1話, 第2話"]),
            (
                &["潮風 第1話.zip", "潮風 第2話.zip", "潮風 2部 第1話.zip"],
                &["潮風 2部: 第1話", "潮風: 第1話, 第2話"],
            ),
            (
                &[
                    "潮風/第1話.zip",
                    "潮風/第2話.zip",
                    "潮風/2部 第1話.zip",
                    "潮風/2部 第2話.zip",
                ],
                &["潮風 2部: 第1話, 第2話", "潮風: 第1話, 第2話"],
            ),
            (
                &["ダンガンV3/第1話.zip", "ダンガンV3/第2話.zip"],
                &["ダンガンV3: 第1話, 第2話"],
            ),
            (&["V6/第1話.zip", "V6/第2話.zip"], &["V6: 第1話, 第2話"]),
            (
                &["春野/V6/V6 第1話.zip", "春野/V6/V6 第2話.zip"],
                &["V6: 第1話, 第2話"],
            ),
            // Unless a volume follows, or nobody would write it like that.
            (
                &["ダンガンV3 01/第1話.zip", "ダンガンV3 02/第2話.zip"],
                &["ダンガン: V3 01 第1話, V3 02 第2話"],
            ),
            (
                &["ダンガンV3 02/02.zip", "ダンガンV3 03/03.zip"],
                &["ダンガン: V3 02 02, V3 03 03"],
            ),
            (
                &["潮風 V02/第3話.zip", "潮風 V02/第4話.zip"],
                &["潮風: V02 第3話, V02 第4話"],
            ),
            // But not a first one in a folder that is.
            (
                &["潮風/V1/第1話.zip", "潮風/V1/第2話.zip"],
                &["潮風: V1 第1話, V1 第2話"],
            ),
            (
                &["潮風/V1 第1話.zip", "潮風/V1 第2話.zip"],
                &["潮風: V1 第1話, V1 第2話"],
            ),
        ] {
            assert_eq!(told(paths), want);
        }
    }

    #[test]
    fn chapters_that_name_their_volume_stay_in_it() {
        for (volume, chapter) in [
            ("N巻", "潮風 N巻 第M話"),
            ("v0N", "v0N 第M話"),
            ("第N巻", "第N巻 第M話"),
            ("潮風 第N巻", "潮風 第N巻 M話"),
        ] {
            let name = |s: &str, n: usize, m: usize| {
                s.replace('N', &n.to_string()).replace('M', &m.to_string())
            };
            let chapters = [(1, 1), (1, 2), (2, 3), (2, 4)];
            let paths = chapters
                .map(|(n, m)| format!("潮風/{}/{}", name(volume, n, m), name(chapter, n, m)));
            let want = [1, 2]
                .map(|n| format!("潮風/{}", name(volume, n, 0)))
                .to_vec();
            let of = |ending: &str| paths.each_ref().map(|p| (format!("{p}{ending}"), 20));
            assert_eq!(read_in(&of("")), [("潮風".to_string(), want)], "{chapter}");
            // Packed one by one each is a book, in the same order.
            let packed = of(".zip");
            let want = packed.each_ref().map(|(p, _)| p.clone()).to_vec();
            assert_eq!(read_in(&packed), [("潮風".to_string(), want)], "{chapter}");
            // All of a volume in one archive.
            let inner = |m| archive(&name(chapter, 1, m), 2);
            assert_eq!(inside(vec![inner(1), inner(2)]).1.len(), 2, "{chapter}");
        }
    }

    #[test]
    fn the_volume_comes_before_the_chapter() {
        for (first, second) in [
            ("v01/第N話", "v02/第N話"),
            ("1巻/第N話", "2巻/第N話"),
            ("第1巻/第N話", "第2巻/第N話"),
            ("1巻/潮風 第N話", "2巻/潮風 第N話"),
            ("潮風 1巻/第N話", "潮風 2巻/第N話"),
            ("vol.1/第N話", "vol.2/第N話"),
            ("1巻/N話", "2巻/N話"),
            ("v01/c00N", "v02/c00N"),
            ("潮風 v01 第N話", "潮風 v02 第N話"),
            ("潮風 1巻 第N話", "潮風 2巻 第N話"),
            ("潮風 1巻第N話", "潮風 2巻第N話"),
        ] {
            let paths = [(first, 1), (first, 2), (second, 3), (second, 4)]
                .map(|(name, n)| (format!("潮風/{name}.zip").replace('N', &n.to_string()), 20));
            let want = paths.each_ref().map(|(p, _)| p.clone()).to_vec();
            assert_eq!(read_in(&paths), [("潮風".to_string(), want)], "{first}");
        }
        // A number in front of the chapter's may belong to the title.
        for title in [
            "3冊の本",
            "潮風2",
            "2001夜物語",
            "ダンガンV3",
            "V6",
            "潮風 2部",
        ] {
            let c = c(&format!("{title} 第1話"));
            assert_eq!(c, some(Kind::Chapter, title, "第1話"));
        }
    }

    #[test]
    fn a_number_at_the_end_may_belong_to_the_title() {
        for name in ["モブサイコ100", "ゴルゴ13"] {
            for path in [name.to_string(), format!("{name}.zip")] {
                assert_eq!(told(&[&path]), [format!("{name}: {name}")]);
                let paths = [&path, "潮風 1巻.zip", "潮風 2巻.zip"];
                assert!(told(&paths).contains(&format!("{name}: {name}")), "{path}");
            }
            let volumes = [1, 2].map(|n| format!("{name} {n}巻.zip"));
            assert_eq!(
                told(&volumes.each_ref().map(String::as_str)),
                [format!("{name}: 1巻, 2巻")]
            );
        }
    }

    #[test]
    fn two_authors_may_have_chosen_the_same_title() {
        for end in ["", ".zip", " 第1巻.zip"] {
            let paths = ["作者A", "作者B"].map(|a| format!("[{a}] 花{end}"));
            let works = told(&paths.each_ref().map(String::as_str));
            assert_eq!(works.len(), 2, "{end}");
            assert!(works[0].starts_with("[作者A] 花: "), "{works:?}");
            assert!(works[1].starts_with("[作者B] 花: "), "{works:?}");
        }
        // Both can be asked for, and by the same id when one is gone.
        let of = |paths: &[&str]| -> Vec<String> {
            let paths: Vec<_> = paths.iter().map(|p| (p.to_string(), 180)).collect();
            let (fs, tree) = library(&paths);
            let works = resolve(&fs, &tree, |_| false);
            works.into_iter().map(|w| w.id).collect()
        };
        let a = ["棚/[作者A] 花 第1巻.zip", "棚/[作者A] 花 第2巻.zip"];
        let b = ["棚/[作者B] 花 第1巻.zip", "棚/[作者B] 花 第2巻.zip"];
        let ids = of(&[a[0], a[1], b[0], b[1]]);
        assert_eq!(ids, ["棚//花//作者A", "棚//花//作者B"]);
        assert_eq!([of(&a), of(&b)].concat(), ids);
        assert_eq!(of(&["棚/花 第1巻.zip", "棚/花 第2巻.zip"]), ["棚//花"]);
    }

    /// Every title, with every way to number volumes and every note after it:
    /// all are there, in one work, one after the other.
    #[test]
    fn however_volumes_are_numbered_none_goes_missing() {
        let titles = [
            "潮風",
            "潮風2",
            "OLD BOY",
            "第七夜",
            "100回目の告白",
            "3月の坂",
            "コピーキャット",
            "灯りの坂 ~雨宿り編",
            "2001夜物語",
            "48幕の秘密",
            "第三章の女",
            "8回目のプロポーズ",
        ];
        let kanji = [
            "一", "二", "三", "四", "五", "六", "七", "八", "九", "十", "十一",
        ];
        let wide = |n: usize| -> String {
            let digits = n.to_string();
            let wide = |c| char::from_u32(c as u32 + 0xFEE0).unwrap();
            digits.chars().map(wide).collect()
        };
        type Form<'a> = &'a dyn Fn(usize) -> String;
        let forms: [Form; 15] = [
            &|n| format!("第{n}巻"),
            &|n| format!("第{}巻", kanji[n - 1]),
            &|n| format!("第{}巻", wide(n)),
            &|n| format!("{n}巻"),
            &|n| format!("第{n}話"),
            &|n| format!("第{n}話 {}人の坂", n + 1),
            &|n| format!("{n}"),
            &|n| format!("{n:02}"),
            &|n| format!("({n})"),
            &|n| format!("（{}）", wide(n)),
            &|n| format!("v{n:02}"),
            &|n| format!("vol.{n}"),
            &|n| format!("Chapter {n}"),
            &|n| format!("ch-{n}"),
            &|n| format!("#{n}"),
        ];
        let notes = [
            "",
            " - 山田花子",
            " [山田花子]",
            " (高画質版)",
            "【完全版】",
            " (2024)",
        ];
        for title in titles {
            for (i, form) in forms.iter().enumerate() {
                for note in notes {
                    for before in [
                        format!("{title}/"),
                        format!("少年/{title}/{title} "),
                        format!("少年/{title}_"),
                        format!("少年/{title} - "),
                    ] {
                        let paths: Vec<String> = (1..=11)
                            .map(|n| format!("{before}{}{note}", form(n)))
                            .collect();
                        // As the disk has them, which is in no order.
                        let on_disk: Vec<_> =
                            paths.iter().rev().map(|p| (p.as_str(), 180)).collect();
                        let works = resolve(&files(&on_disk), &[], |_| false);
                        let at = format!("{} (form {i})", paths[0]);
                        assert_eq!(works.len(), 1, "{at}");
                        assert_eq!(works[0].title, title, "{at}");
                        let read = works[0].books.iter().filter(|b| b.kind != Kind::Alternate);
                        let read: Vec<_> = read.map(|b| b.path.as_str()).collect();
                        assert_eq!(read, paths, "{at}");
                    }
                }
            }
        }
    }

    // ── libraries put together at random ─────────────────────────────────────

    /// Always the same numbers for the same seed (xorshift).
    struct Dice(u64);

    impl Dice {
        fn roll(&mut self, sides: usize) -> usize {
            self.0 ^= self.0 << 13;
            self.0 ^= self.0 >> 7;
            self.0 ^= self.0 << 17;
            (self.0 % sides as u64) as usize
        }
        fn once_in(&mut self, n: usize) -> bool {
            self.roll(n) == 0
        }
        fn of<'a>(&mut self, all: &[&'a str]) -> &'a str {
            all[self.roll(all.len())]
        }
    }

    /// A shelf as people fill it over the years, and what a reader should find:
    /// each title with its volumes one after the other.
    fn untidy(seed: u64) -> (Vec<(String, usize)>, Vec<(String, Vec<String>)>) {
        use unicode_normalization::UnicodeNormalization;
        let mut d = Dice(seed.wrapping_mul(0x9E37_79B9_7F4A_7C15) | 1);
        for _ in 0..8 {
            d.roll(2);
        }
        let mut stems = vec![
            "潮風",
            "ガラスの灯台",
            "パズルの庭",
            "月とデパート",
            "灯りの坂",
            "夜更かしクラブ",
            "Blue Harbor",
            "ピアノの部屋",
            "鳥の手紙",
            "十二国の旅人",
            "君と7つの約束",
            "コピーキャット",
        ];
        let mut files = Vec::new();
        let mut want = Vec::new();
        for _ in 0..2 + d.roll(4) {
            let mut title = stems.remove(d.roll(stems.len())).to_string();
            let mut names = vec![title.clone()];
            // Another work whose title begins the same way.
            if d.once_in(4) {
                title.push_str(d.of(&["の町", "外伝", " THE LAST", "日和"]));
                names.push(title);
            }
            for title in names {
                let category = d.of(&["", "少年/", "comics/完結/"]);
                let author = d.of(&[
                    "",
                    "",
                    "",
                    "[春野] ",
                    "[冬木×秋山] ",
                    "[春野 (冬木)] ",
                    "(一般コミック) [春野] ",
                    "【春野】",
                ]);
                let note = d.of(&[
                    "",
                    "",
                    "",
                    " - 春野",
                    " [DL版]",
                    " (高画質)",
                    " [1200px]",
                    "【電子限定特典付き】",
                    " s",
                ]);
                let gap = d.of(&[" ", " ", "　", "_", " - "]);
                let count = if d.once_in(4) { 1 } else { 2 + d.roll(11) };
                let place = d.roll(6);
                let main = d.roll(8);
                let careless = d.once_in(3);
                let named = d.once_in(5);
                // Told in chapters, and there are many.
                let serial = d.once_in(6);
                let count = if serial { count * 12 } else { count };
                let over = d.of(&["", "", " (完)", "（完）", " 完", " [完]", "<完>"]);
                let ends = [".zip", ".cbz", ".epub", ".rar", ".ZIP", ""];
                let end = d.of(&ends);
                let mut volumes = Vec::new();
                for n in 1..=count {
                    let form = if careless { d.roll(8) } else { main };
                    let end = if careless && d.once_in(3) {
                        d.of(&ends)
                    } else {
                        end
                    };
                    let wide: String = n
                        .to_string()
                        .chars()
                        .map(|c| char::from_u32(c as u32 + 0xFEE0).unwrap())
                        .collect();
                    let number = match form {
                        _ if serial => format!("第{n}話"),
                        0 => format!("第{n}巻"),
                        1 => format!("第{n:02}巻"),
                        2 => format!("第{wide}巻"),
                        3 => format!("{n}巻"),
                        4 => format!("v{n:02}"),
                        5 => format!("({n})"),
                        6 => format!("（{wide}）"),
                        _ => format!("{n:02}"),
                    };
                    // Every volume has a title of its own, and one is the last.
                    let mut note = note.to_string();
                    if named {
                        let words = ["雨宿り", "3人の約束", "始まりの朝", "2度目の夏"];
                        note = format!(" {}{note}", d.of(&words));
                    }
                    if n == count && count > 1 {
                        note.insert_str(0, over);
                    }
                    let mut name = match place {
                        0 => format!("{title}/{number}{note}{end}"),
                        1 => format!("{title}/{title}{gap}{number}{note}{end}"),
                        2 => format!("{title}/epub/{title}{gap}{number}{note}{end}"),
                        3 => format!("{title}/zip/{number}{end}"),
                        _ => format!("{author}{title}{gap}{number}{note}{end}"),
                    };
                    // One copied over from a Mac. A folder has one spelling.
                    if place > 3 && d.once_in(3) {
                        name = name.nfd().collect();
                    }
                    volumes.push(format!("{category}{name}"));
                }
                if place < 4 && count > 1 && d.once_in(3) {
                    let folder = volumes[0].rsplit_once('/').unwrap().0.to_string();
                    let extra = d.of(&["番外編", "おまけ", "設定資料集", "特別編 夏祭り"]);
                    volumes.push(format!("{folder}/{extra}{end}"));
                }
                let pages = if serial { 20 } else { 180 };
                files.extend(volumes.iter().map(|v| (v.clone(), pages)));
                want.push((title, volumes));
            }
        }
        // Books that have nothing to do with any of these, or each other.
        let singles = [
            "7つの坂",
            "100回目の告白",
            "区画13",
            "1984年の夏",
            "Vivid",
            "千夜一夜物語",
            "地下室の上",
            "第三の男",
            "3月の坂道",
            "THE 99",
            "二人の約束",
            "空の下で",
        ];
        for single in singles {
            if d.once_in(4) {
                let path = format!(
                    "{}{single}{}",
                    d.of(&["", "少年/"]),
                    d.of(&[".zip", ".epub", ""])
                );
                files.push((path.clone(), 180));
                want.push((single.to_string(), vec![path]));
            }
        }
        // The disk has them in no order.
        for i in (1..files.len()).rev() {
            files.swap(i, d.roll(i + 1));
        }
        want.sort();
        (files, want)
    }

    fn library(paths: &[(String, usize)]) -> (FsDir, Vec<Node>) {
        let (packed, loose): (Vec<_>, Vec<_>) = paths
            .iter()
            .partition(|(p, _)| strip_archive_suffix(p).len() < p.len());
        let loose: Vec<_> = loose.iter().map(|(p, n)| (p.as_str(), *n)).collect();
        let mut root = files(&loose);
        for (path, _) in &packed {
            let (folder, name) = path.rsplit_once('/').unwrap_or(("", path));
            let mut at = &mut root;
            for step in folder.split('/').filter(|s| !s.is_empty()) {
                let i = at.subdirs.iter().position(|(n, _)| n == step);
                let i = i.unwrap_or_else(|| {
                    at.subdirs.push((step.to_string(), dir(vec![])));
                    at.subdirs.len() - 1
                });
                at = &mut at.subdirs[i].1;
            }
            at.archives.push(name.to_string());
        }
        (root, packed.iter().map(|(p, n)| archive(p, *n)).collect())
    }

    fn read_in(paths: &[(String, usize)]) -> Vec<(String, Vec<String>)> {
        let (fs, tree) = library(paths);
        let works = resolve(&fs, &tree, |_| false);
        let read = |w: Work| {
            let books = w.books.into_iter();
            books
                .filter(|b| b.kind != Kind::Alternate)
                .map(|b| b.path)
                .collect()
        };
        let mut found: Vec<_> = works
            .into_iter()
            .map(|w| (w.title.clone(), read(w)))
            .collect();
        found.sort();
        found
    }

    #[test]
    fn whatever_stands_beside_it_a_work_is_found_whole() {
        let seeds = std::env::var("SEEDS")
            .ok()
            .and_then(|n| n.parse().ok())
            .unwrap_or(1_500);
        let mut wrong = 0;
        for seed in 1..=seeds {
            let (files, want) = untidy(seed);
            let found = read_in(&files);
            if found == want {
                continue;
            }
            wrong += 1;
            for (title, books) in want.iter().filter(|w| wrong <= 10 && !found.contains(w)) {
                let got = found
                    .iter()
                    .find(|(t, _)| t == title)
                    .map_or(&[][..], |(_, b)| b);
                let lost: Vec<_> = books.iter().filter(|b| !got.contains(b)).collect();
                let more: Vec<_> = got.iter().filter(|b| !books.contains(b)).collect();
                eprintln!("seed {seed}: {title} has {} of {}", got.len(), books.len());
                eprintln!("  want also {lost:?}\n  found too {more:?}");
            }
        }
        assert_eq!(wrong, 0, "of {seeds}");
    }

    #[test]
    fn a_second_copy_takes_nothing_away() {
        let seeds = std::env::var("SEEDS")
            .ok()
            .and_then(|n| n.parse().ok())
            .unwrap_or(1_000);
        let mut wrong = 0;
        for seed in 1..=seeds {
            let (mut files, want) = untidy(seed);
            let mut d = Dice(seed ^ 0x5DEE_CE66);
            d.roll(2);
            for (_, books) in want.iter().filter(|(_, b)| b.len() > 2) {
                let book = &books[d.roll(books.len() - 1)];
                let stem = strip_archive_suffix(book);
                let word = d.of(&[
                    " (高画質版)",
                    " 修正版",
                    " のコピー",
                    " dup",
                    "_old",
                    " [別版]",
                ]);
                files.push((format!("{stem}{word}{}", &book[stem.len()..]), 180));
            }
            let (fs, tree) = library(&files);
            let works = resolve(&fs, &tree, |_| false);
            let mut all: Vec<_> = works
                .iter()
                .flat_map(|w| &w.books)
                .map(|b| &b.path)
                .collect();
            all.sort();
            let mut there: Vec<_> = files.iter().map(|(p, _)| p).collect();
            there.sort();
            let mut read: Vec<_> = works
                .iter()
                .map(|w| {
                    (
                        &w.title,
                        w.books.iter().filter(|b| b.kind != Kind::Alternate).count(),
                    )
                })
                .collect();
            read.sort();
            let once: Vec<_> = want.iter().map(|(t, b)| (t, b.len())).collect();
            if all == there && read == once {
                continue;
            }
            wrong += 1;
            if wrong <= 10 {
                let lost: Vec<_> = there.iter().filter(|p| !all.contains(p)).collect();
                let more: Vec<_> = read.iter().filter(|r| !once.contains(r)).collect();
                let less: Vec<_> = once.iter().filter(|r| !read.contains(r)).collect();
                let copies: Vec<_> = files[files.len() - 6.min(files.len())..]
                    .iter()
                    .map(|f| &f.0)
                    .collect();
                eprintln!("seed {seed}: lost {lost:?}\n  want {less:?}\n  found {more:?}\n  want last {copies:?}");
            }
        }
        assert_eq!(wrong, 0, "of {seeds}");
    }
}
