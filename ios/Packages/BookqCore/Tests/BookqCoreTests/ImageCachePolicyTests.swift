import XCTest
@testable import BookqCore

final class ImageCachePolicyTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private let day: TimeInterval = 24 * 60 * 60

    // MARK: - ImageCacheClass

    func testThumbRoutesAreThumbnails() {
        XCTAssertEqual(ImageCacheClass.of(path: "/thumb/a/b/1.png"), .thumbnail)
        XCTAssertEqual(ImageCacheClass.of(path: "/api/v1/thumb-sprite"), .thumbnail)
    }

    func testPageRoutesArePages() {
        XCTAssertEqual(ImageCacheClass.of(path: "/view/a/1.png"), .page)
        XCTAssertEqual(ImageCacheClass.of(path: "/image/a/1.png"), .page)
    }

    /// The route is the first image segment: a folder named after another
    /// route further down the path does not change the class.
    func testFirstRouteSegmentDecides() {
        XCTAssertEqual(ImageCacheClass.of(path: "/view/thumb/1.png"), .page)
        XCTAssertEqual(ImageCacheClass.of(path: "/image/thumb-sprite/1.png"), .page)
        XCTAssertEqual(ImageCacheClass.of(path: "/thumb/view/1.png"), .thumbnail)
    }

    /// A server mounted under a path prefix still classifies; anything
    /// unrecognised counts as a page (the larger budget).
    func testPrefixAndUnknownPaths() {
        XCTAssertEqual(ImageCacheClass.of(path: "/bookq/thumb/a.png"), .thumbnail)
        XCTAssertEqual(ImageCacheClass.of(path: "/bookq/view/a.png"), .page)
        XCTAssertEqual(ImageCacheClass.of(path: "/static/icon.png"), .page)
        XCTAssertEqual(ImageCacheClass.of(path: ""), .page)
        // Only a whole segment counts.
        XCTAssertEqual(ImageCacheClass.of(path: "/thumbnails/a.png"), .page)
    }

    // MARK: - ImageMemoryBudget

    func testBudgetGivesThumbnailsAQuarter() {
        let split = ImageMemoryBudget.split(total: 384 * 1024 * 1024)
        XCTAssertEqual(split.thumbnails, 96 * 1024 * 1024)
        XCTAssertEqual(split.pages, 288 * 1024 * 1024)
    }

    func testBudgetNeverHandsOutZero() {
        for total in [-5, 0, 1, 2, 3] {
            let split = ImageMemoryBudget.split(total: total)
            XCTAssertGreaterThanOrEqual(split.thumbnails, 1, "total \(total)")
            XCTAssertGreaterThanOrEqual(split.pages, 1, "total \(total)")
        }
    }
}
