import Foundation

/// File names for downloaded pages: `<scope dir>/<leafDirectory(leaf)>/
/// <pageFile(name)>`.
///
/// A leaf directory is named by percent-encoding the leaf path's bytes, so
/// NFC and NFD spellings of a folder get two directories. Percent-encoding
/// makes a Japanese character 9 bytes, and a file name holds at most 255:
/// a leaf of about 29 Japanese characters had no directory it could be
/// saved in, and its download failed with POSIX 63 (File name too long).
/// Such a leaf — and only such a leaf — gets a fixed-length name from the
/// SHA-256 of its UTF-8 bytes instead. Every leaf that could be saved
/// before keeps the name it had, so downloads already on disk stay where
/// they are, an older build still finds them, and no lookup has to try a
/// second spelling.
///
/// A hashed name starts with "+", which percent-encoding always escapes:
/// no leaf's encoded name can be one, so an older build — which only ever
/// opens directories named by its own records — never takes a new
/// directory for one of its leaves.
///
/// Page names are stored as listed (an archive entry's "sub/p.jpg" is a
/// subdirectory) unless one of their components cannot be a file name:
/// too long, empty, "." or "..". The whole name then becomes one hashed
/// file in the leaf directory. A name from the server's file system always
/// fits; an archive entry need not.
///
/// APFS does not tell names apart that differ only in Unicode
/// normalization: NFC "ガ.jpg" and NFD "ガ.jpg" are one file there, while
/// the server lists them as two pages. A leaf listing both spellings
/// (`normalizationTwins`) saves each of them as its own hashed file
/// instead; the caller records which names those were and passes
/// `hashed: true` for them. Every other name keeps the place it had.
public enum OfflineStorageName {
    /// The most UTF-16 code units of a name's canonical decomposition one
    /// path component may have on APFS (measured: 255 kanji fit, 256 do
    /// not; 128 precomposed "ガ" do not — they decompose to 256).
    public static let componentLimit = 255

    /// The directory of the loose images at the library root (leaf "").
    public static let rootLeafDirectory = "__root__"

    /// Whether `name` can be one path component as it is.
    public static func fitsAsComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".."
            && !name.utf8.contains(UInt8(ascii: "/"))
            && !name.utf8.contains(0)
            && name.decomposedStringWithCanonicalMapping.utf16.count <= componentLimit
    }

    /// The directory name of `leaf` in its scope's directory.
    public static func leafDirectory(_ leaf: String) -> String {
        if leaf.isEmpty { return rootLeafDirectory }
        let encoded = percentEncoded(leaf)
        return fitsAsComponent(encoded) ? encoded : hashed(leaf)
    }

    /// Where page `name` is stored, relative to its leaf directory: the
    /// name itself, or one fixed-length file name — always the latter when
    /// `hashed` (a name `normalizationTwins` returned).
    public static func pageFile(_ name: String, hashed forceHashed: Bool = false) -> String {
        !forceHashed && ServerPath.components(name).allSatisfy(fitsAsComponent)
            ? name : hashed(name)
    }

    /// The names in a leaf's listing that a normalization-insensitive file
    /// system would store as one file: every spelling (by bytes) whose
    /// canonical form another, differently spelled name of the listing
    /// shares. All of a group are returned, not all but the first, so the
    /// result does not depend on the listing's order or on which spelling
    /// an earlier download saved as listed. In listing order, each spelling
    /// once; empty for nearly every leaf.
    public static func normalizationTwins(_ names: [String]) -> [String] {
        // Keyed by the canonical form's bytes: deliberately folding.
        var spellings: [String: ServerPathSet] = [:]
        for name in names {
            spellings[canonicalKey(name), default: []].insert(name)
        }
        var seen = ServerPathSet()
        return names.filter { name in
            (spellings[canonicalKey(name)]?.count ?? 0) > 1 && seen.insert(name)
        }
    }

    private static func canonicalKey(_ name: String) -> String {
        ServerPath.key(name.precomposedStringWithCanonicalMapping)
    }

    /// The leaf directory naming every release has used: each UTF-8 byte
    /// outside `[A-Za-z0-9._-]` becomes `%XX` (upper-case hex) — exactly
    /// what Foundation's `addingPercentEncoding(withAllowedCharacters:)`
    /// gives for `.alphanumerics` plus "-_." (non-ASCII letters included:
    /// it only keeps ASCII), spelled out so it cannot drift.
    public static func percentEncoded(_ s: String) -> String {
        var out: [UInt8] = []
        out.reserveCapacity(s.utf8.count)
        for b in s.utf8 {
            switch b {
            case UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "a")...UInt8(ascii: "z"),
                 UInt8(ascii: "-"), UInt8(ascii: "_"), UInt8(ascii: "."):
                out.append(b)
            default:
                out.append(UInt8(ascii: "%"))
                out.append(hexDigits[Int(b >> 4)])
                out.append(hexDigits[Int(b & 0x0F)])
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// "+" and the SHA-256 of `s`'s UTF-8 bytes in lower-case hex: 65
    /// ASCII characters.
    static func hashed(_ s: String) -> String {
        "+" + SHA256.hash(Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static let hexDigits = Array("0123456789ABCDEF".utf8)
}
