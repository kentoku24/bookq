//! Archive readers — Phase 1 W2 (issue #163).
//!
//! Byte-for-byte ports of the *listing/reading* semantics of
//! `app/archive.py`'s readers (CPython `zipfile` / PyPI `rarfile`).
//!
//! The contract is conservative on purpose: every public function returns
//! `Option` — `None` means "we could not prove the Python implementation
//! would produce exactly this result, fall back". `Some` values must be
//! identical to what CPython's `zipfile` / `rarfile` would return, including
//! ordering, sanitisation, and which failures yield an empty list versus a
//! partial one.

use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};

// ══════════════════════════════════════════════════════════════════════════
// Shared decoding helpers
// ══════════════════════════════════════════════════════════════════════════

/// IBM437 code page, high half (0x80..=0xFF). Python `bytes.decode("cp437")`
/// never fails; every byte maps to exactly one char.
/// (0xD7 should be `╫`. Folders are remembered by the names this has given
/// them, see [`ZipEntry::old_name`], so it stays.)
const CP437_HIGH: [char; 128] = [
    'Ç', 'ü', 'é', 'â', 'ä', 'à', 'å', 'ç', 'ê', 'ë', 'è', 'ï', 'î', 'ì', 'Ä', 'Å', 'É', 'æ', 'Æ',
    'ô', 'ö', 'ò', 'û', 'ù', 'ÿ', 'Ö', 'Ü', '¢', '£', '¥', '₧', 'ƒ', 'á', 'í', 'ó', 'ú', 'ñ', 'Ñ',
    'ª', 'º', '¿', '⌐', '¬', '½', '¼', '¡', '«', '»', '░', '▒', '▓', '│', '┤', '╡', '╢', '╖', '╕',
    '╣', '║', '╗', '╝', '╜', '╛', '┐', '└', '┴', '┬', '├', '─', '┼', '╞', '╟', '╚', '╔', '╩', '╦',
    '╠', '═', '╬', '╧', '╨', '╤', '╥', '╙', '╘', '╒', '╓', '║', '╪', '┘', '┌', '█', '▄', '▌', '▐',
    '▀', 'α', 'ß', 'Γ', 'π', 'Σ', 'σ', 'µ', 'τ', 'Φ', 'Θ', 'Ω', 'δ', '∞', 'φ', 'ε', '∩', '≡', '±',
    '≥', '≤', '⌠', '⌡', '÷', '≈', '°', '∙', '·', '√', 'ⁿ', '²', '■', '\u{00A0}',
];

fn decode_cp437(b: &[u8]) -> String {
    b.iter()
        .map(|&c| {
            if c < 0x80 {
                c as char
            } else {
                CP437_HIGH[(c - 0x80) as usize]
            }
        })
        .collect()
}

/// Names that a ZIP does not mark as UTF-8. The format says they are IBM437,
/// but Windows in Japan wrote Shift JIS, and macOS writes UTF-8 without saying
/// so. One name may be good in all three; all names of an archive rarely are.
/// Those of a western one may be: `Köln` is `K罵n` as well. There, unlike in
/// Japanese, letters above ASCII stand alone among others, and no capital follows
/// a small one: `page１` would be `pageéP`, `Dキス` `DâLâX`.
fn decode_unmarked(names: &[&[u8]]) -> Vec<String> {
    let has_accents_only = |b: &&[u8]| {
        b.iter().enumerate().all(|(i, c)| {
            let is_small = matches!(c, 0x81..=0x8d | 0x91 | 0x93..=0x98 | 0xa0..=0xa4);
            let next_fits = |n: &u8| n.is_ascii() && !(is_small && n.is_ascii_uppercase());
            c.is_ascii()
                || (i > 0 && b[i - 1].is_ascii_alphabetic() && b.get(i + 1).is_none_or(next_fits))
        })
    };
    let is_western = names.iter().all(has_accents_only);
    let utf8 = |b: &[u8]| std::str::from_utf8(b).ok().map(str::to_string);
    let shift_jis = |b: &[u8]| {
        encoding_rs::SHIFT_JIS
            .decode_without_bom_handling_and_without_replacement(b)
            .filter(|s| !is_western && !s.chars().any(char::is_control))
            .map(|s| s.into_owned())
    };
    names
        .iter()
        .map(|b| utf8(b))
        .collect::<Option<_>>()
        .or_else(|| names.iter().map(|b| shift_jis(b)).collect())
        .unwrap_or_else(|| names.iter().map(|b| decode_cp437(b)).collect())
}

/// windows-1252 with Python "replace" semantics: bytes 0x81,0x8D,0x8F,0x90,0x9D
/// are undefined in the codec and decode to U+FFFD each.
fn decode_cp1252_replace(b: &[u8]) -> String {
    const HIGH: [Option<char>; 32] = [
        Some('€'),
        None,
        Some('‚'),
        Some('ƒ'),
        Some('„'),
        Some('…'),
        Some('†'),
        Some('‡'),
        Some('ˆ'),
        Some('‰'),
        Some('Š'),
        Some('‹'),
        Some('Œ'),
        None,
        Some('Ž'),
        None,
        None,
        Some('‘'),
        Some('’'),
        Some('“'),
        Some('”'),
        Some('•'),
        Some('–'),
        Some('—'),
        Some('˜'),
        Some('™'),
        Some('š'),
        Some('›'),
        Some('œ'),
        None,
        Some('ž'),
        Some('Ÿ'),
    ];
    b.iter()
        .map(|&c| match c {
            0x00..=0x7F => c as char,
            0x80..=0x9F => HIGH[(c - 0x80) as usize].unwrap_or('\u{FFFD}'),
            _ => c as char,
        })
        .collect()
}

/// Python `decode("utf-16le")` strict: fails on odd length and unpaired
/// surrogates, mirroring the codec's errors.
fn decode_utf16le_strict(b: &[u8]) -> Option<String> {
    if b.len() % 2 != 0 {
        return None;
    }
    let units: Vec<u16> = b
        .chunks_exact(2)
        .map(|c| u16::from_le_bytes([c[0], c[1]]))
        .collect();
    let mut s = String::new();
    for r in char::decode_utf16(units) {
        match r {
            Ok(c) => s.push(c),
            Err(_) => return None,
        }
    }
    Some(s)
}

/// rarfile `_decode`: TRY_ENCODINGS = utf8, utf-16le, then charset
/// (windows-1252) with errors="replace".
fn decode_rar3_fallback(b: &[u8]) -> String {
    if let Ok(s) = std::str::from_utf8(b) {
        return s.to_string();
    }
    if let Some(s) = decode_utf16le_strict(b) {
        return s;
    }
    decode_cp1252_replace(b)
}

/// Python `decode("utf8", "replace")` == String::from_utf8_lossy.
fn decode_utf8_replace(b: &[u8]) -> String {
    String::from_utf8_lossy(b).into_owned()
}

fn load_le32(b: &[u8], pos: usize) -> Option<(u32, usize)> {
    let end = pos.checked_add(4)?;
    if end > b.len() {
        return None;
    }
    Some((u32::from_le_bytes(b[pos..end].try_into().ok()?), end))
}

fn load_le16(b: &[u8], pos: usize) -> Option<(u16, usize)> {
    let end = pos.checked_add(2)?;
    if end > b.len() {
        return None;
    }
    Some((u16::from_le_bytes(b[pos..end].try_into().ok()?), end))
}

fn load_byte(b: &[u8], pos: usize) -> Option<(u8, usize)> {
    if pos + 1 > b.len() {
        return None;
    }
    Some((b[pos], pos + 1))
}

fn load_bytes<'a>(b: &'a [u8], num: usize, pos: usize) -> Option<(&'a [u8], usize)> {
    let end = pos.checked_add(num)?;
    if end > b.len() {
        return None;
    }
    Some((&b[pos..end], end))
}

/// rarfile `load_vint`: up to 11 bytes, 7-bit groups; overrun → BadRarFile
/// (fatal in the RAR5 path).
fn load_vint(b: &[u8], mut pos: usize) -> Option<(u64, usize)> {
    let limit = std::cmp::min(pos + 11, b.len());
    let (mut res, mut ofs) = (0u128, 0u32);
    while pos < limit {
        let byte = b[pos];
        res += ((byte & 0x7F) as u128) << ofs;
        pos += 1;
        ofs += 7;
        if byte < 0x80 {
            return Some((u64::try_from(res).unwrap_or(u64::MAX), pos));
        }
    }
    None
}

fn load_vstr<'a>(b: &'a [u8], pos: usize) -> Option<(&'a [u8], usize)> {
    let (slen, pos) = load_vint(b, pos)?;
    load_bytes(b, slen as usize, pos)
}

/// datetime.fromtimestamp(secs, utc) range guard: must land inside
/// datetime(1..9999). Anything else raises (fatal in the RAR5 path).
fn unixtime_ok(secs: i64) -> bool {
    (-62135596800..=253402300799).contains(&secs)
}

/// Upper bound for one extracted archive entry's bytes. Every size field
/// in ZIP/RAR headers is attacker-controlled and drives an allocation or
/// a decompression buffer below — a real page/EPUB member is orders of
/// magnitude smaller, so anything past this is treated as malformed.
/// (Library uploads make these paths remotely plantable — #556 review.)
const MAX_ENTRY_BYTES: u64 = 512 * 1024 * 1024;

// ══════════════════════════════════════════════════════════════════════════
// ZIP / CBZ — port of zipfile._EndRecData/_EndRecData64/_RealGetContents
// ══════════════════════════════════════════════════════════════════════════

const EOCD_SIG: &[u8] = b"PK\x05\x06";
const EOCD64_LOC_SIG: &[u8] = b"PK\x06\x07";
const EOCD64_SIG: &[u8] = b"PK\x06\x06";
const CD_SIG: &[u8] = b"PK\x01\x02";
const LFH_SIG: &[u8] = b"PK\x03\x04";
const SIZE_EOCD: usize = 22;
const SIZE_EOCD64_LOC: usize = 20;
const SIZE_EOCD64: usize = 56;
const SIZE_CD_ENTRY: usize = 46;
const SIZE_LFH: usize = 30;
const ZIP_MAX_COMMENT: usize = 65535;
const MASK_UTF_FILENAME: u16 = 1 << 11;
const MASK_ENCRYPTED: u16 = 1;
const MAX_EXTRACT_VERSION: u8 = 63;
/// The central directory is buffered whole for parsing — cap both its
/// declared size and the parsed entry count so a crafted EOCD can't drive
/// a file-size-proportional allocation (≥46B per CD record → ~5.7M
/// entries at the cap, far past any real archive).
const MAX_CD_BYTES: u64 = 256 * 1024 * 1024;
const MAX_CD_ENTRIES: usize = 1 << 20;

#[derive(Debug, Clone)]
pub struct ZipEntry {
    pub filename: String,
    /// How `filename` was spelled as long as every unmarked name was taken for
    /// IBM437, where that is something else: places and links are kept under it.
    pub old_name: Option<String>,
    pub flag_bits: u16,
    pub compress_type: u16,
    pub crc: u32,
    pub compress_size: u64,
    pub file_size: u64,
    pub header_offset: i64, // absolute, concat-adjusted (Python semantics)
    pub end_offset: i64,    // next entry's header_offset; last = start_dir
}

struct EndRec {
    size_cd: u64,
    offset_cd: u64,
    location: i64, // file offset where the EOCD record was found
}

fn read_endrec64(f: &mut File, mut offset: i64, e: &mut EndRec) -> Result<(), ()> {
    offset -= SIZE_EOCD64_LOC as i64;
    if offset < 0 {
        return Ok(());
    }
    let mut loc = [0u8; SIZE_EOCD64_LOC];
    if f.seek(SeekFrom::Start(offset as u64)).is_err() || f.read_exact(&mut loc).is_err() {
        return Err(());
    }
    let (sig, diskno, reloff, disks) = (
        &loc[0..4],
        u32::from_le_bytes(loc[4..8].try_into().unwrap()),
        u64::from_le_bytes(loc[8..16].try_into().unwrap()),
        u32::from_le_bytes(loc[16..20].try_into().unwrap()),
    );
    if sig != EOCD64_LOC_SIG {
        return Ok(());
    }
    if diskno != 0 || disks > 1 {
        return Err(());
    }
    offset -= SIZE_EOCD64 as i64;
    // reloff is attacker u64 — clamp the domain before any `as i64` so a
    // value ≥ 2^63 can't wrap past the guard. offset < 0 means the file
    // was too short to hold the records we already sliced.
    if offset < 0 || reloff > offset as u64 {
        return Err(());
    }
    let mut data = [0u8; SIZE_EOCD64];
    let mut extrasz: i64 = offset - reloff as i64;
    if f.seek(SeekFrom::Start(reloff)).is_err() || f.read_exact(&mut data).is_err() {
        return Err(());
    }
    if &data[0..4] != EOCD64_SIG && (reloff as i64) != offset {
        extrasz = 0;
        if f.seek(SeekFrom::Start(offset as u64)).is_err() || f.read_exact(&mut data).is_err() {
            return Err(());
        }
    }
    if &data[0..4] != EOCD64_SIG {
        return Err(());
    }
    let sz = u64::from_le_bytes(data[4..12].try_into().unwrap());
    let dirsize = u64::from_le_bytes(data[40..48].try_into().unwrap());
    let diroffset = u64::from_le_bytes(data[48..56].try_into().unwrap());
    if diroffset.checked_add(dirsize) != Some(reloff)
        || sz.checked_add(12) != Some(SIZE_EOCD64 as u64 + extrasz as u64)
    {
        return Err(());
    }
    e.size_cd = dirsize;
    e.offset_cd = diroffset;
    e.location = offset - extrasz;
    Ok(())
}

/// zipfile._EndRecData + _EndRecData64.
/// Ok(None) → not a zip; Err → Python raised (caller maps to []).
fn read_endrec(f: &mut File) -> Result<Option<EndRec>, ()> {
    let filesize = f.metadata().map_err(|_| ())?.len() as i64;
    if filesize < SIZE_EOCD as i64 {
        return Ok(None);
    }
    {
        if f.seek(SeekFrom::End(-(SIZE_EOCD as i64))).is_err() {
            return Ok(None);
        }
        let mut data = [0u8; SIZE_EOCD];
        if f.read_exact(&mut data).is_err() {
            return Err(());
        }
        if &data[0..4] == EOCD_SIG && data[20] == 0 && data[21] == 0 {
            let mut e = EndRec {
                size_cd: u32::from_le_bytes(data[12..16].try_into().unwrap()) as u64,
                offset_cd: u32::from_le_bytes(data[16..20].try_into().unwrap()) as u64,
                location: filesize - SIZE_EOCD as i64,
            };
            read_endrec64(f, e.location, &mut e)?;
            return Ok(Some(e));
        }
    }
    let max_start = std::cmp::max(filesize - ZIP_MAX_COMMENT as i64 - SIZE_EOCD as i64, 0);
    if f.seek(SeekFrom::Start(max_start as u64)).is_err() {
        return Err(());
    }
    let mut data = Vec::new();
    if f.read_to_end(&mut data).is_err() {
        return Err(());
    }
    let start = match data.windows(4).rposition(|w| w == EOCD_SIG) {
        Some(s) => s,
        None => return Ok(None),
    };
    if start + SIZE_EOCD > data.len() {
        return Ok(None);
    }
    let rec = &data[start..start + SIZE_EOCD];
    let mut e = EndRec {
        size_cd: u32::from_le_bytes(rec[12..16].try_into().unwrap()) as u64,
        offset_cd: u32::from_le_bytes(rec[16..20].try_into().unwrap()) as u64,
        location: max_start + start as i64,
    };
    read_endrec64(f, e.location, &mut e)?;
    Ok(Some(e))
}

/// Python `_sanitize_filename` on POSIX: truncate at first NUL.
/// (os.sep == "/" on Linux/macOS, so the separator rewrite is a no-op.)
fn sanitize_filename(s: &str) -> String {
    match s.find('\0') {
        Some(i) => s[..i].to_string(),
        None => s.to_string(),
    }
}

/// Port of `ZipInfo._decodeExtra` — mutates sizes/offset/filename.
/// Err == BadZipFile → whole CD listing fails.
fn decode_extra(
    extra: &[u8],
    file_size: &mut u64,
    compress_size: &mut u64,
    header_offset: &mut u64,
    filename: &mut String,
    filename_crc: u32,
) -> Result<(), ()> {
    let mut extra = extra;
    while extra.len() >= 4 {
        let tp = u16::from_le_bytes(extra[0..2].try_into().unwrap());
        let ln = u16::from_le_bytes(extra[2..4].try_into().unwrap()) as usize;
        if ln + 4 > extra.len() {
            return Err(());
        }
        let data = &extra[4..4 + ln];
        if tp == 0x0001 {
            let mut d = data;
            // order: file_size → compress_size → header_offset; only pulled
            // when the CD field was the 0xFFFFFFFF sentinel.
            if *file_size == 0xFFFF_FFFF_FFFF_FFFF || *file_size == 0xFFFF_FFFF {
                if d.len() < 8 {
                    return Err(());
                }
                *file_size = u64::from_le_bytes(d[..8].try_into().unwrap());
                d = &d[8..];
            }
            if *compress_size == 0xFFFF_FFFF {
                if d.len() < 8 {
                    return Err(());
                }
                *compress_size = u64::from_le_bytes(d[..8].try_into().unwrap());
                d = &d[8..];
            }
            if *header_offset == 0xFFFF_FFFF {
                if d.len() < 8 {
                    return Err(());
                }
                *header_offset = u64::from_le_bytes(d[..8].try_into().unwrap());
            }
        } else if tp == 0x7075 {
            if data.len() < 5 {
                return Err(());
            }
            let up_version = data[0];
            let up_name_crc = u32::from_le_bytes(data[1..5].try_into().unwrap());
            if up_version == 1 && up_name_crc == filename_crc {
                let up = std::str::from_utf8(&data[5..]).map_err(|_| ())?;
                if !up.is_empty() {
                    *filename = sanitize_filename(up);
                }
            }
        }
        extra = &extra[ln + 4..];
    }
    Ok(())
}

/// Port of `ZipFile._RealGetContents` (names + read metadata).
/// Ok(None) → Python "not a zip" → []; Err → Python BadZipFile → [].
fn read_cd(f: &mut File) -> Result<Option<Vec<ZipEntry>>, ()> {
    let endrec = match read_endrec(f)? {
        Some(e) => e,
        None => return Ok(None),
    };
    // zip64 fields are u64 attacker input — `as i64` alone can wrap
    // negative and `+`/`-` can panic in debug builds. Clamp the casts
    // and saturate the arithmetic; the `start_dir < 0` check below
    // still rejects every overflowed value.
    let clamp = |v: u64| v.min(i64::MAX as u64) as i64;
    let concat: i64 = endrec
        .location
        .saturating_sub(clamp(endrec.size_cd))
        .saturating_sub(clamp(endrec.offset_cd));
    let start_dir: i64 = clamp(endrec.offset_cd).saturating_add(concat);
    if start_dir < 0 {
        return Err(());
    }
    // `start_dir == location - size_cd`, so the check above already keeps
    // the CD inside the file — but a declared CD of e.g. 4GB inside a
    // 4GB file still allocates the declaration. Bound it absolutely.
    if endrec.size_cd > MAX_CD_BYTES {
        return Err(());
    }
    if f.seek(SeekFrom::Start(start_dir as u64)).is_err() {
        return Err(());
    }
    let mut data = vec![0u8; endrec.size_cd as usize];
    if endrec.size_cd > 0 && f.read_exact(&mut data).is_err() {
        return Err(());
    }
    let mut entries: Vec<ZipEntry> = Vec::new();
    let mut unmarked: Vec<(usize, &[u8])> = Vec::new();
    let mut total: u64 = 0;
    let mut pos: usize = 0;
    while total < endrec.size_cd {
        if pos + SIZE_CD_ENTRY > data.len() {
            return Err(());
        }
        let h = &data[pos..pos + SIZE_CD_ENTRY];
        if &h[0..4] != CD_SIG {
            return Err(());
        }
        let extract_version = h[6];
        let flag_bits = u16::from_le_bytes(h[8..10].try_into().unwrap());
        let compress_type = u16::from_le_bytes(h[10..12].try_into().unwrap());
        let crc = u32::from_le_bytes(h[16..20].try_into().unwrap());
        let mut compress_size = u32::from_le_bytes(h[20..24].try_into().unwrap()) as u64;
        let mut file_size = u32::from_le_bytes(h[24..28].try_into().unwrap()) as u64;
        let fnlen = u16::from_le_bytes(h[28..30].try_into().unwrap()) as usize;
        let extralen = u16::from_le_bytes(h[30..32].try_into().unwrap()) as usize;
        let commentlen = u16::from_le_bytes(h[32..34].try_into().unwrap()) as usize;
        let mut header_offset = u32::from_le_bytes(h[42..46].try_into().unwrap()) as u64;
        pos += SIZE_CD_ENTRY;

        if pos + fnlen > data.len() {
            return Err(());
        }
        let raw_name = &data[pos..pos + fnlen];
        let filename_crc = crc32fast::hash(raw_name);
        let is_marked = flag_bits & MASK_UTF_FILENAME != 0;
        let mut filename = if is_marked {
            match std::str::from_utf8(raw_name) {
                Ok(s) => s.to_string(),
                Err(_) => return Err(()),
            }
        } else {
            String::new()
        };
        pos += fnlen;
        if extract_version > MAX_EXTRACT_VERSION {
            return Err(());
        }
        if pos + extralen + commentlen > data.len() {
            return Err(());
        }
        let extra = data[pos..pos + extralen].to_vec();
        pos += extralen;
        pos += commentlen;

        filename = sanitize_filename(&filename); // ZipInfo.__init__, POSIX
        decode_extra(
            &extra,
            &mut file_size,
            &mut compress_size,
            &mut header_offset,
            &mut filename,
            filename_crc,
        )?;
        if entries.len() >= MAX_CD_ENTRIES {
            return Err(());
        }
        // An extra field may have told the name after all.
        if !is_marked && filename.is_empty() {
            unmarked.push((entries.len(), raw_name));
        }
        entries.push(ZipEntry {
            filename,
            old_name: None,
            flag_bits,
            compress_type,
            crc,
            compress_size,
            file_size,
            header_offset: (header_offset.min(i64::MAX as u64) as i64).saturating_add(concat),
            end_offset: 0,
        });
        total = total + SIZE_CD_ENTRY as u64 + fnlen as u64 + extralen as u64 + commentlen as u64;
    }
    let (places, raw): (Vec<usize>, Vec<&[u8]>) = unmarked.into_iter().unzip();
    let names = decode_unmarked(&raw);
    for ((i, raw), name) in places.into_iter().zip(raw).zip(names) {
        let e = &mut entries[i];
        e.filename = sanitize_filename(&name);
        let old = sanitize_filename(&decode_cp437(raw));
        e.old_name = (old != e.filename).then_some(old);
    }
    let mut order: Vec<usize> = (0..entries.len()).collect();
    order.sort_by_key(|&i| entries[i].header_offset);
    let mut end = start_dir;
    for &i in order.iter().rev() {
        entries[i].end_offset = end;
        end = entries[i].header_offset;
    }
    Ok(Some(entries))
}

/// Internal read-by-name outcome: distinguishes "proven Python None" from
/// "uncertain → Python fallback".
enum ReadOutcome {
    Data(Vec<u8>),
    None, // Python would return None (name absent / encrypted)
    Bail, // uncertain — let the Python implementation decide
}

/// Whether a name can be an old one, which tells it from most of the new ones
/// without opening the archive.
pub fn may_be_old_name(name: &str) -> bool {
    let mut letters = name.chars().filter(|c| !c.is_ascii()).peekable();
    letters.peek().is_some() && letters.all(|c| CP437_HIGH.contains(&c))
}

/// The entry that `inner` leads to by its [`ZipEntry::old_name`]. Any part of the
/// path may be the new one: a listing gives those.
fn by_old_name<'a>(entries: &'a [ZipEntry], inner: &str) -> Option<&'a ZipEntry> {
    entries
        .iter()
        .rev()
        .find(|e| now_called(e, inner) == Some(&*e.filename))
}

/// The beginning of the entry's path that `inner` spells, in part or all, as before.
fn now_called<'a>(e: &'a ZipEntry, inner: &str) -> Option<&'a str> {
    let old = e.old_name.as_deref()?;
    let mut names = e.filename.split('/').zip(old.split('/'));
    let mut end = 0;
    for part in inner.split('/') {
        let (now, old) = names.next()?;
        if part != now && part != old {
            return None;
        }
        end += now.len() + 1;
    }
    e.filename.get(..end - 1)
}

fn zip_read_with(f: &mut File, entries: &[ZipEntry], inner: &str) -> ReadOutcome {
    // NameToInfo: last duplicate wins.
    let e = entries.iter().rev().find(|e| e.filename == inner);
    let e = match e.or_else(|| by_old_name(entries, inner)) {
        Some(e) => e,
        None => return ReadOutcome::None,
    };
    zip_read_data(f, e)
}

fn zip_read_data(f: &mut File, e: &ZipEntry) -> ReadOutcome {
    if e.flag_bits & MASK_ENCRYPTED != 0 {
        return ReadOutcome::None; // RuntimeError → None
    }
    if e.filename.ends_with('/') {
        return ReadOutcome::Bail; // directory entry → Python decides
    }
    // The declared uncompressed size is attacker input and sizes the
    // output buffer — refuse anything above the entry cap before it can
    // allocate. (zip64 extras can claim u64::MAX.)
    if e.file_size > MAX_ENTRY_BYTES {
        return ReadOutcome::Bail;
    }
    if e.header_offset < 0 {
        return ReadOutcome::Bail;
    }
    let mut lfh = [0u8; SIZE_LFH];
    if f.seek(SeekFrom::Start(e.header_offset as u64)).is_err() || f.read_exact(&mut lfh).is_err() {
        return ReadOutcome::Bail;
    }
    if &lfh[0..4] != LFH_SIG {
        return ReadOutcome::Bail;
    }
    let fnlen = u16::from_le_bytes(lfh[26..28].try_into().unwrap()) as u64;
    let extralen = u16::from_le_bytes(lfh[28..30].try_into().unwrap()) as u64;
    let data_start = e
        .header_offset
        .saturating_add(SIZE_LFH as i64)
        .saturating_add(fnlen as i64)
        .saturating_add(extralen as i64);
    if data_start < 0 || data_start.saturating_add(e.compress_size as i64) > e.end_offset {
        return ReadOutcome::Bail; // "Overlapped entries" → BadZipFile
    }
    // `end_offset` only proves header-level consistency — it's the NEXT
    // entry's header_offset, another CD-supplied value, so it can't bound
    // the alloc by real bytes. `compress_size` must fit inside the file:
    // the read below can't succeed past EOF, so refuse the declaration
    // before it sizes the buffer (same posture as read_store_parts).
    let avail = f
        .metadata()
        .map(|m| m.len().saturating_sub(data_start as u64))
        .unwrap_or(0);
    if e.compress_size > avail {
        return ReadOutcome::Bail;
    }
    let mut comp = vec![0u8; e.compress_size as usize];
    if f.seek(SeekFrom::Start(data_start as u64)).is_err() || f.read_exact(&mut comp).is_err() {
        return ReadOutcome::Bail;
    }
    let out: Vec<u8> = match e.compress_type {
        0 => comp, // stored
        8 => {
            // Bound the inflation itself: `decompress_vec` expands the
            // output unbounded, so a ~1000:1 bomb OOMs before the size
            // check below could run. `take` caps the decoded stream; the
            // exact-length check then rejects both over- and undersize.
            let mut out = Vec::with_capacity(e.file_size.min(64 << 20) as usize);
            let mut d = flate2::read::DeflateDecoder::new(&comp[..]).take(MAX_ENTRY_BYTES + 1);
            match d.read_to_end(&mut out) {
                Ok(_) => out,
                Err(_) => return ReadOutcome::Bail,
            }
        }
        _ => return ReadOutcome::Bail, // bzip2/lzma/zstd → Python handles
    };
    if out.len() as u64 != e.file_size {
        return ReadOutcome::Bail;
    }
    if crc32fast::hash(&out) != e.crc {
        return ReadOutcome::Bail;
    }
    ReadOutcome::Data(out)
}

pub fn zip_names(path: &Path) -> Option<Vec<String>> {
    let mut f = File::open(path).ok()?;
    match read_cd(&mut f) {
        Ok(Some(entries)) => Some(entries.into_iter().map(|e| e.filename).collect()),
        _ => None,
    }
}

/// `zip_read_entry(path, inner)` →
///   Some(bytes) — proven identical to Python's bytes
///   None        — uncertain or proven-empty; Python fallback decides
/// (callers fall back to the Python reader either way)
pub fn zip_read_entry(path: &Path, inner: &str) -> Option<Vec<u8>> {
    let mut f = File::open(path).ok()?;
    let entries = match read_cd(&mut f) {
        Ok(Some(e)) => e,
        _ => return None,
    };
    match zip_read_with(&mut f, &entries, inner) {
        ReadOutcome::Data(b) => Some(b),
        _ => None,
    }
}

// ══════════════════════════════════════════════════════════════════════════
// EPUB — port of _epub_entries/_epub_spine_images/_epub_resolve
// ══════════════════════════════════════════════════════════════════════════

const NS_CONTAINER: &str = "urn:oasis:names:tc:opendocument:xmlns:container";
const NS_OPF: &str = "http://www.idpf.org/2007/opf";
const NS_XLINK: &str = "http://www.w3.org/1999/xlink";
const MAX_ARCHIVE_ENTRIES: usize = 2000;

/// Python posixpath.normpath.
fn posix_normpath(path: &str) -> String {
    if path.is_empty() {
        return ".".to_string();
    }
    let mut initial_slashes = if path.starts_with('/') { 1 } else { 0 };
    if initial_slashes == 1 && path.starts_with("//") && !path.starts_with("///") {
        initial_slashes = 2;
    }
    let mut comps: Vec<&str> = Vec::new();
    for comp in path.split('/') {
        if comp.is_empty() || comp == "." {
            continue;
        }
        if comp != ".."
            || (initial_slashes == 0 && comps.is_empty())
            || (!comps.is_empty() && comps.last() == Some(&".."))
        {
            comps.push(comp);
        } else if !comps.is_empty() {
            comps.pop();
        }
    }
    let result = "/".repeat(initial_slashes) + &comps.join("/");
    if result.is_empty() {
        ".".to_string()
    } else {
        result
    }
}

/// Python posixpath.dirname.
fn posix_dirname(p: &str) -> String {
    let i = match p.rfind('/') {
        Some(i) => i + 1,
        None => return String::new(),
    };
    let head = &p[..i];
    if head.bytes().all(|c| c == b'/') {
        head.to_string() // all slashes — kept verbatim ("//x" → "//")
    } else {
        head.trim_end_matches('/').to_string()
    }
}

/// urllib.parse.unquote (UTF-8, errors="replace"; '+' stays literal).
fn unquote(s: &str) -> String {
    let b = s.as_bytes();
    let mut out: Vec<u8> = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        if b[i] == b'%' && i + 2 < b.len() {
            if let (Some(h), Some(l)) = (
                (b[i + 1] as char).to_digit(16),
                (b[i + 2] as char).to_digit(16),
            ) {
                out.push((h * 16 + l) as u8);
                i += 3;
                continue;
            }
        }
        out.push(b[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// urllib.parse.urlsplit(href).path — minimal faithful port.
fn urlsplit_path(href: &str) -> &str {
    let s = href.split('#').next().unwrap_or("");
    let s = s.split('?').next().unwrap_or("");
    let bytes = s.as_bytes();
    let mut scheme_end: Option<usize> = None;
    if !bytes.is_empty() && bytes[0].is_ascii_alphabetic() {
        let mut i = 0;
        while i < bytes.len()
            && (bytes[i].is_ascii_alphanumeric() || matches!(bytes[i], b'+' | b'-' | b'.'))
        {
            i += 1;
        }
        if i < bytes.len() && bytes[i] == b':' {
            scheme_end = Some(i + 1);
        }
    }
    let rest = match scheme_end {
        Some(e) => &s[e..],
        None => s,
    };
    if rest.starts_with("//") {
        match rest[2..].find('/') {
            Some(off) => &rest[2 + off..],
            None => "",
        }
    } else {
        rest
    }
}

/// Port of archive._epub_resolve.
fn epub_resolve(base_dir: &str, href: &str) -> String {
    let rel = unquote(urlsplit_path(href));
    if rel.is_empty() {
        return String::new();
    }
    let joined = if !base_dir.is_empty() {
        if rel.starts_with('/') {
            rel.clone()
        } else if base_dir.ends_with('/') {
            format!("{}{}", base_dir, rel)
        } else {
            format!("{}/{}", base_dir, rel)
        }
    } else {
        rel
    };
    posix_normpath(&joined)
}

/// Port of `_epub_spine_images` + `_epub_entries`'s raw-name collection.
/// Returns (raw_infolist_names, spine_resolved_names); spine may be empty
/// (any spine-level failure → Python falls back to natural order of raw).
pub fn epub_raw(path: &Path) -> Option<(Vec<String>, Vec<String>)> {
    let mut f = File::open(path).ok()?;
    let entries = match read_cd(&mut f) {
        Ok(Some(e)) => e,
        _ => return None,
    };
    epub_raw_with(&mut f, &entries)
}

/// `epub_raw` on an already-open file whose central directory is already
/// parsed — the memoized path's single-open form (no second fd, and no
/// window where the file could change between the two opens).
fn epub_raw_with(f: &mut File, entries: &[ZipEntry]) -> Option<(Vec<String>, Vec<String>)> {
    let raw: Vec<String> = entries.iter().map(|e| e.filename.clone()).collect();

    // ElementTree tolerates <!DOCTYPE ...>; roxmltree's default does not.
    // allow_dtd matches ET.fromstring's acceptance for well-formed docs.
    fn parse_xml(b: &[u8]) -> Option<roxmltree::Document<'_>> {
        const OPTS: roxmltree::ParsingOptions = roxmltree::ParsingOptions {
            allow_dtd: true,
            nodes_limit: u32::MAX,
        };
        std::str::from_utf8(b)
            .ok()
            .and_then(|s| roxmltree::Document::parse_with_options(s, OPTS).ok())
    }

    let spine = (|| -> Option<Vec<String>> {
        let read_entry = |f: &mut File, name: &str| -> Option<Vec<u8>> {
            match zip_read_with(f, entries, name) {
                ReadOutcome::Data(b) => Some(b),
                _ => None,
            }
        };
        let container_bytes = read_entry(f, "META-INF/container.xml")?;
        let doc = parse_xml(&container_bytes)?;
        let root_el = doc.root_element();
        // container.find(".//{ns}rootfile") — descendants only, doc order
        let rootfile = doc
            .root()
            .descendants()
            .filter(|n| n.is_element() && n.id() != root_el.id())
            .find(|n| {
                n.tag_name().name() == "rootfile" && n.tag_name().namespace() == Some(NS_CONTAINER)
            })?;
        let full_path = rootfile.attribute("full-path")?;
        if full_path.is_empty() {
            return None;
        }
        let opf_path = posix_normpath(full_path);
        let opf_dir = posix_dirname(&opf_path);
        let opf_bytes = read_entry(f, &opf_path)?;
        let opf = parse_xml(&opf_bytes)?;

        // manifest: opf.iter("{ns}item") — includes the root element
        let mut manifest: std::collections::HashMap<String, String> =
            std::collections::HashMap::new();
        for n in opf.root().descendants() {
            if n.is_element()
                && n.tag_name().name() == "item"
                && n.tag_name().namespace() == Some(NS_OPF)
            {
                if let (Some(id), Some(href)) = (n.attribute("id"), n.attribute("href")) {
                    manifest.insert(id.to_string(), href.to_string());
                }
            }
        }
        let mut out: Vec<String> = Vec::new();
        let itemrefs: Vec<_> = opf
            .root()
            .descendants()
            .filter(|n| {
                n.is_element()
                    && n.tag_name().name() == "itemref"
                    && n.tag_name().namespace() == Some(NS_OPF)
            })
            .collect();
        for r in itemrefs {
            if out.len() >= MAX_ARCHIVE_ENTRIES {
                break;
            }
            let idref = r.attribute("idref").unwrap_or("");
            let href = match manifest.get(idref) {
                Some(h) => h.clone(),
                None => continue,
            };
            let doc_path = epub_resolve(&opf_dir, &href);
            let page_bytes = match read_entry(f, &doc_path) {
                Some(b) => b,
                None => continue,
            };
            let page = match parse_xml(&page_bytes) {
                Some(d) => d,
                None => continue,
            };
            let doc_dir = posix_dirname(&doc_path);
            for el in page.root().descendants() {
                if !el.is_element() {
                    continue;
                }
                let src: Option<String> = match el.tag_name().name() {
                    "img" => el.attribute("src").map(|s| s.to_string()),
                    "image" => {
                        let xlink = el
                            .attributes()
                            .find(|a| a.name() == "href" && a.namespace() == Some(NS_XLINK));
                        match xlink {
                            Some(a) => Some(a.value().to_string()),
                            None => el.attribute("href").map(|s| s.to_string()),
                        }
                    }
                    _ => None,
                };
                if let Some(s) = src {
                    if !s.is_empty() {
                        out.push(epub_resolve(&doc_dir, &s));
                    }
                }
            }
        }
        Some(out)
    })();
    Some((raw, spine.unwrap_or_default()))
}

// ══════════════════════════════════════════════════════════════════════════
// RAR / CBR — port of rarfile RAR3+RAR5 listing (names + is_dir only)
// ══════════════════════════════════════════════════════════════════════════

const RAR_ID: &[u8] = b"Rar!\x1a\x07\x00";
const RAR5_ID: &[u8] = b"Rar!\x1a\x07\x01\x00";
const RAR_SIG_PREFIX: &[u8] = b"Rar!\x1a\x07";
const SFX_MAX_SIZE: usize = 2 * 1024 * 1024;

const RAR_BLOCK_MARK: u8 = 0x72;
const RAR_BLOCK_MAIN: u8 = 0x73;
const RAR_BLOCK_FILE: u8 = 0x74;
const RAR_BLOCK_OLD_EXTRA: u8 = 0x76;
const RAR_BLOCK_OLD_SUB: u8 = 0x77;
const RAR_BLOCK_OLD_AUTH: u8 = 0x79;
const RAR_BLOCK_SUB: u8 = 0x7a;
const RAR_BLOCK_ENDARC: u8 = 0x7b;

const RAR_LONG_BLOCK: u16 = 0x8000;
const RAR_MAIN_COMMENT: u16 = 0x0002;
const RAR_MAIN_SOLID: u16 = 0x0008;
const RAR_MAIN_NEWNUMBERING: u16 = 0x0010;
const RAR_MAIN_PASSWORD: u16 = 0x0080;
const RAR_MAIN_FIRSTVOLUME: u16 = 0x0100;
const RAR_MAIN_ENCRYPTVER: u16 = 0x0200;

const RAR_FILE_SPLIT_BEFORE: u16 = 0x0001;
const RAR_FILE_SPLIT_AFTER: u16 = 0x0002;
const RAR_FILE_PASSWORD: u16 = 0x0004;
const RAR_FILE_COMMENT: u16 = 0x0008;
const RAR_FILE_SOLID: u16 = 0x0010;
const RAR_FILE_DIRECTORY: u16 = 0x00e0;
const RAR_FILE_LARGE: u16 = 0x0100;
const RAR_FILE_UNICODE: u16 = 0x0200;
const RAR_FILE_SALT: u16 = 0x0400;
const RAR_FILE_VERSION: u16 = 0x0800;
const RAR_FILE_EXTTIME: u16 = 0x1000;

const RAR_ENDARC_NEXT_VOLUME: u16 = 0x0001;
const RAR_ENDARC_DATACRC: u16 = 0x0002;
const RAR_ENDARC_VOLNR: u16 = 0x0008;

const RAR_OS_UNIX: u8 = 3;

const RAR5_BLOCK_MAIN: u64 = 1;
const RAR5_BLOCK_FILE: u64 = 2;
const RAR5_BLOCK_SERVICE: u64 = 3;
const RAR5_BLOCK_ENCRYPTION: u64 = 4;
const RAR5_BLOCK_ENDARC: u64 = 5;

const RAR5_BF_EXTRA_DATA: u64 = 0x01;
const RAR5_BF_DATA_AREA: u64 = 0x02;
const RAR5_BF_SPLIT_BEFORE: u64 = 0x08;
const RAR5_BF_SPLIT_AFTER: u64 = 0x10;

const RAR5_MAIN_HAS_VOLNR: u64 = 0x02;
const RAR5_MAIN_SOLID: u64 = 0x04;

const RAR5_FF_ISDIR: u64 = 0x01;
const RAR5_FF_HAS_MTIME: u64 = 0x02;
const RAR5_FF_HAS_CRC32: u64 = 0x04;

const RAR5_COMPR_SOLID: u64 = 0x40;
const RAR5_ENDARC_NEXT_VOL: u64 = 0x01;

const RAR5_XFILE_ENCRYPTION: u64 = 1;
const RAR5_XFILE_HASH: u64 = 2;
const RAR5_XFILE_TIME: u64 = 3;
const RAR5_XFILE_VERSION: u64 = 4;
const RAR5_XFILE_REDIR: u64 = 5;
const RAR5_XFILE_OWNER: u64 = 6;

const RAR5_XTIME_UNIXTIME: u64 = 0x01;
const RAR5_XTIME_HAS_MTIME: u64 = 0x02;
const RAR5_XTIME_HAS_CTIME: u64 = 0x04;
const RAR5_XTIME_HAS_ATIME: u64 = 0x08;
const RAR5_XTIME_UNIXTIME_NS: u64 = 0x10;

const RAR5_XENC_CHECKVAL: u64 = 0x01;
const RAR5_XENC_CIPHER_AES256: u64 = 0;
const RAR5_ENC_FLAG_HAS_CHECKVAL: u64 = 0x01;
const RAR5_XOWNER_UNAME: u64 = 0x01;
const RAR5_XOWNER_GNAME: u64 = 0x02;
const RAR5_XOWNER_UID: u64 = 0x04;
const RAR5_XOWNER_GID: u64 = 0x08;

const RAR_M0: u8 = 0x30;
const RAR_MAX_COMMENT: u64 = 256 * 1024;
const RAR5_MAX_HDR: u64 = 2 * 1024 * 1024;

/// Parse failure channel.
///   `Partial` — like rarfile `_set_error`/EOF: stop looping, keep names so far.
///   `Fatal`   — like a raised exception reaching `_rar_names`: result is [].
enum RarErr {
    Partial,
    Fatal,
}
type RResult<T> = Result<T, RarErr>;

/// Seekable byte source mirroring XFile/B2KFile semantics: a 64KB sliding
/// window plus a *lazy* seek — `seek` only moves the logical position, and
/// the next `read` reuses the window when the target is still inside it.
/// That is what makes header walks over compressed data areas cheap.
struct Fd {
    f: File,
    pos: u64,         // logical position
    buf: Vec<u8>,     // window contents
    buf_start: u64,   // file offset of buf[0]
    buf_avail: usize, // valid bytes in buf
}

// rarfile opens the parse fd with bufsize=1024: header reads are tiny, so a
// small window minimises cold-IO readahead when headers sit far apart.
// Ours is slightly larger to cover dense header clusters in fewer fills —
// and our seek is lazy, so we still pay strictly fewer syscalls than the
// Python BufferedReader(1024) does.
const FD_WIN: usize = 1024;

impl Fd {
    fn open(path: &Path) -> Result<Fd, RarErr> {
        File::open(path)
            .map(|f| Fd {
                f,
                pos: 0,
                buf: Vec::with_capacity(FD_WIN),
                buf_start: 0,
                buf_avail: 0,
            })
            .map_err(|_| RarErr::Partial)
    }
    fn tell(&self) -> u64 {
        self.pos
    }
    /// lazy: logical position only — no I/O.
    fn seek(&mut self, pos: u64) -> Result<(), RarErr> {
        self.pos = pos;
        Ok(())
    }
    /// (re)fill the window starting at self.pos; returns bytes read.
    /// buf stays allocated at FD_WIN; buf_avail tracks the valid prefix.
    fn fill(&mut self) -> Result<usize, RarErr> {
        self.f
            .seek(SeekFrom::Start(self.pos))
            .map_err(|_| RarErr::Partial)?;
        if self.buf.len() != FD_WIN {
            self.buf.resize(FD_WIN, 0);
        }
        let mut got = 0usize;
        while got < FD_WIN {
            match self.f.read(&mut self.buf[got..]) {
                Ok(0) => break,
                Ok(k) => got += k,
                Err(_) => return Err(RarErr::Partial),
            }
        }
        self.buf_start = self.pos;
        self.buf_avail = got;
        Ok(got)
    }
    /// fd.read(n) — may return fewer at EOF (never more than n).
    fn read(&mut self, n: u64) -> Result<Vec<u8>, RarErr> {
        let mut out = Vec::with_capacity(n.min(1 << 20) as usize);
        while (out.len() as u64) < n {
            let wend = self.buf_start + self.buf_avail as u64;
            if self.pos >= self.buf_start && self.pos < wend {
                let idx = (self.pos - self.buf_start) as usize;
                let take = ((wend - self.pos) as usize).min(n as usize - out.len());
                out.extend_from_slice(&self.buf[idx..idx + take]);
                self.pos += take as u64;
            } else if self.fill()? == 0 {
                break; // EOF
            }
        }
        Ok(out)
    }
}

/// rarfile.UnicodeFilename — RAR3 compressed-UTF16 name decompression.
struct UnicodeFilename<'a> {
    std_name: &'a [u8],
    encdata: &'a [u8],
    pos: usize,
    encpos: usize,
    buf: Vec<u8>,
    failed: bool,
}

impl<'a> UnicodeFilename<'a> {
    fn new(name: &'a [u8], encdata: &'a [u8]) -> Self {
        UnicodeFilename {
            std_name: name,
            encdata,
            pos: 0,
            encpos: 0,
            buf: Vec::new(),
            failed: false,
        }
    }
    fn enc_byte(&mut self) -> u8 {
        if self.encpos < self.encdata.len() {
            let c = self.encdata[self.encpos];
            self.encpos += 1;
            c
        } else {
            self.failed = true;
            0
        }
    }
    fn std_byte(&mut self) -> u8 {
        if self.pos < self.std_name.len() {
            self.std_name[self.pos]
        } else {
            self.failed = true;
            b'?'
        }
    }
    fn put(&mut self, lo: u8, hi: u8) {
        self.buf.push(lo);
        self.buf.push(hi);
        self.pos += 1;
    }
    fn decode(&mut self) -> String {
        let hi = self.enc_byte();
        let mut flagbits = 0u32;
        let mut flags = 0u8;
        while self.encpos < self.encdata.len() {
            if flagbits == 0 {
                flags = self.enc_byte();
                flagbits = 8;
            }
            flagbits -= 2;
            let t = (flags >> flagbits) & 3;
            match t {
                0 => {
                    let lo = self.enc_byte();
                    self.put(lo, 0);
                }
                1 => {
                    let lo = self.enc_byte();
                    self.put(lo, hi);
                }
                2 => {
                    let lo = self.enc_byte();
                    let h = self.enc_byte();
                    self.put(lo, h);
                }
                _ => {
                    let n = self.enc_byte();
                    if n & 0x80 != 0 {
                        let c = self.enc_byte();
                        for _ in 0..((n & 0x7f) + 2) {
                            let lo = self.std_byte().wrapping_add(c);
                            self.put(lo, hi);
                        }
                    } else {
                        for _ in 0..(n + 2) {
                            let lo = self.std_byte();
                            self.put(lo, 0);
                        }
                    }
                }
            }
        }
        String::from_utf16_lossy(
            &self
                .buf
                .chunks_exact(2)
                .map(|c| u16::from_le_bytes([c[0], c[1]]))
                .collect::<Vec<u16>>(),
        )
    }
}

/// SFX scan — port of _find_sfx_header. Returns (ver, offset); ver 0 = none.
fn find_sfx(path: &Path) -> Result<(u8, u64), ()> {
    let mut f = File::open(path).map_err(|_| ())?;
    let mut buf: Vec<u8> = Vec::new();
    for step in [64usize, SFX_MAX_SIZE] {
        let mut chunk = vec![0u8; step];
        let mut got = 0usize;
        while got < step {
            match f.read(&mut chunk[got..]) {
                Ok(0) => break,
                Ok(k) => got += k,
                Err(_) => return Err(()),
            }
        }
        if got == 0 {
            break;
        }
        buf.extend_from_slice(&chunk[..got]);
        let mut findpos = 0usize;
        while findpos + RAR_SIG_PREFIX.len() <= buf.len() {
            let rel = buf[findpos..]
                .windows(RAR_SIG_PREFIX.len())
                .position(|w| w == RAR_SIG_PREFIX);
            let pos = match rel {
                Some(p) => findpos + p,
                None => break,
            };
            if buf.len() >= pos + RAR_ID.len() && &buf[pos..pos + RAR_ID.len()] == RAR_ID {
                return Ok((3, pos as u64));
            }
            if buf.len() >= pos + RAR5_ID.len() && &buf[pos..pos + RAR5_ID.len()] == RAR5_ID {
                return Ok((5, pos as u64));
            }
            findpos = pos + RAR_SIG_PREFIX.len();
        }
    }
    Ok((0, 0))
}

/// genericpath._splitext (posix): leading dots in basename don't count.
fn splitext(p: &str) -> (&str, &str) {
    let sep_idx = p.rfind('/');
    let dot_idx = p.rfind('.');
    if let Some(d) = dot_idx {
        if Some(d) > sep_idx.or(Some(0)).map(|x| x) || (dot_idx.is_some() && sep_idx.is_none()) {
            // careful: replicate `dotIndex > sepIndex` (rfind returns -1 → None)
            let sep = sep_idx.map(|i| i as isize).unwrap_or(-1);
            if (d as isize) > sep {
                // skip leading dots of the basename
                let mut fi = (sep + 1) as usize;
                while fi < d {
                    if p.as_bytes()[fi] != b'.' {
                        return (&p[..d], &p[d..]);
                    }
                    fi += 1;
                }
            }
        }
    }
    (p, "")
}

/// rarfile `_inc_volname` — character-level digit carry (+ char inc old-style).
fn inc_volname(volfile: &str, mut i: isize, inc_chars: bool) -> String {
    let mut f: Vec<char> = volfile.chars().collect();
    while i >= 0 {
        let idx = i as usize;
        if f[idx] == '9' {
            f[idx] = '0';
            i -= 1;
            if i < 0 {
                f.insert(0, '1');
            }
        } else if ('0'..='8').contains(&f[idx]) || inc_chars {
            f[idx] = std::char::from_u32(f[idx] as u32 + 1).unwrap_or(f[idx]);
            break;
        } else {
            f.insert(idx + 1, '1');
            break;
        }
    }
    f.into_iter().collect()
}

/// rarfile `_next_newvol` — BadRarName propagates (→ Fatal → []).
fn next_newvol(volfile: &str) -> Result<String, RarErr> {
    let (name, ext) = splitext(volfile);
    let el = ext.to_ascii_lowercase();
    let vf = if el.is_empty() || el == ".exe" || el == ".sfx" {
        format!("{}.rar", name)
    } else {
        volfile.to_string()
    };
    let chars: Vec<char> = vf.chars().collect();
    let mut i = chars.len() as isize - 1;
    while i >= 0 {
        let c = chars[i as usize];
        if c.is_ascii_digit() {
            return Ok(inc_volname(&vf, i, false));
        }
        if c == '/' {
            break;
        }
        i -= 1;
    }
    Err(RarErr::Fatal)
}

/// rarfile `_next_oldvol`.
fn next_oldvol(volfile: &str) -> String {
    let (stem, ext) = splitext(volfile);
    let mut ext = ext.to_string();
    let el = ext.to_ascii_lowercase();
    if el.is_empty() || el == ".exe" || el == ".sfx" {
        ext = ".rar".to_string();
    }
    let echars: Vec<char> = ext.chars().collect();
    let sfx: String = echars.iter().skip(2.min(echars.len())).collect();
    if !sfx.is_empty() && sfx.chars().all(|c| c.is_ascii_digit()) {
        ext = inc_volname(&ext, (echars.len() - 1) as isize, true);
    } else {
        let head: String = echars.iter().take(2.min(echars.len())).collect();
        ext = format!("{}00", head);
    }
    format!("{}{}", stem, ext)
}

// ── RAR3 ─────────────────────────────────────────────────────────────────

#[derive(Default)]
struct R3Header {
    btype: u8,
    flags: u16,
    add_size: u64,
    data_offset: u64,
    filename: String,
    is_dir: bool,
    host_os: u8,
    mode: u32,
    compress_size: u64,
    file_size: u64,
    file_crc: u32,
    compress_type: u8,
    endarc_volnr: Option<u16>,
}

/// `RAR3Parser._parse_file_header` — fields we need for listing.
/// Bounds failures → Partial (struct.error → _set_error → stop, keep names).
fn r3_parse_file_header(h: &mut R3Header, hdata: &[u8], mut pos: usize) -> RResult<usize> {
    let need = |hdata: &[u8], pos: usize, n: usize| -> RResult<()> {
        if pos + n > hdata.len() {
            Err(RarErr::Partial)
        } else {
            Ok(())
        }
    };
    need(hdata, pos, 25)?;
    let fld = &hdata[pos..pos + 25];
    h.compress_size = u32::from_le_bytes(fld[0..4].try_into().unwrap()) as u64;
    h.file_size = u32::from_le_bytes(fld[4..8].try_into().unwrap()) as u64;
    h.host_os = fld[8];
    // fld[13..17] dostime — to_datetime sanitises, never raises
    h.file_crc = u32::from_le_bytes(fld[9..13].try_into().unwrap());
    h.compress_type = fld[18];
    let name_size = u16::from_le_bytes(fld[19..21].try_into().unwrap()) as usize;
    h.mode = u32::from_le_bytes(fld[21..25].try_into().unwrap());
    pos += 25;
    if h.flags & RAR_FILE_LARGE != 0 {
        let (h1, p) = load_le32(hdata, pos).ok_or(RarErr::Partial)?;
        pos = p;
        let (h2, p) = load_le32(hdata, pos).ok_or(RarErr::Partial)?;
        pos = p;
        h.compress_size |= (h1 as u64) << 32;
        h.file_size |= (h2 as u64) << 32;
        h.add_size = h.compress_size;
    }
    need(hdata, pos, name_size)?;
    let name = &hdata[pos..pos + name_size];
    pos += name_size;

    let mut filename: String;
    if h.flags & RAR_FILE_UNICODE != 0 && name.contains(&0) {
        let nul = name.iter().position(|&c| c == 0).unwrap();
        let orig = &name[..nul];
        let mut u = UnicodeFilename::new(orig, &name[nul + 1..]);
        filename = u.decode();
        if u.failed {
            filename = decode_rar3_fallback(orig);
        }
    } else if h.flags & RAR_FILE_UNICODE != 0 {
        filename = decode_utf8_replace(name);
    } else {
        let nul = name.iter().position(|&c| c == 0).unwrap_or(name.len());
        filename = decode_rar3_fallback(&name[..nul]);
    }
    filename = filename.replace('\\', "/");
    filename = filename.trim_end_matches('/').to_string();
    // is_dir: type==FILE && !is_symlink && DIRECTORY flag
    h.is_dir = h.btype == RAR_BLOCK_FILE
        && !(h.host_os == RAR_OS_UNIX && h.mode & 0xF000 == 0xA000)
        && (h.flags & RAR_FILE_DIRECTORY) == RAR_FILE_DIRECTORY;
    if h.is_dir {
        filename.push('/');
    }
    h.filename = filename;
    if h.flags & RAR_FILE_SALT != 0 {
        need(hdata, pos, 8)?;
        pos += 8;
    }
    if h.flags & RAR_FILE_EXTTIME != 0 {
        pos = r3_parse_ext_time(hdata, pos)?;
    }
    Ok(pos)
}

/// `_parse_ext_time`/`_parse_xtime` — position arithmetic only (crc_pos).
/// to_datetime/to_nsdatetime sanitise; the only failure channel is a short
/// read (struct.error → Partial).
fn r3_parse_ext_time(hdata: &[u8], mut pos: usize) -> RResult<usize> {
    let mut flags: u16 = 0;
    if pos + 2 <= hdata.len() {
        flags = u16::from_le_bytes(hdata[pos..pos + 2].try_into().unwrap());
        pos += 2;
    }
    for shift in [12u32, 8, 4, 0] {
        let flag = (flags >> shift) & 0xF;
        if flag & 8 != 0 {
            // mtime slot reuses h.mtime (always set); the other three need a
            // base dostime first.
            if shift != 12 {
                let (_, p) = load_le32(hdata, pos).ok_or(RarErr::Partial)?;
                pos = p;
            }
            let cnt = flag & 3;
            for _ in 0..cnt {
                let (_, p) = load_byte(hdata, pos).ok_or(RarErr::Partial)?;
                pos = p;
            }
        }
    }
    Ok(pos)
}

/// `_parse_subblocks` — only walks record boundaries (comment payloads don't
/// affect listing). struct.error → Partial.
fn r3_parse_subblocks(hdata: &[u8], mut pos: usize) -> RResult<usize> {
    while pos < hdata.len() {
        if pos + 7 > hdata.len() {
            return Err(RarErr::Partial);
        }
        let slen = u16::from_le_bytes(hdata[pos + 5..pos + 7].try_into().unwrap()) as usize;
        let pos_next = pos + slen;
        pos += 7;
        if pos_next < pos {
            break;
        }
        pos = pos_next;
    }
    Ok(pos)
}

/// `RAR3Parser._parse_block_header`. Ok(None) → eof; Err(Partial) → stop too.
fn r3_parse_block_header(fd: &mut Fd) -> RResult<Option<R3Header>> {
    let buf = fd.read(7).map_err(|_| RarErr::Partial)?;
    if buf.is_empty() {
        return Ok(None);
    }
    if buf.len() < 7 {
        return Err(RarErr::Partial);
    }
    let header_crc = u16::from_le_bytes(buf[0..2].try_into().unwrap());
    let btype = buf[2];
    let flags = u16::from_le_bytes(buf[3..5].try_into().unwrap());
    let header_size = u16::from_le_bytes(buf[5..7].try_into().unwrap()) as usize;

    let mut hdata = buf;
    if header_size > 7 {
        let rest = fd
            .read((header_size - 7) as u64)
            .map_err(|_| RarErr::Partial)?;
        hdata.extend_from_slice(&rest);
    }
    let data_offset = fd.tell();
    if hdata.len() != header_size {
        return Err(RarErr::Partial);
    }
    let mut pos = 7usize;
    let mut h = R3Header {
        btype,
        flags,
        data_offset,
        ..Default::default()
    };
    if flags & RAR_LONG_BLOCK != 0 {
        let (v, p) = load_le32(&hdata, pos).ok_or(RarErr::Partial)?;
        pos = p;
        h.add_size = v as u64;
    }
    let crc_pos: usize;
    match btype {
        RAR_BLOCK_MARK => {
            return Ok(Some(h));
        }
        RAR_BLOCK_MAIN => {
            pos += 6;
            if flags & RAR_MAIN_ENCRYPTVER != 0 {
                pos += 1;
            }
            crc_pos = pos;
            if flags & RAR_MAIN_COMMENT != 0 {
                r3_parse_subblocks(&hdata, pos)?;
            }
        }
        RAR_BLOCK_FILE => {
            pos = r3_parse_file_header(&mut h, &hdata, pos - 4)?;
            crc_pos = pos;
            if flags & RAR_FILE_COMMENT != 0 {
                r3_parse_subblocks(&hdata, pos)?;
            }
        }
        RAR_BLOCK_SUB => {
            r3_parse_file_header(&mut h, &hdata, pos - 4)?;
            crc_pos = header_size;
        }
        RAR_BLOCK_OLD_AUTH => {
            pos += 8;
            crc_pos = pos;
        }
        RAR_BLOCK_OLD_EXTRA => {
            pos += 7;
            crc_pos = pos;
        }
        RAR_BLOCK_OLD_SUB => {
            if pos + 3 > hdata.len() {
                return Err(RarErr::Partial);
            }
            let old_sub_type = u16::from_le_bytes(hdata[pos..pos + 2].try_into().unwrap());
            if old_sub_type == 0x101 || old_sub_type == 0x102 {
                return Ok(Some(h)); // skip CRC check
            }
            crc_pos = header_size;
        }
        RAR_BLOCK_ENDARC => {
            if flags & RAR_ENDARC_DATACRC != 0 {
                let (_, p) = load_le32(&hdata, pos).ok_or(RarErr::Partial)?;
                pos = p;
            }
            if flags & RAR_ENDARC_VOLNR != 0 {
                let (v, _) = load_le16(&hdata, pos).ok_or(RarErr::Partial)?;
                h.endarc_volnr = Some(v);
            }
            crc_pos = header_size;
        }
        _ => {
            crc_pos = header_size;
        }
    }
    let crcdat = &hdata[2..crc_pos.min(hdata.len())];
    let calc = (crc32fast::hash(crcdat) & 0xFFFF) as u16;
    if header_crc == calc {
        Ok(Some(h))
    } else {
        Err(RarErr::Partial)
    }
}

// ── RAR5 ─────────────────────────────────────────────────────────────────

#[derive(Clone, Default)]
struct R5Header {
    block_type: u64,
    block_flags: u64,
    flags: u16,
    add_size: u64,
    data_offset: u64,
    filename: String,
    is_dir: bool,
    file_version: bool,
    compress_type: u8,
    compress_size: u64,
    file_size: u64,
    file_crc: u32,
    file_encrypted: bool,
    file_redir: Option<u64>,
    block_extra_size: u64,
    main_has_volnr: bool,
    main_volnr: u64,
    endarc_next_vol: bool,
}

fn r5_load_time(hdata: &[u8], pos: usize, unix: bool) -> RResult<usize> {
    if unix {
        let (v, p) = load_le32(hdata, pos).ok_or(RarErr::Fatal)?;
        if !unixtime_ok(v as i64) {
            return Err(RarErr::Fatal);
        }
        Ok(p)
    } else {
        let (lo, p) = load_le32(hdata, pos).ok_or(RarErr::Fatal)?;
        let (hi, p2) = load_le32(hdata, p).ok_or(RarErr::Fatal)?;
        let val = ((hi as u64) << 32) | lo as u64;
        let secs = (val / 10_000_000) as i64 - 11644473600;
        if !unixtime_ok(secs) {
            return Err(RarErr::Fatal);
        }
        Ok(p2)
    }
}

fn r5_process_extra(h: &mut R5Header, xdata: &[u8]) -> RResult<()> {
    let (xtype, mut pos) = load_vint(xdata, 0).ok_or(RarErr::Fatal)?;
    match xtype {
        RAR5_XFILE_TIME => {
            let (tflags, mut p) = load_vint(xdata, pos).ok_or(RarErr::Fatal)?;
            let unix = tflags & RAR5_XTIME_UNIXTIME != 0;
            if tflags & RAR5_XTIME_HAS_MTIME != 0 {
                p = r5_load_time(xdata, p, unix)?;
            }
            if tflags & RAR5_XTIME_HAS_CTIME != 0 {
                p = r5_load_time(xdata, p, unix)?;
            }
            if tflags & RAR5_XTIME_HAS_ATIME != 0 {
                p = r5_load_time(xdata, p, unix)?;
            }
            if tflags & RAR5_XTIME_UNIXTIME_NS != 0 {
                if tflags & RAR5_XTIME_HAS_MTIME != 0 {
                    let (_, q) = load_le32(xdata, p).ok_or(RarErr::Fatal)?;
                    p = q;
                }
                if tflags & RAR5_XTIME_HAS_CTIME != 0 {
                    let (_, q) = load_le32(xdata, p).ok_or(RarErr::Fatal)?;
                    p = q;
                }
                if tflags & RAR5_XTIME_HAS_ATIME != 0 {
                    let (_, q) = load_le32(xdata, p).ok_or(RarErr::Fatal)?;
                    p = q;
                }
            }
            let _ = p;
            pos = xdata.len(); // consumed
            let _ = pos;
        }
        RAR5_XFILE_ENCRYPTION => {
            let (_algo, p) = load_vint(xdata, pos).ok_or(RarErr::Fatal)?;
            pos = p;
            let (eflags, p) = load_vint(xdata, pos).ok_or(RarErr::Fatal)?;
            pos = p;
            let (_kdf, p) = load_byte(xdata, pos).ok_or(RarErr::Fatal)?;
            pos = p;
            let (_, p) = load_bytes(xdata, 16, pos).ok_or(RarErr::Fatal)?;
            pos = p;
            let (_, p) = load_bytes(xdata, 16, pos).ok_or(RarErr::Fatal)?;
            pos = p;
            if eflags & RAR5_XENC_CHECKVAL != 0 {
                let (_, _) = load_bytes(xdata, 12, pos).ok_or(RarErr::Fatal)?;
            }
            h.file_encrypted = true;
            h.flags |= RAR_FILE_PASSWORD;
        }
        RAR5_XFILE_HASH => {
            let (hash_type, mut p) = load_vint(xdata, pos).ok_or(RarErr::Fatal)?;
            if hash_type == 0 {
                let (_, q) = load_bytes(xdata, 32, p).ok_or(RarErr::Fatal)?;
                p = q;
            }
            let _ = p;
        }
        RAR5_XFILE_VERSION => {
            let (_, p) = load_vint(xdata, pos).ok_or(RarErr::Fatal)?;
            let (_, _) = load_vint(xdata, p).ok_or(RarErr::Fatal)?;
            h.file_version = true;
        }
        RAR5_XFILE_REDIR => {
            let (rtype, p) = load_vint(xdata, pos).ok_or(RarErr::Fatal)?;
            pos = p;
            let (_rflags, p) = load_vint(xdata, pos).ok_or(RarErr::Fatal)?;
            pos = p;
            let (_name, _) = load_vstr(xdata, pos).ok_or(RarErr::Fatal)?;
            h.file_redir = Some(rtype);
        }
        RAR5_XFILE_OWNER => {
            let (oflags, mut p) = load_vint(xdata, pos).ok_or(RarErr::Fatal)?;
            if oflags & RAR5_XOWNER_UNAME != 0 {
                let (_, q) = load_vstr(xdata, p).ok_or(RarErr::Fatal)?;
                p = q;
            }
            if oflags & RAR5_XOWNER_GNAME != 0 {
                let (_, q) = load_vstr(xdata, p).ok_or(RarErr::Fatal)?;
                p = q;
            }
            if oflags & RAR5_XOWNER_UID != 0 {
                let (_, q) = load_vint(xdata, p).ok_or(RarErr::Fatal)?;
                p = q;
            }
            if oflags & RAR5_XOWNER_GID != 0 {
                let (_, _) = load_vint(xdata, p).ok_or(RarErr::Fatal)?;
            }
        }
        _ => {}
    }
    Ok(())
}

/// RAR5 `_parse_file_block` (file + service share it).
fn r5_parse_file_block(h: &mut R5Header, hdata: &[u8], mut pos: usize) -> RResult<()> {
    let (file_flags, p) = load_vint(hdata, pos).ok_or(RarErr::Fatal)?;
    pos = p;
    let (fsz, p) = load_vint(hdata, pos).ok_or(RarErr::Fatal)?;
    pos = p;
    h.file_size = fsz;
    let (_mode, p) = load_vint(hdata, pos).ok_or(RarErr::Fatal)?;
    pos = p;
    if file_flags & RAR5_FF_HAS_MTIME != 0 {
        pos = r5_load_time(hdata, pos, true)?;
    }
    if file_flags & RAR5_FF_HAS_CRC32 != 0 {
        let (v, p) = load_le32(hdata, pos).ok_or(RarErr::Fatal)?;
        h.file_crc = v;
        pos = p;
    }
    let (compress_flags, p) = load_vint(hdata, pos).ok_or(RarErr::Fatal)?;
    pos = p;
    let (_host_os, p) = load_vint(hdata, pos).ok_or(RarErr::Fatal)?;
    pos = p;
    let (name, p) = load_vstr(hdata, pos).ok_or(RarErr::Fatal)?;
    pos = p;
    let nul = name.iter().position(|&c| c == 0).unwrap_or(name.len());
    let mut filename = decode_utf8_replace(&name[..nul]);
    filename = filename.trim_end_matches('/').to_string();
    h.compress_type = RAR_M0 + (((compress_flags >> 7) & 7) as u8);

    if h.block_extra_size > 0 {
        while pos < hdata.len().saturating_sub(1) {
            let (xsize, p) = load_vint(hdata, pos).ok_or(RarErr::Fatal)?;
            pos = p;
            let (xdata, p) = load_bytes(hdata, xsize as usize, pos).ok_or(RarErr::Fatal)?;
            pos = p;
            r5_process_extra(h, xdata)?;
        }
    }
    if h.block_flags & RAR5_BF_SPLIT_BEFORE != 0 {
        h.flags |= RAR_FILE_SPLIT_BEFORE;
    }
    if h.block_flags & RAR5_BF_SPLIT_AFTER != 0 {
        h.flags |= RAR_FILE_SPLIT_AFTER;
    }
    let is_dir = file_flags & RAR5_FF_ISDIR != 0 && h.file_redir.is_none();
    if is_dir {
        h.flags |= RAR_FILE_DIRECTORY;
        filename.push('/');
    }
    if compress_flags & RAR5_COMPR_SOLID != 0 {
        h.flags |= RAR_FILE_SOLID;
    }
    h.is_dir = is_dir;
    h.filename = filename;
    Ok(())
}

/// `RAR5Parser._parse_block_header`.
/// `enc` mirrors `_hdrenc_main`: once set, subsequent headers → None → break.
fn r5_parse_block_header(fd: &mut Fd, enc: &mut bool) -> RResult<Option<R5Header>> {
    if *enc {
        return Ok(None);
    }
    let mut start = fd.read(5).map_err(|_| RarErr::Partial)?;
    if start.len() < 5 {
        return Err(RarErr::Partial); // EOF → _set_error → stop
    }
    while *start.last().unwrap() & 0x80 != 0 {
        // The hdrlen vint is ≤11 bytes (load_vint); an 0x80-padded file
        // would grow `start` byte-at-a-time past any header bound before
        // load_vint could reject it.
        if start.len() >= 16 {
            return Err(RarErr::Partial);
        }
        let b = fd.read(1).map_err(|_| RarErr::Partial)?;
        if b.is_empty() {
            return Err(RarErr::Partial);
        }
        start.push(b[0]);
    }
    let mut pos = 4usize;
    let (hdrlen, p) = load_vint(&start, pos).ok_or(RarErr::Partial)?;
    pos = p;
    if hdrlen > RAR5_MAX_HDR {
        return Err(RarErr::Partial);
    }
    let header_size = pos + hdrlen as usize;
    let mut hdata = start;
    if header_size > hdata.len() {
        let rest = fd
            .read((header_size - hdata.len()) as u64)
            .map_err(|_| RarErr::Partial)?;
        hdata.extend_from_slice(&rest);
    }
    let data_offset = fd.tell();
    if hdata.len() != header_size {
        return Err(RarErr::Partial);
    }
    let header_crc = u32::from_le_bytes(hdata[0..4].try_into().unwrap());
    if header_crc != crc32fast::hash(&hdata[4..]) {
        return Err(RarErr::Partial); // CRC error → _set_error → eof
    }
    // _parse_block_common: crc(4) hdrlen(vint) type(vint) flags(vint) [extra] [data]
    pos = 4;
    let (_hdrlen2, p) = load_vint(&hdata, pos).ok_or(RarErr::Partial)?;
    pos = p;
    let (block_type, p) = load_vint(&hdata, pos).ok_or(RarErr::Partial)?;
    pos = p;
    if !matches!(
        block_type,
        RAR5_BLOCK_MAIN
            | RAR5_BLOCK_FILE
            | RAR5_BLOCK_SERVICE
            | RAR5_BLOCK_ENCRYPTION
            | RAR5_BLOCK_ENDARC
    ) {
        return Ok(None); // unknown type → h=None → stop
    }
    let mut h = R5Header {
        block_type,
        data_offset,
        ..Default::default()
    };
    let (bflags, p) = load_vint(&hdata, pos).ok_or(RarErr::Fatal)?;
    pos = p;
    h.block_flags = bflags;
    if bflags & RAR5_BF_EXTRA_DATA != 0 {
        let (v, p) = load_vint(&hdata, pos).ok_or(RarErr::Fatal)?;
        pos = p;
        h.block_extra_size = v;
    }
    if bflags & RAR5_BF_DATA_AREA != 0 {
        let (v, p) = load_vint(&hdata, pos).ok_or(RarErr::Fatal)?;
        pos = p;
        h.add_size = v;
        h.compress_size = v;
        h.flags |= RAR_LONG_BLOCK;
    }
    match block_type {
        RAR5_BLOCK_MAIN => {
            let (mflags, mut p) = load_vint(&hdata, pos).ok_or(RarErr::Fatal)?;
            if mflags & RAR5_MAIN_HAS_VOLNR != 0 {
                let (v, q) = load_vint(&hdata, p).ok_or(RarErr::Fatal)?;
                p = q;
                h.main_has_volnr = true;
                h.main_volnr = v;
            }
            let _ = p;
            h.flags |= RAR_MAIN_NEWNUMBERING;
            if mflags & RAR5_MAIN_SOLID != 0 {
                h.flags |= RAR_MAIN_SOLID;
            }
            if *enc {
                h.flags |= RAR_MAIN_PASSWORD;
            }
            if mflags & RAR5_MAIN_HAS_VOLNR == 0 {
                h.flags |= RAR_MAIN_FIRSTVOLUME;
            }
        }
        RAR5_BLOCK_FILE | RAR5_BLOCK_SERVICE => {
            r5_parse_file_block(&mut h, &hdata, pos)?;
        }
        RAR5_BLOCK_ENCRYPTION => {
            let (algo, mut p) = load_vint(&hdata, pos).ok_or(RarErr::Fatal)?;
            let (eflags, q) = load_vint(&hdata, p).ok_or(RarErr::Fatal)?;
            p = q;
            let (_kdf, q) = load_byte(&hdata, p).ok_or(RarErr::Fatal)?;
            p = q;
            let (_, q) = load_bytes(&hdata, 16, p).ok_or(RarErr::Fatal)?;
            p = q;
            if eflags & RAR5_ENC_FLAG_HAS_CHECKVAL != 0 {
                let (_, q) = load_bytes(&hdata, 12, p).ok_or(RarErr::Fatal)?;
                p = q;
            }
            let _ = p;
            if algo != RAR5_XENC_CIPHER_AES256 {
                return Err(RarErr::Fatal); // BadRarFile → []
            }
            *enc = true; // _hdrenc_main → subsequent headers → None → break
        }
        RAR5_BLOCK_ENDARC => {
            let (eflags, _p) = load_vint(&hdata, pos).ok_or(RarErr::Fatal)?;
            if eflags & RAR5_ENDARC_NEXT_VOL != 0 {
                h.endarc_next_vol = true;
            }
        }
        _ => unreachable!(),
    }
    Ok(Some(h))
}

// ══════════════════════════════════════════════════════════════════════════
// Shared driver — mirrors CommonParser._parse_real for names-only listing
// ══════════════════════════════════════════════════════════════════════════

struct Entry {
    filename: String,
    is_dir: bool,
    /// FILE-header CRC32 (0 when the RAR5 header carries none) and the
    /// listed unpacked size — the name-independent alignment check for
    /// `rar_read_ordinal` (unrar's own decode can't be trusted).
    file_crc: u32,
    unpacked_size: u64,
    /// Index among FILE headers unrar's Process walk yields — every file
    /// block counts (version-marked `name;N` included), SPLIT_BEFORE
    /// continuation headers excluded (skipped without counting on the
    /// unrar side).
    hdr_idx: usize,
}

fn rar3_names(path: &Path, sfx_offset: u64) -> RResult<(Vec<Entry>, bool)> {
    let mut fd = Fd::open(path)?;
    fd.seek(sfx_offset)?;
    let sig = fd.read(7)?;
    if sig.as_slice() != RAR_ID {
        return Err(RarErr::Fatal); // NotRarFile → []
    }
    let mut entries: Vec<Entry> = Vec::new();
    let mut hdr_idx = 0usize;
    let mut volume = 0u32;
    let mut more_vols = false;
    let mut needs_upstream = false;
    let mut endarc = false;
    let mut volfile = path.to_path_buf();
    let mut main_flags: Option<u16> = None;
    let mut raise_need_first_vol = false;

    loop {
        let h: Option<R3Header> = if endarc {
            None
        } else if main_flags
            .map(|f| f & RAR_MAIN_PASSWORD != 0)
            .unwrap_or(false)
        {
            None // encrypted headers, no password → _parse_header returns None
        } else {
            match r3_parse_block_header(&mut fd) {
                Ok(v) => v,
                Err(RarErr::Partial) => None,
                Err(RarErr::Fatal) => return Err(RarErr::Fatal),
            }
        };
        let h = match h {
            Some(h) => h,
            None => {
                if raise_need_first_vol {
                    return Err(RarErr::Fatal); // NeedFirstVolume → []
                }
                if more_vols {
                    volume += 1;
                    let next = match main_flags {
                        // _main unset → AttributeError in rarfile → []
                        None => return Err(RarErr::Fatal),
                        Some(f) if f & RAR_MAIN_NEWNUMBERING != 0 => {
                            next_newvol(volfile.to_str().ok_or(RarErr::Fatal)?)?
                        }
                        _ => next_oldvol(volfile.to_str().ok_or(RarErr::Fatal)?),
                    };
                    let np = PathBuf::from(&next);
                    match Fd::open(&np) {
                        Ok(mut nfd) => {
                            let s = nfd.read(7)?;
                            if s.as_slice() != RAR_ID {
                                break; // invalid volume sig → _set_error → stop
                            }
                            fd = nfd;
                            volfile = np;
                            more_vols = false;
                            endarc = false;
                            main_flags = None;
                            continue;
                        }
                        Err(_) => break, // cannot open next volume → stop
                    }
                }
                break;
            }
        };
        match h.btype {
            RAR_BLOCK_MAIN if main_flags.is_none() => {
                main_flags = Some(h.flags);
                if volume == 0
                    && (h.flags & RAR_MAIN_NEWNUMBERING) != 0
                    && (h.flags & RAR_MAIN_FIRSTVOLUME) == 0
                {
                    raise_need_first_vol = true; // delayed until ENDARC volnr
                }
                if h.flags & RAR_MAIN_PASSWORD != 0 {
                    break; // _needs_password, no password → stop
                }
            }
            RAR_BLOCK_ENDARC => {
                if h.flags & RAR_ENDARC_NEXT_VOLUME != 0 {
                    more_vols = true;
                    needs_upstream = true;
                }
                endarc = true;
                if raise_need_first_vol && h.flags & RAR_ENDARC_VOLNR != 0 {
                    return Err(RarErr::Fatal); // NeedFirstVolume → []
                }
            }
            RAR_BLOCK_FILE => {
                if h.flags & RAR_FILE_SPLIT_AFTER != 0 {
                    more_vols = true;
                    needs_upstream = true;
                }
                if volume == 0 && h.flags & RAR_FILE_SPLIT_BEFORE != 0 {
                    raise_need_first_vol = true;
                }
            }
            _ => {}
        }
        // process_entry: FILE blocks only; SPLIT_BEFORE merges into
        // previous. hdr_idx counts every FILE header unrar's Process
        // walk yields — version-marked `name;N` included — minus the
        // continuation headers the read side skips without counting.
        if h.btype == RAR_BLOCK_FILE && h.flags & RAR_FILE_SPLIT_BEFORE == 0 {
            if h.flags & RAR_FILE_VERSION == 0 {
                entries.push(Entry {
                    filename: h.filename.clone(),
                    is_dir: h.is_dir,
                    file_crc: h.file_crc,
                    unpacked_size: h.file_size,
                    hdr_idx,
                });
            }
            hdr_idx += 1;
        }
        // SUB "CMT" comment decode is skipped — it cannot affect the listing.
        if h.add_size > 0 {
            fd.seek(h.data_offset + h.add_size)?;
        }
    }
    Ok((entries, needs_upstream))
}

fn rar5_names(path: &Path, sfx_offset: u64) -> RResult<(Vec<Entry>, bool)> {
    let mut fd = Fd::open(path)?;
    fd.seek(sfx_offset)?;
    let sig = fd.read(8)?;
    if sig.as_slice() != RAR5_ID {
        return Err(RarErr::Fatal);
    }
    let mut entries: Vec<Entry> = Vec::new();
    let mut hdr_idx = 0usize;
    let mut volume = 0u32;
    let mut more_vols = false;
    let mut needs_upstream = false;
    let mut endarc = false;
    let mut volfile = path.to_path_buf();
    let mut main_seen = false;
    let mut enc = false;
    let mut raise_need_first_vol = false;

    loop {
        let h: Option<R5Header> = if endarc {
            None
        } else {
            match r5_parse_block_header(&mut fd, &mut enc) {
                Ok(v) => v,
                Err(RarErr::Partial) => None,
                Err(RarErr::Fatal) => return Err(RarErr::Fatal),
            }
        };
        let h = match h {
            Some(h) => h,
            None => {
                if raise_need_first_vol {
                    return Err(RarErr::Fatal);
                }
                if more_vols {
                    volume += 1;
                    if !main_seen {
                        return Err(RarErr::Fatal); // _main None → AttributeError
                    }
                    let next = next_newvol(volfile.to_str().ok_or(RarErr::Fatal)?)?;
                    let np = PathBuf::from(&next);
                    match Fd::open(&np) {
                        Ok(mut nfd) => {
                            let s = nfd.read(8)?;
                            if s.as_slice() != RAR5_ID {
                                break;
                            }
                            fd = nfd;
                            volfile = np;
                            more_vols = false;
                            endarc = false;
                            main_seen = false;
                            enc = false;
                            continue;
                        }
                        Err(_) => break,
                    }
                }
                break;
            }
        };
        match h.block_type {
            RAR5_BLOCK_MAIN if !main_seen => {
                main_seen = true;
                if volume == 0 && h.main_has_volnr && h.main_volnr > 0 {
                    // Opened mid-set → rarfile NeedFirstVolume → []
                    return Err(RarErr::Fatal);
                }
                if h.flags & RAR_MAIN_PASSWORD != 0 {
                    break; // _needs_password, no password → stop
                }
            }
            RAR5_BLOCK_ENDARC => {
                if h.endarc_next_vol {
                    more_vols = true;
                    needs_upstream = true;
                }
                endarc = true;
            }
            RAR5_BLOCK_FILE => {
                if h.block_flags & RAR5_BF_SPLIT_AFTER != 0 {
                    more_vols = true;
                    needs_upstream = true;
                }
                if volume == 0 && h.block_flags & RAR5_BF_SPLIT_BEFORE != 0 {
                    raise_need_first_vol = true;
                }
            }
            _ => {}
        }
        // process_entry
        match h.block_type {
            RAR5_BLOCK_FILE => {
                // Same counting contract as the RAR3 walk: every FILE
                // header unrar yields except SPLIT_BEFORE continuations.
                if h.block_flags & RAR5_BF_SPLIT_BEFORE == 0 {
                    if !h.file_version {
                        entries.push(Entry {
                            filename: h.filename.clone(),
                            is_dir: h.is_dir,
                            file_crc: h.file_crc,
                            unpacked_size: h.file_size,
                            hdr_idx,
                        });
                    }
                    hdr_idx += 1;
                }
            }
            RAR5_BLOCK_SERVICE if h.filename == "CMT" => {
                // _load_comment guards that can raise → replicate fatal paths
                if h.block_flags & (RAR5_BF_SPLIT_BEFORE | RAR5_BF_SPLIT_AFTER) == 0
                    && h.compress_type == RAR_M0
                    && h.compress_size <= RAR_MAX_COMMENT
                    && h.file_size <= RAR_MAX_COMMENT
                {
                    if h.file_encrypted {
                        return Err(RarErr::Fatal); // pwd=None → AttributeError
                    }
                    let data = fd.read(h.file_size)?;
                    if data.len() as u64 != h.file_size {
                        return Err(RarErr::Fatal);
                    }
                    let end = data.iter().position(|&c| c == 0).unwrap_or(data.len());
                    if std::str::from_utf8(&data[..end]).is_err() {
                        return Err(RarErr::Fatal); // strict utf-8 decode
                    }
                }
            }
            _ => {}
        }
        if h.add_size > 0 {
            fd.seek(h.data_offset + h.add_size)?;
        }
    }
    Ok((entries, needs_upstream))
}

// ── #403 multipart store-concat ──────────────────────────────────────────
//
// `store` (uncompressed) members split across volumes concatenate raw:
// rarfile's DirectReader does exactly this in pure Python, so bytes are
// identical without touching the unrar dll (whose UCM_CHANGEVOLUME path
// CRC-fails our minimal synthetic headers but chains real `rar` output
// fine — the ordinal path below still covers compressed members).
// Returns `Some` only for proven-identical store reads; anything else is
// `None` so callers fall through to unrar-ordinal → upstream proxy.

/// One raw data part of a store member: (volume file, data offset, length).
struct StorePart {
    volfile: PathBuf,
    offset: u64,
    len: u64,
}

fn read_store_parts(parts: &[StorePart], total: u64, crc: u32) -> Option<Vec<u8>> {
    use std::io::{Read, Seek, SeekFrom};
    // `total`/`p.len` come from archive headers and size both `out` and
    // each part buffer — bound them before they can allocate.
    if total > MAX_ENTRY_BYTES {
        return None;
    }
    let mut out = Vec::with_capacity(total.min(64 << 20) as usize);
    for p in parts {
        let mut f = std::fs::File::open(&p.volfile).ok()?;
        // A part longer than the bytes left in its own volume can never
        // satisfy read_exact — refuse it before it sizes the buffer.
        let avail = f.metadata().ok()?.len().saturating_sub(p.offset);
        if p.len > avail {
            return None;
        }
        f.seek(SeekFrom::Start(p.offset)).ok()?;
        let mut buf = vec![0u8; p.len as usize];
        f.read_exact(&mut buf).ok()?;
        out.extend_from_slice(&buf);
    }
    if out.len() as u64 != total {
        return None;
    }
    if crc != 0 && crc32fast::hash(&out) != crc {
        return None;
    }
    Some(out)
}

/// RAR5 multipart store read for `inner`: walks volumes like `rar5_names`,
/// collecting raw parts. `None` = not found / not store / inconsistent —
/// caller falls through to unrar-ordinal.
fn rar5_read_store(path: &Path, sfx_offset: u64, inner: &str) -> Option<Vec<u8>> {
    let mut fd = Fd::open(path).ok()?;
    fd.seek(sfx_offset).ok()?;
    let sig = fd.read(8).ok()?;
    if sig.as_slice() != RAR5_ID {
        return None;
    }
    let mut parts: Vec<StorePart> = Vec::new();
    let mut want_size: Option<u64> = None;
    let mut want_crc: u32 = 0;
    let mut volume = 0u32;
    let mut more_vols = false;
    let mut endarc = false;
    let mut volfile = path.to_path_buf();
    let mut main_seen = false;
    let mut enc = false;
    let mut raise_need_first_vol = false;

    loop {
        let h: Option<R5Header> = if endarc {
            None
        } else {
            match r5_parse_block_header(&mut fd, &mut enc) {
                Ok(v) => v,
                Err(RarErr::Partial) => None,
                Err(RarErr::Fatal) => return None,
            }
        };
        let h = match h {
            Some(h) => h,
            None => {
                if raise_need_first_vol {
                    return None; // opened mid-set for a split file
                }
                if more_vols {
                    volume += 1;
                    if !main_seen {
                        return None;
                    }
                    let next = next_newvol(volfile.to_str()?).ok()?;
                    let np = PathBuf::from(&next);
                    match Fd::open(&np) {
                        Ok(mut nfd) => {
                            let s = nfd.read(8).ok()?;
                            if s.as_slice() != RAR5_ID {
                                break;
                            }
                            fd = nfd;
                            volfile = np;
                            more_vols = false;
                            endarc = false;
                            main_seen = false;
                            enc = false;
                            continue;
                        }
                        Err(_) => break,
                    }
                }
                break;
            }
        };
        match h.block_type {
            RAR5_BLOCK_MAIN if !main_seen => {
                main_seen = true;
                if volume == 0 && h.main_has_volnr && h.main_volnr > 0 {
                    return None;
                }
                if h.flags & RAR_MAIN_PASSWORD != 0 {
                    break;
                }
            }
            RAR5_BLOCK_ENDARC => {
                if h.endarc_next_vol {
                    more_vols = true;
                }
                endarc = true;
            }
            RAR5_BLOCK_FILE => {
                if h.block_flags & RAR5_BF_SPLIT_AFTER != 0 {
                    more_vols = true;
                }
                if volume == 0 && h.block_flags & RAR5_BF_SPLIT_BEFORE != 0 {
                    raise_need_first_vol = true;
                }
            }
            _ => {}
        }
        if h.block_type == RAR5_BLOCK_FILE && h.filename == inner {
            if h.is_dir || h.file_version || h.file_encrypted || h.file_redir.is_some() {
                return None;
            }
            if h.compress_type != RAR_M0 {
                return None; // compressed → unrar-ordinal path
            }
            match want_size {
                Some(ws) if ws != h.file_size || want_crc != h.file_crc => return None,
                _ => {}
            }
            want_size = Some(h.file_size);
            want_crc = h.file_crc;
            parts.push(StorePart {
                volfile: volfile.clone(),
                offset: h.data_offset,
                len: h.add_size,
            });
        }
        if h.add_size > 0 {
            // saturating: crafted near-u64::MAX offsets must not wrap in
            // debug builds — the seek just fails later either way.
            fd.seek(h.data_offset.saturating_add(h.add_size)).ok()?;
        }
    }
    let total = want_size?;
    // Duplicates without split flags are separate files (last wins per
    // rarfile `_info_map`); splits concatenate. A single non-split part
    // reads directly; split parts must be >1 (a lone SPLIT_AFTER with a
    // missing continuation volume fails the size check below).
    if parts.len() == 1 {
        // If the lone header carries a split flag, its counterpart volume
        // is missing → size mismatch → None.
        read_store_parts(&parts, total, want_crc)
    } else if parts.is_empty() {
        None
    } else {
        read_store_parts(&parts, total, want_crc)
    }
}

/// RAR3 multipart store read for `inner`: same contract as RAR5 above.
fn rar3_read_store(path: &Path, sfx_offset: u64, inner: &str) -> Option<Vec<u8>> {
    let mut fd = Fd::open(path).ok()?;
    fd.seek(sfx_offset).ok()?;
    let sig = fd.read(7).ok()?;
    if sig.as_slice() != RAR_ID {
        return None;
    }
    let mut parts: Vec<StorePart> = Vec::new();
    let mut want_size: Option<u64> = None;
    let mut want_crc: u32 = 0;
    let mut volume = 0u32;
    let mut more_vols = false;
    let mut endarc = false;
    let mut volfile = path.to_path_buf();
    let mut main_flags: Option<u16> = None;
    let mut raise_need_first_vol = false;

    loop {
        let h: Option<R3Header> = if endarc {
            None
        } else if main_flags
            .map(|f| f & RAR_MAIN_PASSWORD != 0)
            .unwrap_or(false)
        {
            None
        } else {
            match r3_parse_block_header(&mut fd) {
                Ok(v) => v,
                Err(RarErr::Partial) => None,
                Err(RarErr::Fatal) => return None,
            }
        };
        let h = match h {
            Some(h) => h,
            None => {
                if raise_need_first_vol {
                    return None;
                }
                if more_vols {
                    volume += 1;
                    let next = match main_flags {
                        None => return None,
                        Some(f) if f & RAR_MAIN_NEWNUMBERING != 0 => {
                            next_newvol(volfile.to_str()?).ok()?
                        }
                        _ => next_oldvol(volfile.to_str()?),
                    };
                    let np = PathBuf::from(&next);
                    match Fd::open(&np) {
                        Ok(mut nfd) => {
                            let s = nfd.read(7).ok()?;
                            if s.as_slice() != RAR_ID {
                                break;
                            }
                            fd = nfd;
                            volfile = np;
                            more_vols = false;
                            endarc = false;
                            main_flags = None;
                            continue;
                        }
                        Err(_) => break,
                    }
                }
                break;
            }
        };
        match h.btype {
            RAR_BLOCK_MAIN if main_flags.is_none() => {
                main_flags = Some(h.flags);
                if volume == 0
                    && (h.flags & RAR_MAIN_NEWNUMBERING) != 0
                    && (h.flags & RAR_MAIN_FIRSTVOLUME) == 0
                {
                    raise_need_first_vol = true;
                }
                if h.flags & RAR_MAIN_PASSWORD != 0 {
                    break;
                }
            }
            RAR_BLOCK_ENDARC => {
                if h.flags & RAR_ENDARC_NEXT_VOLUME != 0 {
                    more_vols = true;
                }
                endarc = true;
                if raise_need_first_vol && h.flags & RAR_ENDARC_VOLNR != 0 {
                    return None;
                }
            }
            RAR_BLOCK_FILE => {
                if h.flags & RAR_FILE_SPLIT_AFTER != 0 {
                    more_vols = true;
                }
                if volume == 0 && h.flags & RAR_FILE_SPLIT_BEFORE != 0 {
                    raise_need_first_vol = true;
                }
            }
            _ => {}
        }
        if h.btype == RAR_BLOCK_FILE && h.filename == inner {
            if h.is_dir {
                return None;
            }
            if h.flags & RAR_FILE_PASSWORD != 0 {
                return None;
            }
            if h.flags & RAR_FILE_VERSION != 0 {
                continue; // version-marked `name;N` — not servable, like listing
            }
            if h.compress_type != RAR_M0 {
                return None; // compressed → unrar-ordinal path
            }
            match want_size {
                Some(ws) if ws != h.file_size || want_crc != h.file_crc => return None,
                _ => {}
            }
            want_size = Some(h.file_size);
            want_crc = h.file_crc;
            parts.push(StorePart {
                volfile: volfile.clone(),
                offset: h.data_offset,
                len: h.add_size,
            });
        }
        // SUB "CMT" payloads don't affect store reads — skip data area.
        if h.add_size > 0 {
            fd.seek(h.data_offset.saturating_add(h.add_size)).ok()?;
        }
    }
    let total = want_size?;
    if parts.is_empty() {
        None
    } else {
        read_store_parts(&parts, total, want_crc)
    }
}

/// Full member listing with the extraction-side metadata — crc/size for
/// the misalignment check, `hdr_idx` (the ordinal unrar's walk uses), and
/// `needs_upstream`: a multipart set whose store members are all present
/// reads natively via store-concat (#403); compressed members and sets
/// with missing volumes need upstream 7z (the bundled unrar aborts on
/// some compressed multipart — never chained for multipart).
/// `None` → Python fallback (rarfile decides).
fn rar_entries(path: &Path) -> Option<(Vec<Entry>, bool)> {
    let (ver, ofs) = match find_sfx(path) {
        Ok(v) => v,
        Err(_) => return None,
    };
    let r = match ver {
        3 => rar3_names(path, ofs),
        5 => rar5_names(path, ofs),
        _ => return Some((Vec::new(), false)), // NotRarFile → []
    };
    match r {
        Ok(t) => Some(t),
        Err(RarErr::Fatal) => Some((Vec::new(), false)), // raised → rarfile → []
        Err(RarErr::Partial) => None,                    // fd-level failure → Python decides
    }
}

/// `rar_names(path)` → (filename, is_dir) pairs in header order.
/// None → Python fallback (rarfile decides).
pub fn rar_names(path: &Path) -> Option<Vec<(String, bool)>> {
    rar_entries(path).map(|(es, _)| es.into_iter().map(|e| (e.filename, e.is_dir)).collect())
}

/// `true` when the archive is a multipart set — store reads go native
/// (#403 store-concat); anything else declines on miss so routes
/// answer 501 (compressed multipart is never sent to the bundled
/// unrar — process-abort risk). #532: no upstream exists anymore.
pub fn rar_needs_external_7z(path: &Path) -> bool {
    match open_archive(path) {
        Some(oa) => oa.rar_needs_external_7z(),
        None => rar_entries(path).map(|(_, nu)| nu).unwrap_or(false),
    }
}

/// `_read_rar`'s extraction half, in-process: the member is selected by
/// ORDINAL in the ported listing, not by name — the dll's own name decode
/// (ACTW_OEM under the C locale for RAR3, plus RAR5 sanitizing) produces
/// different strings than `decode_rar3_fallback`, so name comparison
/// 404s every non-ASCII member. rarfile's `_info_map` overwrite gives
/// LAST-duplicate-wins, hence `rposition`.
pub fn rar_read_entry(path: &Path, inner: &str) -> Option<Vec<u8>> {
    let (entries, needs_upstream) = rar_entries(path)?;
    if needs_upstream {
        // #403: multipart store members concat raw parts (DirectReader
        // parity). Anything else (compressed/encrypted/missing volumes)
        // returns None so routes proxy to upstream 7z — the bundled
        // unrar's UCM_CHANGEVOLUME path aborts the process on some
        // compressed multipart sets (unrar.rs from_ptr_truncate UB), so
        // the ordinal chain is never attempted for multipart.
        if let Ok((ver, ofs)) = find_sfx(path) {
            let store = match ver {
                5 => rar5_read_store(path, ofs, inner),
                3 => rar3_read_store(path, ofs, inner),
                _ => None,
            };
            if store.is_some() {
                return store;
            }
        }
        let _ = entries;
        return None;
    }
    let e = entries
        .iter()
        .rposition(|e| e.filename == inner && !e.is_dir)?;
    let want = &entries[e];
    rar_read_ordinal(path, want.hdr_idx, inner, want)
}

/// Sequential RAR processing until file-header index `ord`, via rarlab
/// unrar — the same engine rarfile shells out to, without one 7z
/// subprocess per page. For solid archives entry *n* still decompresses
/// 0..n (a format constraint rarfile+7z pays identically). Open/seek/read
/// errors, encrypted members, and short bodies (RAR5 -oi file-reference
/// entries read back empty in test mode) all yield `None` → 404; the
/// `ArchiveToolMissing` (501) case cannot occur in-process.
fn rar_read_ordinal(path: &Path, ord: usize, inner: &str, want: &Entry) -> Option<Vec<u8>> {
    let mut ar = unrar::Archive::new(path).open_for_processing().ok()?;
    let mut idx = 0usize;
    while let Some(header) = ar.read_header().ok()? {
        let e = header.entry();
        // Multi-volume continuation headers are yielded in Process mode
        // but are not members — skip without counting so ordinals stay
        // aligned with the ported listing.
        if e.is_split_before() {
            ar = header.skip().ok()?;
            continue;
        }
        if idx == ord {
            // Misalignment guards, name-independent: unrar never mangles
            // ASCII names so an ASCII mismatch already proves divergence;
            // crc+size catch the shifted-walk cases ASCII can't see
            // (non-ASCII members, service headers, volume edges).
            if inner.is_ascii() && e.filename.as_os_str().to_str() != Some(inner) {
                return None;
            }
            if e.unpacked_size != want.unpacked_size
                || (want.file_crc != 0 && e.file_crc != want.file_crc)
            {
                return None;
            }
            if e.is_directory() || e.is_encrypted() {
                return None;
            }
            // Bound the in-process decode the same way the ZIP/RAR5 paths
            // do. This screens only the *declared* size — a stream that
            // expands past it inside unrar needs the extractor-isolation
            // follow-up (unrar upgrade/subprocess, tracked separately).
            if want.unpacked_size > MAX_ENTRY_BYTES {
                return None;
            }
            let (data, _rest) = header.read().ok()?;
            // A short body (file-reference entry, truncated extraction)
            // must never go out as a 200 — a poisoned CacheFirst entry in
            // the service worker would survive otherwise.
            return if data.len() as u64 == want.unpacked_size {
                Some(data)
            } else {
                None
            };
        }
        idx += 1;
        // A corrupt member earlier in a SOLID archive makes the dll's
        // test-mode RAR_SKIP fail (CRC is verified); the typestate API
        // consumes the handle, so the walk cannot resume — later members
        // of a broken solid stream are undecodable anyway, so the 404
        // here matches what 7z would return.
        ar = header.skip().ok()?;
    }
    None
}

// ══════════════════════════════════════════════════════════════════════════
// Open-archive memo — port of app/archive.py's _open_archives LRU (#217)
// ══════════════════════════════════════════════════════════════════════════
//
// Serving /image/<archive>/<entry> (and the thumbs/view hit paths) used to
// re-open the archive — re-parsing the ZIP central directory / every RAR
// header block / the EPUB OPF — on EVERY page request, O(E) per read. A
// reading session issues one request per page against the same work, so
// parsed archive state is memoized in a small LRU keyed by
// (resolved path, st_mtime_ns, st_size): a modified archive is a different
// key and is re-parsed, while its stale entry ages out and the File closes
// on drop.
//
// Python serializes reads on each cached object because ZipFile/RarFile
// share one file cursor; the Rust equivalent keeps Mutex<File> for the
// same reason — a read must own the seek cursor end-to-end or concurrent
// readers interleave seeks. Open/parse happens OUTSIDE the LRU lock so a
// slow header parse never serializes unrelated archive traffic, and a
// concurrent insert race keeps the first object (the loser's File closes
// unused — Python closes it explicitly; Drop does it here).
//
// Open failures are not cached: the next request retries, matching
// Python's "return the exception to the caller" behaviour — callers see
// `None` and fall back to the uncached one-shot functions, exactly like
// Python's `entry is None → _read_zip_uncached`.

use std::collections::{HashMap, VecDeque};
use std::sync::{Arc, LazyLock, Mutex};
use std::time::UNIX_EPOCH;

const OPEN_ARCHIVE_CACHE_MAX: usize = 8;

type ArchiveKey = (String, u64, u64); // (resolved path, mtime_ns, size)

enum Parsed {
    /// .zip/.cbz/.epub — parsed central directory + shared file handle.
    Zip {
        file: Mutex<File>,
        entries: Vec<ZipEntry>,
        /// py `NameToInfo` — last duplicate wins; makes entry lookup
        /// `getinfo()`-O(1) instead of `namelist()`-O(E).
        name_idx: HashMap<String, usize>,
        /// .epub only — (raw image names, spine order) from `epub_raw`.
        epub: Option<(Vec<String>, Vec<String>)>,
    },
    /// .rar/.cbr — parsed header names. Entry bytes go through
    /// `rar_read_entry` (in-process unrar, sequential per read); the memo
    /// still saves the O(E) header walk the listing was paying per request.
    Rar {
        entries: Vec<Entry>,
        /// Multipart set — bundled unrar can't chain volumes → reads proxy.
        needs_upstream: bool,
    },
}

/// One cached open archive. All fields are immutable after construction;
/// reads go through the per-format accessors below.
pub struct OpenArchive {
    parsed: Parsed,
}

impl OpenArchive {
    /// ZIP-family entry bytes via the memoized CD + shared file.
    /// `Some(bytes)` only on a proven-identical read — anything else is
    /// `None`, matching `zip_read_entry`'s fallback contract.
    pub fn read_zip_entry(&self, inner: &str) -> Option<Vec<u8>> {
        let Parsed::Zip {
            file,
            entries,
            name_idx,
            ..
        } = &self.parsed
        else {
            return None;
        };
        let e = name_idx.get(inner).map(|&i| &entries[i]);
        let e = e.or_else(|| by_old_name(entries, inner))?;
        let mut f = file.lock().ok()?;
        match zip_read_data(&mut f, e) {
            ReadOutcome::Data(b) => Some(b),
            _ => None,
        }
    }

    /// ZIP central-directory names in stored order (`zip_names` shape).
    pub fn zip_names(&self) -> Option<Vec<String>> {
        match &self.parsed {
            Parsed::Zip { entries, .. } => {
                Some(entries.iter().map(|e| e.filename.clone()).collect())
            }
            _ => None,
        }
    }

    /// What the folder is called that had the name `inner` before (see
    /// [`ZipEntry::old_name`]). `None` when there is no other name for it.
    pub fn folder_now(&self, inner: &str) -> Option<String> {
        let Parsed::Zip { entries, .. } = &self.parsed else {
            return None;
        };
        let inner = inner.trim_matches('/');
        let head = format!("{inner}/");
        if entries.iter().any(|e| e.filename.starts_with(&head)) {
            return None;
        }
        let now = entries.iter().find_map(|e| now_called(e, inner))?;
        Some(now.to_string())
    }

    /// Format-dispatched entry bytes — `read_archive_entry`'s shape.
    /// `Some(bytes)` only on a proven-identical read; anything else is
    /// `None` and the caller produces the same 404 Python would.
    pub fn read_entry(&self, path: &Path, inner: &str) -> Option<Vec<u8>> {
        match &self.parsed {
            Parsed::Zip { .. } => self.read_zip_entry(inner),
            // RAR: ordinal in the memoized listing (last duplicate wins,
            // matching rarfile's _info_map) — the dll's name decode can't
            // be compared to ours, and a missing/directory member never
            // pays the extraction walk (Python's `not in namelist → None`).
            Parsed::Rar {
                entries,
                needs_upstream,
            } => {
                if *needs_upstream {
                    // #403: same contract as `rar_read_entry` — store-concat
                    // only, never the unrar ordinal chain (process-abort
                    // risk on compressed multipart).
                    if let Ok((ver, ofs)) = find_sfx(path) {
                        let store = match ver {
                            5 => rar5_read_store(path, ofs, inner),
                            3 => rar3_read_store(path, ofs, inner),
                            _ => None,
                        };
                        if store.is_some() {
                            return store;
                        }
                    }
                    return None;
                }
                let e = entries
                    .iter()
                    .rposition(|e| e.filename == inner && !e.is_dir)?;
                let want = &entries[e];
                rar_read_ordinal(path, want.hdr_idx, inner, want)
            }
        }
    }

    /// EPUB (raw names, spine order) — `epub_raw` shape; `None` for non-epub.
    pub fn epub_raw(&self) -> Option<(Vec<String>, Vec<String>)> {
        match &self.parsed {
            Parsed::Zip { epub: Some(e), .. } => Some(e.clone()),
            _ => None,
        }
    }

    /// RAR (name, is_dir) pairs — `rar_names` shape; `None` for non-rar.
    pub fn rar_names(&self) -> Option<Vec<(String, bool)>> {
        match &self.parsed {
            Parsed::Rar { entries, .. } => Some(
                entries
                    .iter()
                    .map(|e| (e.filename.clone(), e.is_dir))
                    .collect(),
            ),
            _ => None,
        }
    }

    /// `true` when this RAR is a multipart set — native reads decline so
    /// routes answer 501 (bundled unrar cannot chain volumes).
    pub fn rar_needs_external_7z(&self) -> bool {
        matches!(
            self.parsed,
            Parsed::Rar {
                needs_upstream: true,
                ..
            }
        )
    }
}

/// Global LRU: resolved-path+mtime+size → parsed archive.
static OPEN_ARCHIVES: LazyLock<
    Mutex<(HashMap<ArchiveKey, Arc<OpenArchive>>, VecDeque<ArchiveKey>)>,
> = LazyLock::new(|| Mutex::new((HashMap::new(), VecDeque::new())));

/// `_archive_cache_key`: resolved path + (mtime, size) — an edited file is
/// a different key. `None` when the path can't be stat'ed (callers then do
/// a direct one-shot open, exactly like Python).
fn archive_cache_key(path: &Path) -> Option<ArchiveKey> {
    let st = path.metadata().ok()?;
    let mtime_ns = st
        .modified()
        .ok()?
        .duration_since(UNIX_EPOCH)
        .ok()?
        .as_nanos() as u64;
    let resolved = path.canonicalize().unwrap_or_else(|_| path.to_path_buf());
    Some((resolved.to_string_lossy().into_owned(), mtime_ns, st.len()))
}

/// Lowercased ".ext" for format dispatch (serve.rs::suffix_lower twin —
/// bookq-core can't reach into viewer-rs).
fn archive_suffix(path: &Path) -> String {
    path.extension()
        .and_then(|e| e.to_str())
        .map(|e| format!(".{}", e.to_lowercase()))
        .unwrap_or_default()
}

/// Parse *path*'s headers by format — `None` when any step fails (the
/// failure is not cached; the next request retries).
fn parse_archive(path: &Path) -> Option<Parsed> {
    let suffix = archive_suffix(path);
    match suffix.as_str() {
        ".rar" | ".cbr" => {
            let (entries, needs_upstream) = rar_entries(path)?;
            Some(Parsed::Rar {
                entries,
                needs_upstream,
            })
        }
        _ => {
            let mut f = File::open(path).ok()?;
            let entries = match read_cd(&mut f) {
                Ok(Some(e)) => e,
                _ => return None,
            };
            // .epub derives its spine on the same open fd — no second open
            // and no window where the file could change mid-parse.
            let epub = if suffix == ".epub" {
                epub_raw_with(&mut f, &entries)
            } else {
                None
            };
            Some(Parsed::Zip {
                file: Mutex::new(f),
                name_idx: name_index(&entries),
                entries,
                epub,
            })
        }
    }
}

/// `NameToInfo`: last duplicate filename wins (mirrors `zip_read_with`'s
/// `.rev().find()` order).
fn name_index(entries: &[ZipEntry]) -> HashMap<String, usize> {
    let mut m = HashMap::with_capacity(entries.len());
    for (i, e) in entries.iter().enumerate() {
        m.insert(e.filename.clone(), i);
    }
    m
}

/// Return the memoized parsed archive for *path*, parsing on miss.
/// `None` = no cache key (unstat'able) or parse failure — callers fall
/// back to the uncached one-shot functions, same as Python.
pub fn open_archive(path: &Path) -> Option<Arc<OpenArchive>> {
    let key = archive_cache_key(path)?;
    {
        let (map, order) = &mut *OPEN_ARCHIVES.lock().ok()?;
        if let Some(hit) = map.get(&key) {
            let hit = hit.clone();
            if let Some(pos) = order.iter().position(|k| *k == key) {
                let k = order.remove(pos).unwrap();
                order.push_back(k);
            }
            return Some(hit);
        }
    }
    // Parse outside the LRU lock: header walks are the expensive part and
    // must not serialize unrelated archives.
    let parsed = parse_archive(path)?;
    let entry = Arc::new(OpenArchive { parsed });
    let (map, order) = &mut *OPEN_ARCHIVES.lock().ok()?;
    if let Some(existing) = map.get(&key) {
        // A racing thread won — keep its object; our File closes on drop.
        return Some(existing.clone());
    }
    order.push_back(key.clone());
    map.insert(key, entry.clone());
    while map.len() > OPEN_ARCHIVE_CACHE_MAX {
        let Some(old) = order.pop_front() else { break };
        map.remove(&old);
    }
    Some(entry)
}

/// Drop every memoized parse for *path*, regardless of its recorded
/// `(mtime, size)`. Explicit refresh/write hooks need path-authoritative
/// invalidation: byte-preserving tools can replace an archive while
/// reproducing both stat fields, and serving must never reuse the old
/// central directory or file-offset table.
pub fn invalidate_open_archive(path: &Path) {
    let resolved = path
        .canonicalize()
        .unwrap_or_else(|_| path.to_path_buf())
        .to_string_lossy()
        .into_owned();
    if let Ok(mut guard) = OPEN_ARCHIVES.lock() {
        let (map, order) = &mut *guard;
        map.retain(|key, _| key.0 != resolved);
        order.retain(|key| key.0 != resolved);
    }
}

/// Drop memoized parses for RAR/CBR first volumes in the same directory as
/// *path*. Multipart member listings are derived from the whole sibling
/// volume chain, so refreshing any one volume must invalidate every possible
/// first volume beside it; exact `(mtime,size)` keys cannot express that
/// dependency.
pub fn invalidate_open_rar_archives_in_dir(path: &Path) {
    let Some(parent) = path.parent() else { return };
    let parent = parent
        .canonicalize()
        .unwrap_or_else(|_| parent.to_path_buf())
        .to_string_lossy()
        .into_owned();
    if let Ok(mut guard) = OPEN_ARCHIVES.lock() {
        let (map, order) = &mut *guard;
        let in_family = |key: &ArchiveKey| {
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
        map.retain(|key, _| !in_family(key));
        order.retain(|key| !in_family(key));
    }
}

/// Drop every cached archive (test isolation).
#[cfg(test)]
pub fn clear_open_archive_cache() {
    if let Ok(mut guard) = OPEN_ARCHIVES.lock() {
        let (map, order) = &mut *guard;
        map.clear();
        order.clear();
    }
}

#[cfg(test)]
mod memo_tests {
    use super::*;
    use std::time::SystemTime;

    fn le16(v: u16) -> [u8; 2] {
        v.to_le_bytes()
    }
    fn le32(v: u32) -> [u8; 4] {
        v.to_le_bytes()
    }

    /// Minimal stored-method ZIP writer — local headers + CD + EOCD.
    fn make_zip<N: AsRef<[u8]>>(path: &Path, members: &[(N, &[u8])]) {
        let mut local: Vec<u8> = Vec::new();
        let mut cd: Vec<u8> = Vec::new();
        for (name, data) in members {
            let name = name.as_ref();
            let crc = crc32fast::hash(data);
            let off = local.len() as u32;
            local.extend_from_slice(&le32(0x0403_4b50));
            local.extend_from_slice(&le16(20)); // version needed
            local.extend_from_slice(&le16(0)); // flags
            local.extend_from_slice(&le16(0)); // stored
            local.extend_from_slice(&le16(0)); // mtime
            local.extend_from_slice(&le16(0)); // mdate
            local.extend_from_slice(&le32(crc));
            local.extend_from_slice(&le32(data.len() as u32));
            local.extend_from_slice(&le32(data.len() as u32));
            local.extend_from_slice(&le16(name.len() as u16));
            local.extend_from_slice(&le16(0)); // extra
            local.extend_from_slice(name);
            local.extend_from_slice(data);

            cd.extend_from_slice(&le32(0x0201_4b50));
            cd.extend_from_slice(&le16(20)); // made by
            cd.extend_from_slice(&le16(20)); // needed
            cd.extend_from_slice(&le16(0)); // flags
            cd.extend_from_slice(&le16(0)); // stored
            cd.extend_from_slice(&le16(0));
            cd.extend_from_slice(&le16(0));
            cd.extend_from_slice(&le32(crc));
            cd.extend_from_slice(&le32(data.len() as u32));
            cd.extend_from_slice(&le32(data.len() as u32));
            cd.extend_from_slice(&le16(name.len() as u16));
            cd.extend_from_slice(&le16(0)); // extra
            cd.extend_from_slice(&le16(0)); // comment
            cd.extend_from_slice(&le16(0)); // disk
            cd.extend_from_slice(&le16(0)); // int attr
            cd.extend_from_slice(&le32(0)); // ext attr
            cd.extend_from_slice(&le32(off));
            cd.extend_from_slice(name);
        }
        let mut out = local;
        let cd_off = out.len() as u32;
        let cd_len = cd.len() as u32;
        out.extend_from_slice(&cd);
        out.extend_from_slice(&le32(0x0605_4b50));
        out.extend_from_slice(&le16(0));
        out.extend_from_slice(&le16(0));
        out.extend_from_slice(&le16(members.len() as u16));
        out.extend_from_slice(&le16(members.len() as u16));
        out.extend_from_slice(&le32(cd_len));
        out.extend_from_slice(&le32(cd_off));
        out.extend_from_slice(&le16(0));
        std::fs::write(path, out).unwrap();
    }

    fn tmp_cbz(tag: &str) -> PathBuf {
        std::env::temp_dir().join(format!(
            "bookq-arch-{tag}-{}-{}.cbz",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ))
    }

    /// Minimal RAR5 *store* writer — port of tests/fixtures/rar5.py:
    /// signature + main header + per-entry (file header, raw data) + end
    /// header. Only what a RAR5 parser needs to list/extract stored files.
    /// `block_flags` lets fixtures set SPLIT_AFTER/SPLIT_BEFORE on top of
    /// the always-present data-area flag (0x0002).
    fn make_rar5_store(path: &Path, members: &[(&str, &[u8])]) {
        make_rar5_full(
            path,
            &members
                .iter()
                .map(|(n, d)| (n.to_string(), d.to_vec(), false, 0x0002u64))
                .collect::<Vec<_>>(),
        );
    }

    /// `make_rar5_store` plus an is_dir flag (file_flags |= RAR5_FF_ISDIR).
    /// Directory entries must appear in BOTH listings for the ordinal
    /// contract to hold — this is what the alignment test asserts.
    fn make_rar5_store_ext(path: &Path, members: &[(&str, &[u8], bool)]) {
        make_rar5_full(
            path,
            &members
                .iter()
                .map(|(n, d, dir)| (n.to_string(), d.to_vec(), *dir, 0x0002u64))
                .collect::<Vec<_>>(),
        );
    }

    fn r5vint(mut n: u64, out: &mut Vec<u8>) {
        loop {
            let b = (n & 0x7f) as u8;
            n >>= 7;
            if n > 0 {
                out.push(b | 0x80);
            } else {
                out.push(b);
                return;
            }
        }
    }

    fn r5header(body: &[u8]) -> Vec<u8> {
        let mut size = Vec::new();
        r5vint(body.len() as u64, &mut size);
        let mut v = size.clone();
        v.extend_from_slice(body);
        let mut out = crc32fast::hash(&v).to_le_bytes().to_vec();
        out.extend_from_slice(&v);
        out
    }

    /// members: (name, data, is_dir, block_flags) — block_flags must
    /// include 0x0002 when a data area follows the header.
    fn make_rar5_full(path: &Path, members: &[(String, Vec<u8>, bool, u64)]) {
        let mut out = b"Rar!\x1a\x07\x01\x00".to_vec();
        let mut main = Vec::new();
        r5vint(1, &mut main);
        r5vint(0, &mut main);
        r5vint(0, &mut main);
        out.extend(r5header(&main));
        for (name, data, is_dir, block_flags) in members {
            let nb = name.as_bytes();
            let mut body = Vec::new();
            r5vint(2, &mut body); // file header
            r5vint(*block_flags, &mut body);
            r5vint(data.len() as u64, &mut body); // data size
            r5vint(0x0004 | (*is_dir as u64), &mut body); // CRC32 | ISDIR
            r5vint(data.len() as u64, &mut body); // unpacked size
            r5vint(0x20, &mut body); // attributes
            body.extend_from_slice(&crc32fast::hash(data).to_le_bytes());
            r5vint(0, &mut body); // compression: version 0, method store
            r5vint(1, &mut body); // host OS: unix
            r5vint(nb.len() as u64, &mut body);
            body.extend_from_slice(nb);
            out.extend(r5header(&body));
            out.extend_from_slice(data);
        }
        let mut end = Vec::new();
        r5vint(5, &mut end);
        r5vint(0, &mut end);
        r5vint(0, &mut end);
        out.extend(r5header(&end));
        std::fs::write(path, out).unwrap();
    }

    /// Minimal RAR3 *store* writer — signature + main + per-entry (file
    /// header, raw data) + endarc. Names are raw bytes so cp932/UTF-8
    /// encodings can be built explicitly; `flags` lets callers set
    /// LHD_DIRECTORY (0x00e0) etc. HEAD_CRC = crc32 over header[2..].
    fn make_rar3_store(path: &Path, members: &[(Vec<u8>, &[u8], u16)]) {
        fn hdr(btype: u8, flags: u16, body: &[u8]) -> Vec<u8> {
            let mut h = Vec::with_capacity(body.len() + 7);
            h.push(btype);
            h.extend_from_slice(&flags.to_le_bytes());
            h.extend_from_slice(&(body.len() as u16 + 7).to_le_bytes());
            h.extend_from_slice(body);
            let crc = (crc32fast::hash(&h) & 0xFFFF) as u16;
            let mut out = crc.to_le_bytes().to_vec();
            out.extend_from_slice(&h);
            out
        }
        let mut out = b"Rar!\x1a\x07\x00".to_vec();
        out.extend(hdr(0x73, 0, &[0; 6])); // MAIN
        for (name, data, flags) in members {
            let mut b = Vec::new();
            b.extend_from_slice(&(data.len() as u32).to_le_bytes()); // pack
            b.extend_from_slice(&(data.len() as u32).to_le_bytes()); // unp
            b.push(3); // unix
            b.extend_from_slice(&crc32fast::hash(data).to_le_bytes());
            b.extend_from_slice(&0u32.to_le_bytes()); // ftime
            b.push(20); // unp_ver 2.0
            b.push(0x30); // method: store
            b.extend_from_slice(&(name.len() as u16).to_le_bytes());
            b.extend_from_slice(&0u32.to_le_bytes()); // attr
            b.extend_from_slice(name);
            out.extend(hdr(0x74, *flags | 0x8000, &b)); // LONG_BLOCK
            out.extend_from_slice(data);
        }
        out.extend(hdr(0x7b, 0, &[])); // ENDARC
        std::fs::write(path, out).unwrap();
    }

    fn tmp_rar(tag: &str) -> PathBuf {
        std::env::temp_dir().join(format!(
            "bookq-arch-{tag}-{}-{}.rar",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ))
    }

    /// The LRU is process-global and cargo runs tests in parallel — stateful
    /// assertions serialize here so another test's opens can't evict the
    /// entry under test mid-assertion. Poison is ignored so one test's panic
    /// doesn't cascade into the rest.
    static SERIAL: Mutex<()> = Mutex::new(());

    fn serial() -> std::sync::MutexGuard<'static, ()> {
        SERIAL.lock().unwrap_or_else(|e| e.into_inner())
    }

    #[test]
    fn memo_returns_same_object_and_reads() {
        let _g = serial();
        clear_open_archive_cache();
        let p = tmp_cbz("same");
        make_zip(&p, &[("001.png", b"one"), ("002.png", b"two")]);

        let a = open_archive(&p).unwrap();
        let b = open_archive(&p).unwrap();
        assert!(Arc::ptr_eq(&a, &b), "repeat open must reuse the memo");
        assert_eq!(a.read_zip_entry("001.png").unwrap(), b"one");
        assert_eq!(a.read_zip_entry("002.png").unwrap(), b"two");
        assert_eq!(a.read_zip_entry("999.png"), None);
        assert_eq!(a.zip_names().unwrap(), vec!["001.png", "002.png"]);
        std::fs::remove_file(&p).ok();
    }

    #[test]
    fn memo_rekeys_on_content_change() {
        let _g = serial();
        clear_open_archive_cache();
        let p = tmp_cbz("rekey");
        make_zip(&p, &[("001.png", b"first")]);
        let a = open_archive(&p).unwrap();
        assert_eq!(a.read_zip_entry("001.png").unwrap(), b"first");

        // Rewrite same size; force a distinct mtime so the key must change
        // even on coarse-timestamp filesystems.
        make_zip(&p, &[("001.png", b"secnd")]);
        File::options()
            .write(true)
            .open(&p)
            .unwrap()
            .set_modified(SystemTime::UNIX_EPOCH + std::time::Duration::from_secs(1_700_000_000))
            .unwrap();

        let b = open_archive(&p).unwrap();
        assert!(!Arc::ptr_eq(&a, &b), "edited file is a different key");
        assert_eq!(b.read_zip_entry("001.png").unwrap(), b"secnd");
        // The old object never serves stale bytes: its fd sees the rewritten
        // inode, the read produces the new bytes, and the OLD entry's CRC
        // rejects them → None (same safe-side failure Python would give).
        assert_eq!(a.read_zip_entry("001.png"), None);
        std::fs::remove_file(&p).ok();
    }

    #[test]
    fn memo_lru_evicts_oldest() {
        let _g = serial();
        clear_open_archive_cache();
        let mut paths = Vec::new();
        for i in 0..(OPEN_ARCHIVE_CACHE_MAX + 2) {
            let p = tmp_cbz(&format!("lru{i}"));
            make_zip(&p, &[("001.png", format!("data{i}").as_bytes())]);
            paths.push(p);
        }
        let first = open_archive(&paths[0]).unwrap();
        for p in &paths[1..] {
            open_archive(p).unwrap();
        }
        // paths[0] was evicted — a fresh open re-parses into a new object.
        let again = open_archive(&paths[0]).unwrap();
        assert!(!Arc::ptr_eq(&first, &again), "oldest entry must be evicted");
        assert_eq!(again.read_zip_entry("001.png").unwrap(), b"data0".to_vec());
        // The most recent archives still hit the memo.
        let last_a = open_archive(paths.last().unwrap()).unwrap();
        let last_b = open_archive(paths.last().unwrap()).unwrap();
        assert!(Arc::ptr_eq(&last_a, &last_b));
        for p in &paths {
            std::fs::remove_file(p).ok();
        }
    }

    #[test]
    fn memo_duplicate_name_last_wins() {
        let _g = serial();
        clear_open_archive_cache();
        let p = tmp_cbz("dup");
        make_zip(
            &p,
            &[("a.png", b"old"), ("b.png", b"mid"), ("a.png", b"new")],
        );
        let a = open_archive(&p).unwrap();
        assert_eq!(
            a.read_zip_entry("a.png").unwrap(),
            b"new",
            "NameToInfo last-duplicate-wins must match zip_read_with"
        );
        assert_eq!(zip_read_entry(&p, "a.png").unwrap(), b"new");
        std::fs::remove_file(&p).ok();
    }

    #[test]
    fn memo_bad_archive_not_cached() {
        let _g = serial();
        clear_open_archive_cache();
        let p = tmp_cbz("bad");
        std::fs::write(&p, b"definitely not a zip file").unwrap();
        assert!(open_archive(&p).is_none());
        // A failed parse is never cached — a repaired file parses next time.
        make_zip(&p, &[("001.png", b"fixed")]);
        let a = open_archive(&p).unwrap();
        assert_eq!(a.read_zip_entry("001.png").unwrap(), b"fixed");
        std::fs::remove_file(&p).ok();
    }

    #[test]
    fn memo_concurrent_reads_are_correct() {
        let _g = serial();
        clear_open_archive_cache();
        let p = tmp_cbz("conc");
        let members: Vec<(String, Vec<u8>)> = (0..16)
            .map(|i| (format!("{i:03}.png"), format!("payload-{i}").into_bytes()))
            .collect();
        let refs: Vec<(&str, &[u8])> = members
            .iter()
            .map(|(n, d)| (n.as_str(), d.as_slice()))
            .collect();
        make_zip(&p, &refs);
        let a = open_archive(&p).unwrap();

        let mut handles = Vec::new();
        for t in 0..8 {
            let arc = a.clone();
            let expected: Vec<(String, Vec<u8>)> = (0..16)
                .map(|i| {
                    let idx = (i + t) % 16;
                    (
                        format!("{idx:03}.png"),
                        format!("payload-{idx}").into_bytes(),
                    )
                })
                .collect();
            handles.push(std::thread::spawn(move || {
                for (name, want) in expected {
                    assert_eq!(arc.read_zip_entry(&name).unwrap(), want);
                }
            }));
        }
        for h in handles {
            h.join().unwrap();
        }
        std::fs::remove_file(&p).ok();
    }

    #[test]
    fn rar_store_entry_reads_and_missing_returns_none() {
        let _g = serial();
        clear_open_archive_cache();
        let p = tmp_rar("store");
        make_rar5_store(
            &p,
            &[
                ("pages/001.png", b"first"),
                ("pages/002.png", b"second"),
                ("notes.txt", b"not-an-image"),
            ],
        );
        let a = open_archive(&p).unwrap();
        // Deep-member read: sequential processing reaches it in-process.
        assert_eq!(a.read_entry(&p, "pages/002.png").unwrap(), b"second");
        assert_eq!(a.read_entry(&p, "pages/001.png").unwrap(), b"first");
        // Missing member → None (the memoized listing gate, like rarfile).
        assert_eq!(a.read_entry(&p, "pages/999.png"), None);
        // Uncached one-shot fallback also extracts.
        assert_eq!(rar_read_entry(&p, "pages/001.png").unwrap(), b"first");
        assert_eq!(rar_read_entry(&p, "pages/999.png"), None);
        std::fs::remove_file(&p).ok();
    }

    /// rarfile's `_info_map` overwrites on duplicate names → LAST wins.
    /// (Name matching returned the first.) Same for the one-shot path.
    #[test]
    fn rar5_dup_names_last_wins() {
        let _g = serial();
        clear_open_archive_cache();
        let p = tmp_rar("dup");
        make_rar5_store(
            &p,
            &[("a.png", b"old"), ("b.png", b"middle"), ("a.png", b"new")],
        );
        let a = open_archive(&p).unwrap();
        assert_eq!(a.read_entry(&p, "a.png").unwrap(), b"new");
        assert_eq!(a.read_entry(&p, "b.png").unwrap(), b"middle");
        assert_eq!(rar_read_entry(&p, "a.png").unwrap(), b"new");
        std::fs::remove_file(&p).ok();
    }

    /// Directory entries must appear in BOTH header walks or ordinals
    /// shift — asserts unrar yields dir headers like the ported walker.
    #[test]
    fn rar5_dir_entries_keep_ordinal_aligned() {
        let _g = serial();
        clear_open_archive_cache();
        let p = tmp_rar("dirmix");
        make_rar5_store_ext(
            &p,
            &[
                ("sub/", b"", true),
                ("sub/001.png", b"img1", false),
                ("top.png", b"img2", false),
            ],
        );
        let a = open_archive(&p).unwrap();
        let names = a.rar_names().unwrap();
        assert_eq!(names.len(), 3);
        assert!(names[0].1); // dir
        assert_eq!(a.read_entry(&p, "sub/001.png").unwrap(), b"img1");
        assert_eq!(a.read_entry(&p, "top.png").unwrap(), b"img2");
        // A directory name itself must never extract.
        assert_eq!(a.read_entry(&p, "sub/"), None);
        std::fs::remove_file(&p).ok();
    }

    /// A name absent from the listing resolves to no member → `None`
    /// (404), never a different entry's bytes.
    #[test]
    fn rar_missing_name_is_none() {
        let _g = serial();
        clear_open_archive_cache();
        let p = tmp_rar("miss");
        make_rar5_store(&p, &[("x.png", b"x")]);
        let a = open_archive(&p).unwrap();
        assert_eq!(a.read_entry(&p, "nope.png"), None);
        std::fs::remove_file(&p).ok();
    }

    #[test]
    fn rar_listing_and_read_agree() {
        let _g = serial();
        clear_open_archive_cache();
        let p = tmp_rar("agree");
        make_rar5_store(&p, &[("x/1.png", b"aaa"), ("x/2.png", b"bbb")]);
        let names = rar_names(&p).unwrap();
        let files: Vec<String> = names
            .into_iter()
            .filter(|(_, d)| !*d)
            .map(|(n, _)| n)
            .collect();
        for f in &files {
            assert!(
                rar_read_entry(&p, f).is_some(),
                "listed member must extract: {f}"
            );
        }
        std::fs::remove_file(&p).ok();
    }

    /// The name-decode divergence this build exists for: the ported
    /// listing decodes a LHD_UNICODE UTF-8 name correctly, while the
    /// bundled unrar under the C locale mangles ≥0x80 bytes to
    /// U+FFFE/U+E0xx — so only the ORDINAL can match member to header.
    /// Also covers plain (no LHD_UNICODE) UTF-8 names and rarfile's
    /// last-duplicate-wins `read()` semantics.
    #[test]
    fn rar3_nonascii_names_read_by_ordinal() {
        let _g = serial();
        clear_open_archive_cache();
        let p = tmp_rar("r3nonascii");
        // 0x0200 = LHD_UNICODE; no NUL separator → unrar does NOT decode
        // it as the unicode-encoded form, so its filename diverges.
        make_rar3_store(
            &p,
            &[
                ("表紙.png".as_bytes().to_vec(), &b"cover"[..], 0x0200),
                ("第2話/001.png".as_bytes().to_vec(), &b"page1"[..], 0),
                ("dup.png".as_bytes().to_vec(), &b"first"[..], 0x0200),
                ("dup.png".as_bytes().to_vec(), &b"second"[..], 0x0200),
            ],
        );
        let names = rar_names(&p).unwrap();
        let files: Vec<String> = names
            .into_iter()
            .filter(|(_, d)| !*d)
            .map(|(n, _)| n)
            .collect();
        assert_eq!(
            files,
            vec!["表紙.png", "第2話/001.png", "dup.png", "dup.png"]
        );
        assert_eq!(rar_read_entry(&p, "表紙.png").unwrap(), b"cover");
        assert_eq!(rar_read_entry(&p, "第2話/001.png").unwrap(), b"page1");
        // rarfile `_info_map` overwrite semantics: the LAST duplicate wins.
        assert_eq!(rar_read_entry(&p, "dup.png").unwrap(), b"second");
        // Memoized path agrees.
        let a = open_archive(&p).unwrap();
        assert_eq!(a.read_entry(&p, "表紙.png").unwrap(), b"cover");
        assert_eq!(a.read_entry(&p, "dup.png").unwrap(), b"second");
        std::fs::remove_file(&p).ok();
    }

    /// One RAR5 volume of a multipart set. `volnr` lands in the MAIN
    /// header (HAS_VOLNR — the ported walk treats volnr>0 on the first
    /// opened volume as NeedFirstVolume, so vol 1 carries 0); `next_vol`
    /// sets ENDARC RAR5_ENDARC_NEXT_VOL. `split_after` is a member whose
    /// data continues in the next volume (only `head` bytes land here);
    /// `split_before` is its continuation header in the following volume
    /// carrying the `tail` bytes. Both headers repeat the whole-file
    /// size/crc like real multipart sets. MAIN carries ISVOL (#403 —
    /// without it 7z/rarfile treat vol1 as single-volume and never chain).
    fn make_rar5_vol(
        path: &Path,
        volnr: u64,
        next_vol: bool,
        members: &[(&str, &[u8])],
        split_after: Option<(&str, &[u8], &[u8])>,
        split_before: Option<(&str, &[u8], &[u8])>,
    ) {
        fn vint(mut n: u64, out: &mut Vec<u8>) {
            loop {
                let b = (n & 0x7f) as u8;
                n >>= 7;
                if n > 0 {
                    out.push(b | 0x80);
                } else {
                    out.push(b);
                    return;
                }
            }
        }
        fn header(body: &[u8]) -> Vec<u8> {
            let mut size = Vec::new();
            vint(body.len() as u64, &mut size);
            let mut v = size.clone();
            v.extend_from_slice(body);
            let mut out = crc32fast::hash(&v).to_le_bytes().to_vec();
            out.extend_from_slice(&v);
            out
        }
        fn file_block(name: &str, whole: &[u8], part: &[u8], split: u64) -> Vec<u8> {
            let nb = name.as_bytes();
            let mut body = Vec::new();
            vint(2, &mut body); // file header
            vint(0x0002 | split, &mut body); // DATA_AREA | SPLIT_BEFORE/AFTER
            vint(part.len() as u64, &mut body); // this volume's data area
            vint(0x0004, &mut body); // CRC32 present
            vint(whole.len() as u64, &mut body); // whole-file size
            vint(0x20, &mut body);
            body.extend_from_slice(&crc32fast::hash(whole).to_le_bytes());
            vint(0, &mut body);
            vint(1, &mut body);
            vint(nb.len() as u64, &mut body);
            body.extend_from_slice(nb);
            let mut out = header(&body);
            out.extend_from_slice(part);
            out
        }
        let mut out = b"Rar!\x1a\x07\x01\x00".to_vec();
        let mut main = Vec::new();
        vint(1, &mut main);
        vint(0, &mut main);
        if volnr == 0 {
            // First volume: ISVOL without VOLNR (FIRSTVOLUME).
            vint(0x01, &mut main);
        } else {
            vint(0x03, &mut main); // ISVOL | HAS_VOLNR
            vint(volnr, &mut main);
        }
        out.extend(header(&main));
        for (name, data) in members {
            out.extend(file_block(name, data, data, 0));
        }
        if let Some((name, whole, head)) = split_after {
            out.extend(file_block(name, whole, head, 0x10));
        }
        if let Some((name, whole, tail)) = split_before {
            out.extend(file_block(name, whole, tail, 0x08));
        }
        let mut end = Vec::new();
        vint(5, &mut end);
        vint(0, &mut end);
        vint(next_vol as u64, &mut end); // NEXT_VOLUME flag
        out.extend(header(&end));
        std::fs::write(path, out).unwrap();
    }

    /// Multipart contract (#403): the ported walk lists every member
    /// across the volume boundary; the set stays flagged `needs_upstream`
    /// so routes proxy on a native miss (missing volumes, compressed
    /// members) instead of 404-ing. Store members — split or whole —
    /// read natively via store-concat (DirectReader parity); compressed
    /// members chain via the bundled unrar. Also covers the volnr>0
    /// first-volume rule that lets a numbered part1 list at all.
    #[test]
    fn rar5_multipart_continuation_keeps_ordinals() {
        let _g = serial();
        clear_open_archive_cache();
        let dir = std::env::temp_dir().join(format!(
            "bookq-mv-{}-{}",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir(&dir).unwrap();
        let p1 = dir.join("work.part01.rar");
        let p2 = dir.join("work.part02.rar");
        make_rar5_vol(
            &p1,
            0,
            true,
            &[("001.png", b"page1")],
            Some(("002.png", b"helloworld", b"hello")),
            None,
        );
        make_rar5_vol(
            &p2,
            1,
            false,
            &[("003.png", b"page3")],
            None,
            Some(("002.png", b"helloworld", b"world")),
        );

        let a = open_archive(&p1).unwrap();
        let names: Vec<String> = a.rar_names().unwrap().into_iter().map(|(n, _)| n).collect();
        assert_eq!(names, vec!["001.png", "002.png", "003.png"]);
        assert!(
            a.rar_needs_external_7z(),
            "multipart set must flag upstream"
        );
        assert!(rar_needs_external_7z(&p1));
        // #403 native store-concat: whole + split members read in-process.
        assert_eq!(a.read_entry(&p1, "001.png").unwrap(), b"page1");
        assert_eq!(a.read_entry(&p1, "002.png").unwrap(), b"helloworld");
        assert_eq!(a.read_entry(&p1, "003.png").unwrap(), b"page3");
        assert_eq!(rar_read_entry(&p1, "001.png").unwrap(), b"page1");
        assert_eq!(rar_read_entry(&p1, "002.png").unwrap(), b"helloworld");
        assert_eq!(rar_read_entry(&p1, "003.png").unwrap(), b"page3");
        std::fs::remove_dir_all(&dir).ok();
    }

    /// Encrypted members are listed but must never extract — the walk
    /// refuses at the header (LHD_PASSWORD) rather than returning
    /// garbage; a non-encrypted neighbour still reads.
    #[test]
    fn rar3_encrypted_member_is_none() {
        let _g = serial();
        clear_open_archive_cache();
        let p = tmp_rar("enc");
        make_rar3_store(
            &p,
            &[
                (b"open.png".to_vec(), b"open-data", 0),
                (b"after.png".to_vec(), b"after-data", 0),
                (b"secret.png".to_vec(), b"secret-data", 0x0004), // LHD_PASSWORD
            ],
        );
        let a = open_archive(&p).unwrap();
        assert_eq!(a.read_entry(&p, "open.png").unwrap(), b"open-data");
        assert_eq!(a.read_entry(&p, "after.png").unwrap(), b"after-data");
        assert_eq!(a.read_entry(&p, "secret.png"), None);
        std::fs::remove_file(&p).ok();
    }

    /// A RAR5 file-reference entry (-oi style: FILE header with no data
    /// area but a nonzero unpacked size) must never return its empty
    /// body as a 200 — the short-body check turns it into `None`/404.
    #[test]
    fn rar5_short_body_is_none() {
        let _g = serial();
        clear_open_archive_cache();
        let p = tmp_rar("short");
        make_rar5_vol(&p, 0, false, &[("ok.png", b"ok-data")], None, None);
        // Splice in a data-less header claiming 4 unpacked bytes, between
        // the members and ENDARC — same shape as a real -oi reference.
        {
            let mut bytes = std::fs::read(&p).unwrap();
            let mut body = Vec::new();
            let mut vint = |mut n: u64, out: &mut Vec<u8>| loop {
                let b = (n & 0x7f) as u8;
                n >>= 7;
                if n > 0 {
                    out.push(b | 0x80);
                } else {
                    out.push(b);
                    return;
                }
            };
            let name = b"ref.png";
            vint(2, &mut body); // file header
            vint(0, &mut body); // no DATA_AREA → file reference
            vint(0x0004, &mut body); // CRC32 present
            vint(4, &mut body); // claims 4 unpacked bytes, supplies 0
            vint(0x20, &mut body);
            body.extend_from_slice(&crc32fast::hash(b"data").to_le_bytes());
            vint(0, &mut body);
            vint(1, &mut body);
            vint(name.len() as u64, &mut body);
            body.extend_from_slice(name);
            let mut sz = Vec::new();
            vint(body.len() as u64, &mut sz);
            let mut v = sz.clone();
            v.extend_from_slice(&body);
            let mut blk = crc32fast::hash(&v).to_le_bytes().to_vec();
            blk.extend_from_slice(&v);
            // Insert before the ENDARC block (4 crc + 1 size + 3 body).
            let tail = bytes.split_off(bytes.len() - 8);
            bytes.extend_from_slice(&blk);
            bytes.extend_from_slice(&tail);
            std::fs::write(&p, bytes).unwrap();
        }
        let a = open_archive(&p).unwrap();
        assert_eq!(a.read_entry(&p, "ref.png"), None);
        assert_eq!(a.read_entry(&p, "ok.png").unwrap(), b"ok-data");
        std::fs::remove_file(&p).ok();
    }

    /// The name-independent alignment guard: if the dll's walk drifts a
    /// header the ported listing didn't count (service blocks, version
    /// marks, volume edges), idx==ord lands on the WRONG member — with a
    /// non-ASCII name the ASCII check can't see it, so crc+size must
    /// refuse. Simulated by resolving member A's ordinal with member B's
    /// metadata.
    #[test]
    fn rar_crc_size_guard_refuses_shifted_entry() {
        let _g = serial();
        clear_open_archive_cache();
        let p = tmp_rar("shift");
        make_rar5_store(&p, &[("a.png", b"aaa-data"), ("b.png", b"bb")]);
        let (entries, _) = {
            let a = open_archive(&p).unwrap();
            let names = a.rar_names().unwrap();
            assert_eq!(names.len(), 2);
            rar_entries(&p).unwrap()
        };
        let wrong = &entries[1]; // b.png metadata
                                 // idx 0 yields a.png — name check (ASCII) passes, crc/size don't.
        assert_eq!(
            rar_read_ordinal(&p, entries[0].hdr_idx, "a.png", wrong),
            None
        );
        // Control: correct metadata still reads.
        assert_eq!(
            rar_read_ordinal(&p, entries[0].hdr_idx, "a.png", &entries[0]).unwrap(),
            b"aaa-data"
        );
        std::fs::remove_file(&p).ok();
    }

    // ── #556 review: crafted-archive allocation/decompression bounds ──────

    /// Emit a zip holding one member with caller-chosen CD size fields —
    /// make_zip can't lie, and lying is the point here. `data` is the
    /// stored (compressed) byte stream; `crc_data` is what the CD crc is
    /// computed over (the uncompressed bytes — zip checksums plaintext).
    fn crafted_zip(
        method: u16,
        name: &str,
        data: &[u8],
        csize: u32,
        fsize: u32,
        crc_data: &[u8],
    ) -> Vec<u8> {
        let crc = crc32fast::hash(crc_data);
        let mut out = Vec::new();
        out.extend_from_slice(&le32(0x0403_4b50));
        out.extend_from_slice(&le16(20));
        out.extend_from_slice(&le16(0));
        out.extend_from_slice(&le16(method));
        out.extend_from_slice(&le16(0));
        out.extend_from_slice(&le16(0));
        out.extend_from_slice(&le32(crc));
        out.extend_from_slice(&le32(csize));
        out.extend_from_slice(&le32(fsize));
        out.extend_from_slice(&le16(name.len() as u16));
        out.extend_from_slice(&le16(0));
        out.extend_from_slice(name.as_bytes());
        out.extend_from_slice(data);

        let cd_off = out.len() as u32;
        out.extend_from_slice(&le32(0x0201_4b50));
        out.extend_from_slice(&le16(20));
        out.extend_from_slice(&le16(20));
        out.extend_from_slice(&le16(0));
        out.extend_from_slice(&le16(method));
        out.extend_from_slice(&le16(0));
        out.extend_from_slice(&le16(0));
        out.extend_from_slice(&le32(crc));
        out.extend_from_slice(&le32(csize));
        out.extend_from_slice(&le32(fsize));
        out.extend_from_slice(&le16(name.len() as u16));
        out.extend_from_slice(&le16(0));
        out.extend_from_slice(&le16(0));
        out.extend_from_slice(&le16(0));
        out.extend_from_slice(&le16(0));
        out.extend_from_slice(&le32(0));
        out.extend_from_slice(&le32(0));
        out.extend_from_slice(name.as_bytes());
        let cd_len = out.len() as u32 - cd_off;
        out.extend_from_slice(&le32(0x0605_4b50));
        out.extend_from_slice(&le16(0));
        out.extend_from_slice(&le16(0));
        out.extend_from_slice(&le16(1));
        out.extend_from_slice(&le16(1));
        out.extend_from_slice(&le32(cd_len));
        out.extend_from_slice(&le32(cd_off));
        out.extend_from_slice(&le16(0));
        out
    }

    #[test]
    fn zip_oversized_declared_entry_is_none() {
        // file_size declares > MAX_ENTRY_BYTES — the pre-read bound must
        // refuse before it sizes a buffer.
        let p = tmp_cbz("big-decl");
        std::fs::write(
            &p,
            crafted_zip(0, "a.png", b"tiny", 4, 0xFFFF_FFFE, b"tiny"),
        )
        .unwrap();
        assert_eq!(zip_read_entry(&p, "a.png"), None);
        std::fs::remove_file(&p).ok();
    }

    #[test]
    fn zip_deflate_roundtrip_and_overexpansion() {
        use std::io::Write;
        let raw = vec![7u8; 2 * 1024 * 1024];
        let mut enc = flate2::write::DeflateEncoder::new(Vec::new(), flate2::Compression::fast());
        enc.write_all(&raw).unwrap();
        let comp = enc.finish().unwrap();
        assert!(comp.len() < raw.len());

        // Honest declaration → the bounded decoder still serves it.
        let p = tmp_cbz("defl-ok");
        std::fs::write(
            &p,
            crafted_zip(8, "a.png", &comp, comp.len() as u32, raw.len() as u32, &raw),
        )
        .unwrap();
        assert_eq!(zip_read_entry(&p, "a.png").unwrap(), raw);
        std::fs::remove_file(&p).ok();

        // Declared 1MiB, expands 2MiB — the stream is capped and the
        // length check must reject, not serve a truncated prefix.
        let p = tmp_cbz("defl-bomb");
        std::fs::write(
            &p,
            crafted_zip(8, "a.png", &comp, comp.len() as u32, 1024 * 1024, &raw),
        )
        .unwrap();
        assert_eq!(zip_read_entry(&p, "a.png"), None);
        std::fs::remove_file(&p).ok();
    }

    /// Two-CD-entry variant: entry A's `end_offset` is entry B's
    /// `header_offset`, so a fake B makes A's overlap check pass while the
    /// claimed data far exceeds the file — the compress_size alloc must
    /// refuse on real bytes, not header consistency.
    fn crafted_zip_pair() -> Vec<u8> {
        let name = "a.png";
        let data = b"tiny";
        let crc = crc32fast::hash(data);
        let mut out = Vec::new();
        out.extend_from_slice(&le32(0x0403_4b50));
        out.extend_from_slice(&le16(20));
        out.extend_from_slice(&le16(0));
        out.extend_from_slice(&le16(0)); // stored
        out.extend_from_slice(&le16(0));
        out.extend_from_slice(&le16(0));
        out.extend_from_slice(&le32(crc));
        out.extend_from_slice(&le32(4));
        out.extend_from_slice(&le32(4));
        out.extend_from_slice(&le16(name.len() as u16));
        out.extend_from_slice(&le16(0));
        out.extend_from_slice(name.as_bytes());
        out.extend_from_slice(data);
        let cd_off = out.len() as u32;
        // A: real LFH at 0, compress_size lied to ~4GiB.
        let mut cd_entry = |name: &str, csize: u32, fsize: u32, off: u32| {
            let mut e = Vec::new();
            e.extend_from_slice(&le32(0x0201_4b50));
            e.extend_from_slice(&le16(20));
            e.extend_from_slice(&le16(20));
            e.extend_from_slice(&le16(0));
            e.extend_from_slice(&le16(0));
            e.extend_from_slice(&le16(0));
            e.extend_from_slice(&le16(0));
            e.extend_from_slice(&le32(crc));
            e.extend_from_slice(&le32(csize));
            e.extend_from_slice(&le32(fsize));
            e.extend_from_slice(&le16(name.len() as u16));
            e.extend_from_slice(&le16(0));
            e.extend_from_slice(&le16(0));
            e.extend_from_slice(&le16(0));
            e.extend_from_slice(&le16(0));
            e.extend_from_slice(&le32(0));
            e.extend_from_slice(&le32(off));
            e.extend_from_slice(name.as_bytes());
            e
        };
        let a = cd_entry("a.png", 0xFFFF_F000, 4, 0);
        let b = cd_entry("b.png", 0, 0, 0xFFFF_FF00);
        out.extend_from_slice(&a);
        out.extend_from_slice(&b);
        let cd_len = out.len() as u32 - cd_off;
        out.extend_from_slice(&le32(0x0605_4b50));
        out.extend_from_slice(&le16(0));
        out.extend_from_slice(&le16(0));
        out.extend_from_slice(&le16(2));
        out.extend_from_slice(&le16(2));
        out.extend_from_slice(&le32(cd_len));
        out.extend_from_slice(&le32(cd_off));
        out.extend_from_slice(&le16(0));
        out
    }

    #[test]
    fn zip_oversized_compress_size_is_none() {
        // compress_size passes the end_offset overlap check (set by fake
        // entry B) but exceeds the real file — refuse before the alloc.
        let p = tmp_cbz("big-comp");
        std::fs::write(&p, crafted_zip_pair()).unwrap();
        assert_eq!(zip_read_entry(&p, "a.png"), None);
        std::fs::remove_file(&p).ok();
    }

    #[test]
    fn zip_huge_cd_declaration_fails_fast() {
        // Sparse 300MB file ending in an EOCD that declares a >cap CD:
        // size_cd stays inside the file (start_dir ≥ 0), so only the
        // absolute MAX_CD_BYTES bound stops the pre-parse allocation.
        let p = tmp_cbz("huge-cd");
        {
            let f = std::fs::File::create(&p).unwrap();
            f.set_len(300 * 1024 * 1024).unwrap();
        }
        use std::io::{Seek, Write};
        let mut f = std::fs::OpenOptions::new().write(true).open(&p).unwrap();
        f.seek(std::io::SeekFrom::End(-22)).unwrap();
        let mut eocd = Vec::new();
        eocd.extend_from_slice(&le32(0x0605_4b50));
        eocd.extend_from_slice(&le16(0));
        eocd.extend_from_slice(&le16(0));
        eocd.extend_from_slice(&le16(0));
        eocd.extend_from_slice(&le16(0));
        eocd.extend_from_slice(&le32(280 * 1024 * 1024)); // size_cd > MAX_CD_BYTES
        eocd.extend_from_slice(&le32(0));
        eocd.extend_from_slice(&le16(0));
        f.write_all(&eocd).unwrap();
        drop(f);
        assert!(zip_names(&p).is_none());
        std::fs::remove_file(&p).ok();
    }

    #[test]
    fn store_parts_refuse_oversized_declarations() {
        let p = tmp_cbz("store");
        std::fs::write(&p, b"0123456789").unwrap();
        // A part larger than its own volume: declared add_size must not
        // allocate — refuse before the buffer exists.
        let parts = [StorePart {
            volfile: p.clone(),
            offset: 0,
            len: u64::MAX / 2,
        }];
        assert!(read_store_parts(&parts, 4, 0).is_none());
        // A total beyond the entry cap is refused up front.
        let parts = [StorePart {
            volfile: p.clone(),
            offset: 0,
            len: 1,
        }];
        assert!(read_store_parts(&parts, MAX_ENTRY_BYTES + 1, 0).is_none());
        std::fs::remove_file(&p).ok();
    }

    #[test]
    fn r5_header_prefix_padding_is_bounded() {
        // 0x80 continuation bytes must not grow the header-prefix buffer
        // unbounded — the hdrlen vint is ≤11 bytes so the prefix stops
        // well before this 1KB pad could.
        let p = tmp_cbz("r5-pad");
        let mut bytes = RAR5_ID.to_vec();
        bytes.extend_from_slice(&[0x80u8; 1024]);
        std::fs::write(&p, bytes).unwrap();
        let mut fd = Fd::open(&p).ok().unwrap();
        fd.seek(RAR5_ID.len() as u64).ok().unwrap();
        let mut enc = false;
        assert!(r5_parse_block_header(&mut fd, &mut enc).is_err());
        std::fs::remove_file(&p).ok();
    }

    // ── path/url helpers (EPUB + zip name handling) ─────────────────────
    // These port Python's posixpath/urllib semantics verbatim — drift here
    // silently breaks spine resolution and archive member lookup.

    #[test]
    fn unquote_decodes_pct_and_keeps_literal_chars() {
        assert_eq!(unquote("a%20b"), "a b");
        assert_eq!(unquote("%E3%81%82"), "あ");
        assert_eq!(unquote("100%25"), "100%");
        assert_eq!(unquote("%41%42"), "AB");
        // '+' is literal in paths (unquote, not unquote_plus)
        assert_eq!(unquote("a+b"), "a+b");
        // malformed escapes stay literal
        assert_eq!(unquote("%zz"), "%zz");
        assert_eq!(unquote("%"), "%");
        assert_eq!(unquote("%2"), "%2");
        assert_eq!(unquote("%2g"), "%2g");
        // invalid UTF-8 → U+FFFD, never panic
        assert_eq!(unquote("%FF"), "\u{FFFD}");
        assert_eq!(unquote("caf%C3%A9"), "café");
    }

    #[test]
    fn posix_normpath_matches_python() {
        assert_eq!(posix_normpath(""), ".");
        assert_eq!(posix_normpath("/"), "/");
        assert_eq!(posix_normpath("//"), "//"); // POSIX keeps exactly //
        assert_eq!(posix_normpath("///"), "/");
        assert_eq!(posix_normpath("a/b/c"), "a/b/c");
        assert_eq!(posix_normpath("a//b"), "a/b");
        assert_eq!(posix_normpath("a/./b"), "a/b");
        assert_eq!(posix_normpath("./a"), "a");
        assert_eq!(posix_normpath("a/../b"), "b");
        assert_eq!(posix_normpath("../a"), "../a"); // leading .. kept relative
        assert_eq!(posix_normpath("a/../../b"), "../b");
        assert_eq!(posix_normpath("/a/../b"), "/b"); // .. can't escape root
        assert_eq!(posix_normpath("a/b/"), "a/b");
        assert_eq!(posix_normpath(".."), "..");
    }

    #[test]
    fn posix_dirname_edges() {
        assert_eq!(posix_dirname("a/b/c"), "a/b");
        assert_eq!(posix_dirname("a"), "");
        assert_eq!(posix_dirname("/a"), "/");
        assert_eq!(posix_dirname("//a"), "//"); // all-slash head kept verbatim
        assert_eq!(posix_dirname("a/b/"), "a/b");
        assert_eq!(posix_dirname("/"), "/");
        assert_eq!(posix_dirname("a/b"), "a");
    }

    #[test]
    fn urlsplit_path_strips_scheme_query_fragment() {
        assert_eq!(urlsplit_path("http://h/p?q#f"), "/p");
        assert_eq!(urlsplit_path("a/b?x=1"), "a/b");
        assert_eq!(urlsplit_path("a#frag"), "a");
        assert_eq!(urlsplit_path("scheme:rel/path"), "rel/path");
        assert_eq!(urlsplit_path("//host/dir/f"), "/dir/f");
        assert_eq!(urlsplit_path("dir/file"), "dir/file");
        // scheme must start with an ASCII letter
        assert_eq!(urlsplit_path("1abc:x"), "1abc:x");
        assert_eq!(urlsplit_path(""), "");
    }

    #[test]
    fn epub_resolve_join_and_normalize() {
        assert_eq!(epub_resolve("", "img/p.png"), "img/p.png");
        assert_eq!(epub_resolve("OEBPS", "img/p.png"), "OEBPS/img/p.png");
        assert_eq!(epub_resolve("OEBPS/", "img/p.png"), "OEBPS/img/p.png");
        assert_eq!(epub_resolve("OEBPS", "/abs/p.png"), "/abs/p.png");
        assert_eq!(epub_resolve("OEBPS", "../shared/p.png"), "shared/p.png");
        assert_eq!(epub_resolve("OEBPS", "a%20b.png"), "OEBPS/a b.png");
        assert_eq!(epub_resolve("OEBPS", "p.png?x#y"), "OEBPS/p.png");
        assert_eq!(epub_resolve("OEBPS", ""), "");
    }

    #[test]
    fn splitext_posix_rules() {
        assert_eq!(splitext("a.tar.gz"), ("a.tar", ".gz"));
        assert_eq!(splitext("noext"), ("noext", ""));
        assert_eq!(splitext(".hidden"), (".hidden", "")); // leading dot ≠ ext
        assert_eq!(splitext("dir/.h"), ("dir/.h", ""));
        assert_eq!(splitext("dir/a.b/c"), ("dir/a.b/c", "")); // dot before sep
        assert_eq!(splitext("a."), ("a", "."));
        assert_eq!(splitext("archive.RAR"), ("archive", ".RAR"));
    }

    #[test]
    fn next_newvol_and_oldvol_naming() {
        // new-style: increment last digit run, carry left
        assert_eq!(next_newvol("vol1.rar").ok().unwrap(), "vol2.rar");
        assert_eq!(next_newvol("vol9.rar").ok().unwrap(), "vol10.rar");
        assert_eq!(next_newvol("v01.part1.rar").ok().unwrap(), "v01.part2.rar");
        // no digit before a '/' boundary or at all → Fatal
        assert!(next_newvol("nodigits.rar").is_err());
        // old-style: .r00 → .r01, non-numeric ext → .r00
        assert_eq!(next_oldvol("a.r00"), "a.r01");
        assert_eq!(next_oldvol("a.rar"), "a.r00");
        assert_eq!(next_oldvol("a"), "a.r00");
    }

    // ── ZIP extra fields (decode_extra) ─────────────────────────────────

    fn extra_field(tp: u16, data: &[u8]) -> Vec<u8> {
        let mut v = tp.to_le_bytes().to_vec();
        v.extend_from_slice(&(data.len() as u16).to_le_bytes());
        v.extend_from_slice(data);
        v
    }

    #[test]
    fn decode_extra_zip64_pulls_only_sentinel_fields() {
        // All three sentinels → three u64s consumed in fixed order.
        let mut d = Vec::new();
        d.extend_from_slice(&111u64.to_le_bytes());
        d.extend_from_slice(&222u64.to_le_bytes());
        d.extend_from_slice(&333u64.to_le_bytes());
        let extra = extra_field(0x0001, &d);
        let (mut fs, mut cs, mut ho, mut name) = (
            u64::MAX,
            u32::MAX as u64,
            u32::MAX as u64,
            "raw".to_string(),
        );
        decode_extra(&extra, &mut fs, &mut cs, &mut ho, &mut name, 0).unwrap();
        assert_eq!((fs, cs, ho), (111, 222, 333));

        // Only compress_size sentinel → first u64 goes to compress_size;
        // header_offset is a normal value so nothing else is pulled.
        let mut d2 = Vec::new();
        d2.extend_from_slice(&777u64.to_le_bytes());
        let extra2 = extra_field(0x0001, &d2);
        let (mut fs2, mut cs2, mut ho2, mut n2) = (55u64, u32::MAX as u64, 42u64, "x".to_string());
        decode_extra(&extra2, &mut fs2, &mut cs2, &mut ho2, &mut n2, 0).unwrap();
        assert_eq!(fs2, 55); // untouched
        assert_eq!(cs2, 777);
        assert_eq!(ho2, 42); // untouched
    }

    #[test]
    fn decode_extra_zip64_truncated_is_err() {
        // Declared ln=8 but only 4 bytes present → whole CD must fail.
        let mut bad = 0x0001u16.to_le_bytes().to_vec();
        bad.extend_from_slice(&8u16.to_le_bytes());
        bad.extend_from_slice(&[0u8; 4]);
        let (mut fs, mut cs, mut ho, mut n) = (u64::MAX, 0u64, 0u64, "x".to_string());
        assert!(decode_extra(&bad, &mut fs, &mut cs, &mut ho, &mut n, 0).is_err());
        // ln=0 with a sentinel field → Err (no data to pull)
        let empty_zip64 = extra_field(0x0001, &[]);
        let (mut fs2, mut cs2, mut ho2, mut n2) = (u64::MAX, 0u64, 0u64, "x".to_string());
        assert!(decode_extra(&empty_zip64, &mut fs2, &mut cs2, &mut ho2, &mut n2, 0).is_err());
    }

    #[test]
    fn decode_extra_unicode_path_replaces_only_on_crc_match() {
        let raw = "readme.txt";
        let crc = crc32fast::hash(raw.as_bytes());
        // version 1 + matching crc + UTF-8 name → filename replaced
        let mut d = vec![0x01u8];
        d.extend_from_slice(&crc.to_le_bytes());
        d.extend_from_slice("リードミー.txt".as_bytes());
        let extra = extra_field(0x7075, &d);
        let (mut fs, mut cs, mut ho, mut name) = (1u64, 2u64, 3u64, raw.to_string());
        decode_extra(&extra, &mut fs, &mut cs, &mut ho, &mut name, crc).unwrap();
        assert_eq!(name, "リードミー.txt");
        // crc mismatch → original kept
        let (mut fs2, mut cs2, mut ho2, mut name2) = (1u64, 2u64, 3u64, raw.to_string());
        decode_extra(&extra, &mut fs2, &mut cs2, &mut ho2, &mut name2, crc ^ 1).unwrap();
        assert_eq!(name2, "readme.txt");
        // version != 1 → ignored
        let mut d3 = vec![0x02u8];
        d3.extend_from_slice(&crc.to_le_bytes());
        d3.extend_from_slice("other.txt".as_bytes());
        let extra3 = extra_field(0x7075, &d3);
        let (mut fs3, mut cs3, mut ho3, mut name3) = (1u64, 2u64, 3u64, raw.to_string());
        decode_extra(&extra3, &mut fs3, &mut cs3, &mut ho3, &mut name3, crc).unwrap();
        assert_eq!(name3, "readme.txt");
        // invalid UTF-8 in the unicode name → Err (BadZipFile equivalent)
        let mut d4 = vec![0x01u8];
        d4.extend_from_slice(&crc.to_le_bytes());
        d4.extend_from_slice(&[0xFF, 0xFE]);
        let extra4 = extra_field(0x7075, &d4);
        let (mut fs4, mut cs4, mut ho4, mut name4) = (1u64, 2u64, 3u64, raw.to_string());
        assert!(decode_extra(&extra4, &mut fs4, &mut cs4, &mut ho4, &mut name4, crc).is_err());
    }

    // ── RAR3 UnicodeFilename decompression ──────────────────────────────
    // encdata[0] = default high byte; then 2-bit symbols per flag byte:
    // 0→(lo,0)  1→(lo,hi)  2→(lo,h)  3→run from std_name (n+2, or
    // (n&0x7f)+2 with +c wrap when n&0x80).

    #[test]
    fn unicode_filename_basic_symbol_types() {
        // empty encdata → empty name, failed flag set by first enc_byte
        let mut u = UnicodeFilename::new(b"", &[]);
        assert_eq!(u.decode(), "");
        assert!(u.failed);
        // type 0: char = raw byte (ASCII)
        let mut u = UnicodeFilename::new(b"", &[0x00, 0x00, 0x41]);
        assert_eq!(u.decode(), "A");
        // type 1: char = lo | hi<<8 → codepoint 0x3041
        let mut u = UnicodeFilename::new(b"", &[0x30, 0x40, 0x41]);
        assert_eq!(u.decode().chars().next().unwrap() as u32, 0x3041);
        // type 2: full 16-bit → codepoint 0x3042
        let mut u = UnicodeFilename::new(b"", &[0x00, 0x80, 0x42, 0x30]);
        assert_eq!(u.decode().chars().next().unwrap() as u32, 0x3042);
        // four type-0 symbols share one flag byte (2 bits each)
        let mut u = UnicodeFilename::new(b"", &[0x00, 0x00, 0x41, 0x42, 0x43, 0x44]);
        assert_eq!(u.decode(), "ABCD");
    }

    #[test]
    fn unicode_filename_type3_runs_from_std_name() {
        // n=1 → 3 chars from std_name, high byte 0 → ASCII
        let mut u = UnicodeFilename::new(b"abc", &[0x00, 0xC0, 0x01]);
        assert_eq!(u.decode(), "abc");
        // n=0x81 → (0x81&0x7f)+2 = 3 chars, each std_byte + c (wrap), hi
        let mut u = UnicodeFilename::new(b"abc", &[0x00, 0xC0, 0x81, 0x01]);
        assert_eq!(u.decode(), "bcd");
        // std_name exhausted → '?' fill + failed flag (n+2 = 7 reps)
        let mut u = UnicodeFilename::new(b"a", &[0x00, 0xC0, 0x05]);
        let out = u.decode();
        assert_eq!(out, "a??????");
        assert!(u.failed);
    }

    // ── truncation / malformed fixtures: never panic, fail closed ───────

    #[test]
    fn unmarked_names_are_read_as_whoever_wrote_them_meant() {
        let of = decode_unmarked;
        assert_eq!(of(&["第１巻/01.jpg".as_bytes()]), ["第１巻/01.jpg"]);
        // Every second byte of these is a backslash.
        assert_eq!(
            of(&[b"\x83\x5c\x95\x5c\x8f\x5c/01.jpg", b"cover.jpg"]),
            ["ソ表十/01.jpg", "cover.jpg"]
        );
        // `\x82` alone is no Shift JIS, so nothing in this archive is.
        assert_eq!(of(&[b"caf\x82", b"\x83\x5c.jpg"]), ["café", "â\\.jpg"]);
        // These would do as Shift JIS.
        assert_eq!(
            of(&[b"Pok\x82mon Adventures 01/001.jpg", b"K\x94ln/Gr\x81n.jpg"]),
            ["Pokémon Adventures 01/001.jpg", "Köln/Grün.jpg"]
        );
        for (raw, name) in [
            (&b"Pok\x82mon/001.jpg"[..], "Pokémon/001.jpg"),
            (b"K\x94ln 1/001.jpg", "Köln 1/001.jpg"),
            (b"S\x82rie 1/001.jpg", "Série 1/001.jpg"),
            (b"M\x8eRCHEN/001.jpg", "MÄRCHEN/001.jpg"),
        ] {
            assert_eq!(of(&[raw]), [name]);
        }
        for name in [
            "page１０.jpg",
            "vol１/001.jpg",
            "ch１２/001.jpg",
            "Dキス/001.jpg",
            "Aコ.jpg",
        ] {
            let raw = encoding_rs::SHIFT_JIS.encode(name).0;
            assert_eq!(of(&[&raw]), [name]);
        }
        assert_eq!(
            of(&[b"vol.1 \x92\xaa\x95\x97/A\x89\xe6.jpg"]),
            ["vol.1 潮風/A画.jpg"]
        );
    }

    #[test]
    fn what_a_name_was_taken_for_still_leads_to_it() {
        // As Windows in Japan makes it: Shift JIS, and nothing says so.
        let raw = |name: &str| encoding_rs::SHIFT_JIS.encode(name).0.into_owned();
        let p = tmp_cbz("oldnames");
        make_zip(
            &p,
            &[
                (raw("潮風/第1話/表紙.jpg"), b"one"),
                (raw("潮風/第2話/001.jpg"), b"two"),
                (raw("cover.jpg"), b"cover"),
            ],
        );
        let old = |name: &str| decode_cp437(&raw(name));
        let a = open_archive(&p).unwrap();
        let names = a.zip_names().unwrap();
        assert_eq!(names[0], "潮風/第1話/表紙.jpg");
        for name in &names {
            let want = a.read_entry(&p, name).unwrap();
            assert_eq!(a.read_entry(&p, &old(name)).unwrap(), want, "{name}");
            assert_eq!(zip_read_entry(&p, &old(name)).unwrap(), want, "{name}");
        }
        // A listing of the old folder names its pages anew.
        let mixed = format!("{}/表紙.jpg", old("潮風/第1話"));
        assert_eq!(a.read_entry(&p, &mixed).unwrap(), b"one");
        assert_eq!(a.folder_now(&old("潮風")).as_deref(), Some("潮風"));
        assert_eq!(
            a.folder_now(&old("潮風/第2話")).as_deref(),
            Some("潮風/第2話")
        );
        assert_eq!(a.folder_now("潮風/第2話"), None, "that is its name");
        assert_eq!(a.folder_now(&old("潮風/第3話")), None);
        assert_eq!(a.folder_now(&old("潮")), None);
        assert!(may_be_old_name(&old("潮風/第1話")));
        assert!(!may_be_old_name("潮風/第1話") && !may_be_old_name("ch 1"));
        assert_eq!(a.read_entry(&p, &old("潮風/第3話/001.jpg")), None);
        assert_eq!(a.read_entry(&p, &old("潮風/第1話")), None);
        let _ = std::fs::remove_file(&p);
    }

    #[test]
    fn zip_names_on_truncated_file_never_panics() {
        let p = tmp_cbz("trunc");
        make_zip(&p, &[("001.png", b"data"), ("002.png", b"more")]);
        let full = std::fs::read(&p).unwrap();
        // EOCD is exactly the last 22 bytes — removing it must yield None.
        std::fs::write(&p, &full[..full.len() - 22]).unwrap();
        assert!(zip_names(&p).is_none());
        // Mid-file cuts: whatever comes back must be a clean None or a
        // consistent listing — the contract is "no panic, no garbage".
        for cut in [8usize, full.len() / 3, full.len() / 2] {
            std::fs::write(&p, &full[..cut]).unwrap();
            let _ = zip_names(&p);
            let _ = zip_read_entry(&p, "001.png");
        }
        std::fs::remove_file(&p).ok();
    }

    #[test]
    fn rar_names_on_truncated_and_empty_files() {
        let p = tmp_rar("empty");
        // Nonexistent path → None (fd-level failure → Python decides).
        assert!(rar_names(&p).is_none());
        // NotRarFile contract: garbage/empty input lists as [] — the
        // caller keys off the .rar/.cbr extension, not this result.
        std::fs::write(&p, b"not a rar at all").unwrap();
        assert_eq!(rar_names(&p), Some(vec![]));
        std::fs::write(&p, b"").unwrap();
        assert_eq!(rar_names(&p), Some(vec![]));
        // Truncated mid-archive: Partial semantics keep already-parsed
        // names or fail — both acceptable, panic is not.
        make_rar3_store(
            &p,
            &[(b"a.png".to_vec(), b"1", 0), (b"b.png".to_vec(), b"22", 0)],
        );
        let full = std::fs::read(&p).unwrap();
        std::fs::write(&p, &full[..full.len() - 8]).unwrap();
        let _ = rar_names(&p);
        std::fs::remove_file(&p).ok();
    }

    // ── EPUB spine resolution (epub_raw_with) ───────────────────────────

    #[test]
    fn epub_spine_resolves_images_in_document_order() {
        let p = tmp_cbz("epub");
        make_zip(
            &p,
            &[
                (
                    "META-INF/container.xml",
                    br#"<?xml version="1.0"?>
<container xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
  <rootfiles><rootfile full-path="OEBPS/content.opf"/></rootfiles>
</container>"#,
                ),
                (
                    "OEBPS/content.opf",
                    br#"<?xml version="1.0"?>
<package xmlns="http://www.idpf.org/2007/opf" version="3.0">
  <manifest>
    <item id="p1" href="page1.xhtml" media-type="application/xhtml+xml"/>
    <item id="p2" href="page2.xhtml" media-type="application/xhtml+xml"/>
  </manifest>
  <spine>
    <itemref idref="p1"/>
    <itemref idref="p2"/>
    <itemref idref="missing"/>
  </spine>
</package>"#,
                ),
                (
                    "OEBPS/page1.xhtml",
                    br#"<?xml version="1.0"?>
<html xmlns="http://www.w3.org/1999/xhtml" xmlns:xlink="http://www.w3.org/1999/xlink">
<body>
  <img src="img/p1.png"/>
  <image xlink:href="img/p2.png"/>
  <image href="img/p3.png"/>
</body>
</html>"#,
                ),
                (
                    "OEBPS/page2.xhtml",
                    br#"<?xml version="1.0"?>
<html xmlns="http://www.w3.org/1999/xhtml">
<body><img src="../shared/p9.png"/></body>
</html>"#,
                ),
                ("OEBPS/img/p1.png", b"1"),
                ("OEBPS/img/p2.png", b"2"),
                ("OEBPS/img/p3.png", b"3"),
            ],
        );
        let (raw, spine) = epub_raw(&p).expect("epub must parse");
        // raw = every zip member name
        assert!(raw.iter().any(|n| n == "OEBPS/page1.xhtml"));
        // spine = resolved image paths in document order; the dangling
        // itemref ("missing") contributes nothing; ../ escapes opf_dir.
        assert_eq!(
            spine,
            vec![
                "OEBPS/img/p1.png".to_string(),
                "OEBPS/img/p2.png".to_string(),
                "OEBPS/img/p3.png".to_string(),
                "shared/p9.png".to_string(),
            ]
        );
        std::fs::remove_file(&p).ok();
    }

    #[test]
    fn epub_raw_without_container_yields_empty_spine() {
        // Any spine-level failure falls back to "natural order of raw" —
        // the contract is Some((raw, [])), never a panic or None-for-zip.
        let p = tmp_cbz("epub-bad");
        make_zip(&p, &[("random.txt", b"no xml here")]);
        let (raw, spine) = epub_raw(&p).expect("valid zip still lists raw");
        assert_eq!(raw, vec!["random.txt".to_string()]);
        assert!(spine.is_empty());
        std::fs::remove_file(&p).ok();
    }
}
