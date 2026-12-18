import XCTest
@testable import BookqCore

final class BrowsePathKeyTests: XCTestCase {
    private let nfc = "\u{30AC}"        // ガ (U+30AC)
    private let nfd = "\u{30AB}\u{3099}" // カ + combining voiced mark

    func testDistinguishesCanonicalEquivalentSpellings() {
        XCTAssertEqual(nfc, nfd, "Swift String equality is canonical")
        let a = BrowsePathKey(nfc)
        let b = BrowsePathKey(nfd)
        XCTAssertNotEqual(a, b)
        var set: Set<BrowsePathKey> = [a, b]
        XCTAssertEqual(set.count, 2)
        set.insert(BrowsePathKey(nfc))
        XCTAssertEqual(set.count, 2)
    }

    func testStableIDDoesNotCollideAcrossNormalization() {
        let a = BrowsePathKey.stableID(prefix: "folder", path: "Series/\(nfc)")
        let b = BrowsePathKey.stableID(prefix: "folder", path: "Series/\(nfd)")
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(a, BrowsePathKey.stableID(prefix: "folder",
                                                 path: "Series/\(nfc)"))
        XCTAssertFalse(a.contains("/"))
    }

    func testIsSameOrDescendantUsesPathBoundaries() {
        let key = BrowsePathKey("Series/Vol/1")
        XCTAssertTrue(key.isSameOrDescendant(of: "Series/Vol/1"))
        XCTAssertTrue(key.isSameOrDescendant(of: "Series/Vol"))
        XCTAssertTrue(key.isSameOrDescendant(of: "Series"))
        XCTAssertFalse(key.isSameOrDescendant(of: "Series/Vol/10"))
        XCTAssertFalse(key.isSameOrDescendant(of: "Series/Vol/"))
        XCTAssertFalse(key.isSameOrDescendant(of: "Other"))
        XCTAssertFalse(BrowsePathKey("Series").isSameOrDescendant(of: "Other"))
        XCTAssertTrue(key.isSameOrDescendant(of: ""))
        XCTAssertTrue(BrowsePathKey("").isSameOrDescendant(of: ""))
    }

    func testIsSameOrDescendantComparesBytes() {
        let key = BrowsePathKey("Series/\(nfc)")
        XCTAssertTrue(key.isSameOrDescendant(of: "Series/\(nfc)"))
        XCTAssertFalse(key.isSameOrDescendant(of: "Series/\(nfd)"))
    }
}
