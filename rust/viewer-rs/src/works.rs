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
        '－' => '-',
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
    c.is_whitespace() || "-_.,・:：、。~〜～–—　".contains(c)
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
            let word = ["セット", "完結", "まで", "分"]
                .iter()
                .find(|w| after.trim_start().starts_with(**w));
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
        let chars = &self.chars;
        let n = chars.len();
        // 第N巻 / 第N話, then N巻 / N話 (ASCII digits only: 三巻 without 第 is
        // rare and 千夜一夜 is a title).
        for marked in [true, false] {
            for i in 0..n {
                let starts = if marked {
                    chars[i] == '第'
                } else {
                    chars[i].is_ascii_digit()
                        && (i == 0 || !chars[i - 1].is_ascii_digit() && chars[i - 1] != '.')
                };
                if !starts {
                    continue;
                }
                let Some((e, from)) = self.number(if marked { self.blanks(i + 1) } else { i })
                else {
                    continue;
                };
                let u = if marked { self.blanks(e) } else { e };
                // `100回目の告白` is a title.
                if !marked && chars[u..].starts_with(&['回', '目']) {
                    continue;
                }
                if let Some(kind) = unit(chars.get(u)) {
                    let run = self.run(u + 1, from, Some(kind), true);
                    return Some(self.found_run(kind, i..u + 1, from, run));
                }
                // `潮風2 - 3巻` is the third of `潮風2`.
                let glued = !marked && i > 0 && chars[i - 1].is_alphanumeric();
                if glued && chars.get(e).is_some_and(|c| c.is_whitespace()) {
                    continue;
                }
                if let Some(run) = self.run(e, from, None, false) {
                    if let Some(kind) = run.unit {
                        return Some(self.found_run(kind, i..e, from, Some(run)));
                    }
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
                    return Some(self.found_run(*kind, i..e, from, run));
                }
            }
        }
        let end = without_trailing_notes(chars, true);
        self.at_end(end).or_else(|| {
            let with_year = without_trailing_notes(chars, false);
            (with_year > end).then(|| self.at_end(with_year)).flatten()
        })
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
                } else if s + 2 == start && alone && close - start == 1 {
                    // `2-1`: the first part of the second.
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
    fn of(name: &str) -> Option<Self> {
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
        let Some(c) = counter(&rest) else {
            return Some(opening);
        };
        let bracketed = words.starts_with(&['(']);
        let is_volume = c.kind == Kind::Volume;
        let is_word = WORD_UNITS.contains(unit);
        // `第1夜-2` is a part of that night, and so is `第1夜 前編`. But no chapter
        // has an `上巻`.
        let is_half =
            c.count.starts_with(['上', '中', '下', '前', '後']) && !c.count.ends_with('巻');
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

/// Find what `name` counts, if anything.
pub fn counter(name: &str) -> Option<Counter> {
    let name = composed(name);
    let mut c = counted_in(strip_archive_suffix(&name))?;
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

fn counted_in(name: &str) -> Option<Counter> {
    if let Some(title) = Opening::of(name).filter(|o| o.certain) {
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
}

impl Unit {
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
                });
        if volumes {
            return inner
                .iter()
                .filter_map(|f| {
                    let p = join(path, &f.name);
                    Some(Unit {
                        name: composed(&f.name),
                        cover: join(&p, f.thumb.as_ref()?),
                        parts: vec![Part {
                            path: p.clone(),
                            title: composed(base(&f.name)),
                            pages: count_images(f),
                        }],
                        path: p,
                        edition: String::new(),
                    })
                })
                .collect();
        }
        let name = composed(name);
        vec![Unit {
            path: path.to_string(),
            // Nothing to show: it is damaged, or holds no pictures.
            cover: node
                .thumb
                .as_ref()
                .map_or(String::new(), |thumb| join(path, thumb)),
            parts: vec![Part {
                path: path.to_string(),
                title: strip_archive_suffix(&name).to_string(),
                pages: count_images(node),
            }],
            name,
            edition: String::new(),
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
        })
    }

    fn is_leaf(dir: &Dir) -> bool {
        !dir.files.is_empty()
            && dir.subdirs.is_empty()
            && dir.archives.is_empty()
            && dir.pdfs.is_empty()
    }

    fn holds_volumes(dir: &Dir) -> bool {
        let dirs = dir.subdirs.iter().map(|(name, _)| *name);
        let mut names = dirs.chain(dir.archives).chain(dir.pdfs);
        // `上巻` and `後編` are parts of the volume they lie in.
        names.any(|n| {
            counter(n).is_some_and(|c| {
                c.kind == Kind::Volume && !c.count.starts_with(['上', '中', '下', '前', '後'])
            })
        })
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
            || Self::holds_volumes(dir)
        {
            return None;
        }
        let mut parts = Vec::new();
        let mut cover = None;
        if let Some(own) = Self::images_unit(name, dir) {
            cover = Some(own.cover);
            parts.extend(own.parts);
        }
        for (child, d) in &dir.subdirs {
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
        })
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
            } else {
                let holds_volumes = Self::holds_volumes(d);
                let volume = counter(&child).filter(|c| c.kind == Kind::Volume);
                match volume.filter(|c| holds_volumes || (!c.pack && Self::is_flat(d))) {
                    // `第一部/第1巻`: the numbers start over in every part. And
                    // `第1巻/上巻.zip` is a piece of the first volume.
                    Some(c) if !holds_volumes || c.count.ends_with('部') => {
                        let mut part = Found::default();
                        found.units.extend(Self::images_unit(&child, d));
                        self.gather(&child, d, edition, &mut part);
                        found.units.extend(part.own);
                        for mut u in part.units {
                            u.name = format!("{child} {}", base(&u.name));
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
        let mut counted: Vec<Option<Counter>> =
            units.iter().map(|u| counter(base(&u.name))).collect();
        titles_that_count(&units, &mut counted, depth > 0);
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
            let id = if group.len() == 1 {
                group[0].0.path.clone()
            } else {
                format!("{path}//{title}")
            };
            let rest = noise.get(&k).filter(|r| !key(r).is_empty());
            if let Some(r) =
                rest.filter(|r| r.trim_start().starts_with(|c| DASHES.contains(fold(c))))
            {
                by.get_or_insert(tidy(r));
            }
            self.out.push(Work {
                id,
                author: by.or_else(|| author.clone()),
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
        .map(|u| Opening::of(strip_archive_suffix(base(&u.name))))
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
    for (o, counted) in openings.iter().zip(counted) {
        let Some(o) = o else {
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
    // `03v2`
    if p.key.strip_prefix('v').is_some_and(digits) {
        p.key.clear();
        p.rank = p.rank.max(1);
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
        c.filter(|c| c.count.starts_with(['上', '中', '下', '前', '後']))
            .map_or(0.0, |c| c.from)
    };
    let in_order = |a: &Book, b: &Book| -> Ordering {
        group(a)
            .cmp(&group(b))
            .then(a.place.from.total_cmp(&b.place.from))
            .then_with(|| half(a).total_cmp(&half(b)))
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
    let counted = |i: &usize| !w.books[*i].place.count.is_empty();
    // What every volume says after its number says nothing about any of them:
    // most often it is the author.
    let named: Vec<usize> = (0..n)
        .filter(|i| counted(i) && !tails[*i].key.is_empty())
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
    // `vol.1-1` next to it: then `vol.1-2` is no pack.
    let is_piece = |b: &Book| {
        let mut rest = b.rest().trim_start().chars().map(fold);
        rest.next().is_some_and(|c| DASHES.contains(c))
            && rest.next().is_some_and(|c| c.is_ascii_digit())
    };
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
    let is_pack = |i: usize| {
        let (b, p) = (&w.books[i], &w.books[i].place);
        if !p.pack || (p.loose && has_pieces) {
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
            if b.place.count.is_empty() {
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
