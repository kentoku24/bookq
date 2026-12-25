import XCTest
@testable import BookqCore

/// Canonical-JSON + manifest-digest golden tests — the fixture is
/// `manifestDigestCases` in `tests/fixtures/reader_sync_cases.json` (#280),
/// which the server and the web are held to as well. The digest is never
/// hand-copied here: any drift between the languages fails.
final class CanonicalJSONTests: XCTestCase {

    /// (manifest content + initial, expected digest) cases from the shared
    /// fixture — every entry, matching the Python side's full iteration.
    static func digestCases() -> [(manifest: [String: Any], digest: String)] {
        let url = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../../../../tests/fixtures/reader_sync_cases.json")
        let fixture = try! JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        return (fixture["manifestDigestCases"] as! [[String: Any]]).map {
            ($0["manifest"] as! [String: Any], $0["expectDigest"] as! String)
        }
    }

    /// First case — used by tests that need any single fixture pair.
    static func digestCase() -> (manifest: [String: Any], digest: String) {
        digestCases()[0]
    }

    /// Python: {"b": 1, "a": true, "u": "作品"}
    /// → {"a":true,"b":1,"u":"作品"} — sorted, compact, ASCII-escaped.
    func testCanonicalEncoding() {
        let s = CanonicalJSON.encode(["b": 1, "a": true, "u": "作品"])
        XCTAssertEqual(s, "{\"a\":true,\"b\":1,\"u\":\"\\u4f5c\\u54c1\"}")
    }

    /// NSNumber bridging must NOT collapse 1 → true / false → 0.
    /// (JSONSerialization decodes all JSON scalars as NSNumber.)
    func testBoolVersusNumberRoundTrip() throws {
        let src = "{\"a\":true,\"b\":1,\"c\":0,\"d\":false}"
        let obj = try JSONSerialization.jsonObject(
            with: Data(src.utf8)) as! [String: Any]
        XCTAssertEqual(CanonicalJSON.encode(obj), src)
    }

    /// Golden vector from the shared fixture — content keys only
    /// (v/folder/offset/chapters/pageRefs/spreadTable).
    func testManifestDigestGolden() {
        for (manifest, digest) in Self.digestCases() {
            XCTAssertEqual(CanonicalJSON.manifestDigest(manifest), digest)
        }
    }

    /// The digest must change when content changes (typo/classification).
    func testManifestDigestSensitive() {
        let (manifest, digest) = Self.digestCase()
        var m = manifest
        m["offset"] = 0
        XCTAssertNotEqual(CanonicalJSON.manifestDigest(m), digest)
    }

    static var manifestFixture: [String: Any] {
        var (manifest, digest) = digestCase()
        manifest["digest"] = digest
        return manifest
    }
}

/// PairManifest.parse — wire-dict → typed manifest.
final class PairManifestTests: XCTestCase {
    func testParse() {
        let m = PairManifest.parse(CanonicalJSONTests.manifestFixture)
        XCTAssertNotNil(m)
        XCTAssertEqual(m?.spreadTable.count, 2)
        XCTAssertEqual(m?.spreadIndex(byId: "s1"), 1)
        XCTAssertNil(m?.spreadTable[1].left)   // trailing blank side
    }

    func testParseRejectsMalformed() {
        var bad = CanonicalJSONTests.manifestFixture
        bad["spreadTable"] = [["id": 42]]
        XCTAssertNil(PairManifest.parse(bad))
        bad = CanonicalJSONTests.manifestFixture
        bad.removeValue(forKey: "chapters")
        XCTAssertNil(PairManifest.parse(bad))
    }

    /// Only the manifest that was announced, whole, is taken.
    func testVerified() throws {
        let m = CanonicalJSONTests.manifestFixture, digest = m["digest"] as! String
        let text = String(decoding: try JSONSerialization.data(withJSONObject: m), as: UTF8.self)
        XCTAssertEqual(PairManifest.verified(text, digest: digest), PairManifest.parse(m))
        XCTAssertNil(PairManifest.verified(text, digest: "sha256:0"))
        XCTAssertNil(PairManifest.verified(String(text.dropLast()), digest: digest))
        XCTAssertNil(PairManifest.verified(text.replacingOccurrences(of: "p1.png", with: "p9.png"), digest: digest))
    }
}
