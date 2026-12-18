import Foundation
import XCTest
@testable import BookqCore

/// Downloaded pages live at `<scope>/<leafDirectory(leaf)>/<pageFile(name)>`.
/// A name that cannot be one file name gets a fixed-length one; every name
/// that could be saved before keeps its old spelling.
final class OfflineStorageNameTests: XCTestCase {
    private let nfc = "\u{30AC}"            // ガ
    private let nfd = "\u{30AB}\u{3099}"    // カ + combining dakuten

    /// What every release so far named a leaf directory with.
    private func foundationEncoded(_ s: String) -> String? {
        var cs = CharacterSet.alphanumerics
        cs.insert(charactersIn: "-_.")
        return s.addingPercentEncoding(withAllowedCharacters: cs)
    }

    private func isHashed(_ name: String) -> Bool {
        name.hasPrefix("+") && name.utf8.count == 65
            && name.dropFirst().allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    // MARK: - Leaf directories

    func testShortLeafKeepsItsPercentEncodedName() {
        for leaf in ["w", "作品B/第1話", "a+b c%d", "S/" + nfc, "S/" + nfd, "x.cbz"] {
            XCTAssertEqual(OfflineStorageName.leafDirectory(leaf), foundationEncoded(leaf), leaf)
        }
        XCTAssertEqual(OfflineStorageName.leafDirectory(""), "__root__")
    }

    #if canImport(Darwin)
    /// The spelled-out encoder is Foundation's, byte for byte — a drift
    /// would orphan every download already on disk.
    func testPercentEncodingMatchesFoundation() {
        var samples = ["", "~!*'();:@&=$,/?#[] %+", "é Å ｱ ｶﾞ", nfc, nfd, "\u{0}\u{1F}\u{7F}",
                       "😀👨‍👩‍👧", "\u{E000}\u{10FFFF}", "漢字かなカナ한글"]
        var rng = SystemRandomNumberGenerator()
        let ranges: [ClosedRange<UInt32>] = [0x20...0x7E, 0xA0...0x24F, 0x300...0x36F,
                                             0x3040...0x30FF, 0x4E00...0x9FFF, 0xAC00...0xD7A3,
                                             0xFF00...0xFFEF, 0x1F300...0x1FAFF, 0x0...0x1F]
        for _ in 0..<2000 {
            var scalars = String.UnicodeScalarView()
            for _ in 0..<Int.random(in: 1...12, using: &rng) {
                let r = ranges.randomElement(using: &rng)!
                if let u = UnicodeScalar(UInt32.random(in: r, using: &rng)) { scalars.append(u) }
            }
            samples.append(String(scalars))
        }
        for s in samples {
            XCTAssertEqual(OfflineStorageName.percentEncoded(s), foundationEncoded(s),
                           s.unicodeScalars.map { String($0.value, radix: 16) }.joined(separator: " "))
        }
    }
    #endif

    /// 9 bytes a Japanese character: 28 fit in 255, 29 do not.
    func testLongJapaneseLeafGetsFixedLengthName() {
        let fits = "vol" + String(repeating: "漢", count: 28)     // 3 + 252
        let over = "vol" + String(repeating: "漢", count: 29)     // 3 + 261
        XCTAssertEqual(OfflineStorageName.leafDirectory(fits).utf8.count, 255)
        XCTAssertEqual(OfflineStorageName.leafDirectory(fits), foundationEncoded(fits))
        let name = OfflineStorageName.leafDirectory(over)
        XCTAssertTrue(isHashed(name), name)
        XCTAssertEqual(OfflineStorageName.leafDirectory(over), name, "deterministic")

        let leaf = "転生したらスライムだった件/転生したらスライムだった件 第01巻"
        XCTAssertEqual(foundationEncoded(leaf)?.utf8.count, 260)
        XCTAssertTrue(isHashed(OfflineStorageName.leafDirectory(leaf)))
    }

    func testFixedLengthNamesKeepByteIdentity() {
        let long = String(repeating: "あ", count: 40)
        let a = OfflineStorageName.leafDirectory(long + "/" + nfc)
        let b = OfflineStorageName.leafDirectory(long + "/" + nfd)
        XCTAssertTrue(isHashed(a) && isHashed(b))
        XCTAssertNotEqual(a, b, "NFC and NFD spellings are two folders")
        // SHA-256 of the UTF-8 bytes: "abc" is the FIPS 180-2 vector.
        XCTAssertEqual(OfflineStorageName.hashed("abc"),
                       "+ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    /// "+" is always escaped by the encoding, so a fixed-length name is
    /// never another leaf's encoded name — even a leaf literally named
    /// like one.
    func testFixedLengthNameNeverEqualsAnEncodedName() {
        let hashed = OfflineStorageName.leafDirectory(String(repeating: "漢", count: 40))
        XCTAssertEqual(OfflineStorageName.leafDirectory(hashed), "%2B" + hashed.dropFirst())
        XCTAssertFalse(OfflineStorageName.percentEncoded("a+b").contains("+"))
    }

    func testDotLeavesCannotNameTheScopeDirectory() {
        XCTAssertTrue(isHashed(OfflineStorageName.leafDirectory(".")))
        XCTAssertTrue(isHashed(OfflineStorageName.leafDirectory("..")))
        XCTAssertEqual(OfflineStorageName.leafDirectory("..."), "...")
    }

    // MARK: - Page files

    func testPageNamesThatFitStayAsListed() {
        for name in ["p1.jpg", "sub/p1.jpg", "a+b#c?d%e.png", "100%25.png",
                     String(repeating: "漢", count: 255),          // 765 bytes, fits
                     "第01巻/" + String(repeating: "か", count: 200) + ".jpg"] {
            XCTAssertEqual(OfflineStorageName.pageFile(name), name)
        }
    }

    func testPageNamesThatCannotBeFileNamesAreHashed() {
        let cases = [
            String(repeating: "漢", count: 256),                  // 256 units
            "sub/" + String(repeating: "\u{30AC}", count: 128),   // NFD: 256 units
            String(repeating: "\u{01D6}", count: 86),             // ǖ: 3 units each
            "../escape.jpg", "a/./b.jpg", "a//b.jpg", "/abs.jpg", "dir/", "",
        ]
        for name in cases {
            let stored = OfflineStorageName.pageFile(name)
            XCTAssertTrue(isHashed(stored), "\(name) → \(stored)")
            XCTAssertTrue(OfflineStorageName.fitsAsComponent(stored))
        }
        XCTAssertNotEqual(OfflineStorageName.pageFile("x/" + nfc + String(repeating: "あ", count: 300)),
                          OfflineStorageName.pageFile("x/" + nfd + String(repeating: "あ", count: 300)))
    }

    // MARK: - Normalization twins

    /// APFS keeps NFC and NFD spellings of a name as one file; the server
    /// lists them as two pages. Every spelling of such a group is a twin —
    /// whatever the order — and nothing else is.
    func testNormalizationTwinsAreEverySpellingOfASharedName() {
        let a = nfc + ".jpg", b = nfd + ".jpg"
        let twins = OfflineStorageName.normalizationTwins(["x.jpg", a, "y.jpg", b, a])
        XCTAssertEqual(twins.map { Array($0.utf8) }, [Array(a.utf8), Array(b.utf8)])
        XCTAssertEqual(OfflineStorageName.normalizationTwins([b, "x.jpg", a]).map { Array($0.utf8) },
                       [Array(b.utf8), Array(a.utf8)], "listing order")
        // One spelling alone, however it is spelled, stays as listed.
        XCTAssertEqual(OfflineStorageName.normalizationTwins([a, "x.jpg"]), [])
        XCTAssertEqual(OfflineStorageName.normalizationTwins([b, b]), [])
        // Twins inside a subdirectory name too ("sub" is one path on disk).
        let subA = nfc + "/p.jpg", subB = nfd + "/p.jpg"
        XCTAssertEqual(OfflineStorageName.normalizationTwins([subA, subB, nfd + "/q.jpg"]).count, 2)
        // Case is not folded: on the device APFS is case-sensitive.
        XCTAssertEqual(OfflineStorageName.normalizationTwins(["A.jpg", "a.jpg"]), [])
        XCTAssertEqual(OfflineStorageName.normalizationTwins([]), [])
    }

    func testHashedPageFileIsPerSpelling() {
        let a = OfflineStorageName.pageFile(nfc + ".jpg", hashed: true)
        let b = OfflineStorageName.pageFile(nfd + ".jpg", hashed: true)
        XCTAssertTrue(isHashed(a) && isHashed(b))
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(OfflineStorageName.pageFile("sub/" + nfc + ".jpg", hashed: true),
                       OfflineStorageName.hashed("sub/" + nfc + ".jpg"), "one file, no subdirectory")
        XCTAssertEqual(Array(OfflineStorageName.pageFile(nfd + ".jpg").utf8), Array((nfd + ".jpg").utf8))
        XCTAssertEqual(Array(OfflineStorageName.pageFile(nfd + ".jpg", hashed: false).utf8),
                       Array((nfd + ".jpg").utf8))
    }

    /// The APFS model, at its edges (each case measured on APFS).
    func testComponentLimitCountsDecomposedUTF16() {
        XCTAssertTrue(OfflineStorageName.fitsAsComponent(String(repeating: "a", count: 255)))
        XCTAssertFalse(OfflineStorageName.fitsAsComponent(String(repeating: "a", count: 256)))
        XCTAssertTrue(OfflineStorageName.fitsAsComponent(String(repeating: "\u{30AC}", count: 127)))
        XCTAssertFalse(OfflineStorageName.fitsAsComponent(String(repeating: "\u{30AC}", count: 128)))
        XCTAssertTrue(OfflineStorageName.fitsAsComponent(String(repeating: "\u{01D6}", count: 85)))
        XCTAssertFalse(OfflineStorageName.fitsAsComponent(String(repeating: "\u{01D6}", count: 86)))
        XCTAssertFalse(OfflineStorageName.fitsAsComponent(String(repeating: "😀", count: 128)))
    }
}
