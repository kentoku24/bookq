import UIKit
import XCTest
@testable import Bookq

/// ImageMemoryCache: the thumbnail and page budgets are separate.
final class ImageMemoryCacheTests: XCTestCase {
    private static func decoded(width: Int, height: Int) -> DecodedImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let size = CGSize(width: width, height: height)
        let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            UIColor.systemOrange.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
        return DecodedImage(image: image, sourcePixelSize: size)
    }

    private static func url(_ path: String) throws -> URL {
        try XCTUnwrap(URL(string: "https://x.example/" + path))
    }

    /// Pages far beyond the page budget never push a cover out: a cover
    /// lives in its own cache, which these inserts do not touch.
    func testPagesDoNotEvictThumbnails() throws {
        // 8 MB in all: 2 MB for thumbnails, 6 MB for pages.
        let cache = ImageMemoryCache(costLimit: 8 * 1024 * 1024)
        let cover = ImageRequest(url: try Self.url("thumb/a/1.png?w=400"),
                                 target: .fit(width: 128, height: 192))
        cache.insert(Self.decoded(width: 128, height: 192), for: cover)
        // 1 MB pages, 20 of them — more than three times the page budget.
        for i in 0..<20 {
            let page = ImageRequest(url: try Self.url("view/a/\(i).png"),
                                    target: .fit(width: 512, height: 512))
            cache.insert(Self.decoded(width: 512, height: 512), for: page)
        }
        XCTAssertNotNil(cache.covering(cover), "a page evicted a cover")
        // The page side did evict — its budget holds at most six of them.
        var kept = 0
        for i in 0..<20 {
            let page = ImageRequest(url: try Self.url("view/a/\(i).png"),
                                    target: .fit(width: 512, height: 512))
            if cache.covering(page) != nil { kept += 1 }
        }
        XCTAssertGreaterThan(kept, 0)
        XCTAssertLessThanOrEqual(kept, 6)
    }

    /// The page-list thumbnail (`/thumb/` of a page) is a thumbnail too,
    /// and lookups by URL find each side's entries (any-size stand-in,
    /// smaller box served by a larger decode).
    func testLookupsReadTheirOwnSide() throws {
        let cache = ImageMemoryCache(costLimit: 64 * 1024 * 1024)
        let thumbURL = try Self.url("thumb/a/2.png?w=200")
        let pageURL = try Self.url("view/a/2.png")
        cache.insert(Self.decoded(width: 200, height: 300),
                     for: ImageRequest(url: thumbURL, target: .fit(width: 200, height: 300)))
        cache.insert(Self.decoded(width: 800, height: 1200),
                     for: ImageRequest(url: pageURL, target: .fit(width: 800, height: 1200)))
        XCTAssertEqual(cache.largest(for: thumbURL)?.pixelSize, CGSize(width: 200, height: 300))
        XCTAssertEqual(cache.largest(for: pageURL)?.pixelSize, CGSize(width: 800, height: 1200))
        XCTAssertNotNil(cache.covering(ImageRequest(url: pageURL,
                                                    target: .fit(width: 400, height: 600))))
        cache.removeAll()
        XCTAssertNil(cache.largest(for: thumbURL))
        XCTAssertNil(cache.largest(for: pageURL))
    }
}
