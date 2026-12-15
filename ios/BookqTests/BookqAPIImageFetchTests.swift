import XCTest
@testable import Bookq

/// Conditional media fetches back the custom image disk cache. These are
/// wire-level contracts: validators go out unchanged, 304 stays body-less,
/// and ordinary callers can still receive plain bytes through imageData.
final class BookqAPIImageFetchTests: XCTestCase {
    override func setUp() async throws { StubURLProtocol.reset() }

    private let png = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAIAAAD8GO2jAAAAOUlEQVR4nO3RQQ0AQAjEwOXU4D8IPAnlw68jYElKTXcuvdP1eGDBHyATIRMhEyETIRMhEyETIROFfN/nAUTFOdz1AAAAAElFTkSuQmCC")!

    func testValidatorIsSentAnd304MapsToNotModified() async throws {
        StubURLProtocol.handler = { _ in
            StubURLProtocol.Response(status: 304, body: Data())
        }
        let url = URL(string: "http://unit.test/view/a/1.jpg")!
        let result = try await StubURLProtocol.api().imageFetch(
            url: url, validator: "\"img-v1\"")

        guard case .notModified = result else {
            return XCTFail("304 must map to .notModified")
        }
        let rec = StubURLProtocol.last(path: "view/a/1.jpg")
        XCTAssertEqual(rec?.request.value(forHTTPHeaderField: "If-None-Match"),
                       "\"img-v1\"")
        XCTAssertEqual(rec?.request.cachePolicy, .reloadIgnoringLocalCacheData,
                       "URLCache must not bypass the media pipeline cache")
    }

    func test200ReturnsDataAndResponseETag() async throws {
        let png = self.png
        StubURLProtocol.handler = { _ in
            StubURLProtocol.Response(
                status: 200, body: png, headers: ["ETag": "\"img-v2\""])
        }
        let url = URL(string: "http://unit.test/view/a/1.jpg")!
        let result = try await StubURLProtocol.api().imageFetch(
            url: url, validator: nil)

        guard case .data(let data, let etag) = result else {
            return XCTFail("200 must return bytes")
        }
        XCTAssertEqual(data, png)
        XCTAssertEqual(etag, "\"img-v2\"")
    }

    func testImageDataCompatibilityStillReturnsBytes() async throws {
        let png = self.png
        StubURLProtocol.handler = { _ in
            StubURLProtocol.Response(status: 200, body: png)
        }
        let data = try await StubURLProtocol.api().imageData(
            url: URL(string: "http://unit.test/image/a/1.jpg")!)
        XCTAssertEqual(data, png)
    }
}
