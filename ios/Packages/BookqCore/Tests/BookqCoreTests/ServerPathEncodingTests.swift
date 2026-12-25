import XCTest
@testable import BookqCore

final class ServerPathEncodingTests: XCTestCase {
    func testCanonicalEquivalentPathsHaveDistinctRoundTrippableKeys() {
        let pre = "シリーズ/ガ"
        let de = "シリーズ/カ\u{3099}"

        let preKey = ServerPathEncoding.key(for: pre)
        let deKey = ServerPathEncoding.key(for: de)

        XCTAssertNotEqual(preKey, deKey)
        XCTAssertEqual(ServerPathEncoding.path(forKey: preKey), pre)
        XCTAssertEqual(ServerPathEncoding.path(forKey: deKey), de)
    }

    func testEmptyRootPathRoundTrips() {
        let key = ServerPathEncoding.key(for: "")
        XCTAssertEqual(ServerPathEncoding.path(forKey: key), "")
    }

    func testMalformedKeysAreRejected() {
        XCTAssertNil(ServerPathEncoding.path(forKey: "plain/path"))
        XCTAssertNil(ServerPathEncoding.path(forKey: "u8:not-base64!!"))
        XCTAssertNil(ServerPathEncoding.path(forKey: "u8://8"))  // invalid UTF-8
    }
}
