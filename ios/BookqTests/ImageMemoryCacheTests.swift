import BookqCore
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
        cache.insert(Self.decoded(width: 128, height: 192), for: cover, version: 0)
        // 1 MB pages, 20 of them — more than three times the page budget.
        for i in 0..<20 {
            let page = ImageRequest(url: try Self.url("view/a/\(i).png"),
                                    target: .fit(width: 512, height: 512))
            cache.insert(Self.decoded(width: 512, height: 512), for: page, version: 0)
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

    /// A page without its margins only ever serves the request for just
    /// that: the page list and the external display show all of it.
    func testACutPageIsNotServedAsTheWholeOne() throws {
        let cache = ImageMemoryCache(costLimit: 64 * 1024 * 1024)
        let url = try Self.url("view/a/1.png")
        let crop = PageCrop(x: 0.068, y: 0, width: 0.864, height: 1)
        let cut = ImageRequest(url: url, target: .exact(width: 400, height: 600, crop: crop))
        var picture = Self.decoded(width: 400, height: 600)
        picture.crop = crop
        cache.insert(picture, for: cut, version: 0)
        XCTAssertNotNil(cache.covering(cut))

        XCTAssertNil(cache.largest(for: url))
        XCTAssertNil(cache.covering(ImageRequest(url: url, target: .fit(width: 100, height: 150))))
        XCTAssertNil(cache.covering(ImageRequest(url: url, target: .original)))
        XCTAssertNil(cache.covering(ImageRequest(
            url: url, target: .exact(width: 400, height: 600, crop: .whole))))
        // Nor scaled on the screen.
        XCTAssertNil(cache.covering(ImageRequest(
            url: url, target: .exact(width: 200, height: 300, crop: crop))))
    }

    /// The same page can be in memory whole, in pieces, without its margins
    /// and on several papers at once. Each is found as itself, and only a
    /// whole page answers for anything else: for a smaller whole one.
    func testPiecesCutsAndPapersAreToldApart() throws {
        let url = try Self.url("view/a/1.png")
        let crops = [PageCrop.whole, PageCrop(x: 0.068, y: 0, width: 0.864, height: 1),
                     PageCrop(x: 0.068, y: 0.048, width: 0.864, height: 0.904)]
        var requests: [ImageRequest] = []
        for tone in [Tone.white, Tone(level: 7)] {
            var targets = [ImageRequest.Target.fit(width: 40, height: 60), .original]
            for crop in crops {
                targets.append(.exact(width: 40, height: 60, crop: crop))
                for (index, count) in [(0, 2), (1, 2), (1, 3)] {
                    targets.append(.piece(.init(index: index, count: count, crop: crop), width: 40))
                }
            }
            requests += targets.map { ImageRequest(url: url, target: $0, tone: tone) }
        }
        func picture(for request: ImageRequest) -> DecodedImage {
            var picture = Self.decoded(width: 40, height: 60)
            picture.crop = request.target.crop
            return picture
        }

        let all = ImageMemoryCache(costLimit: 64 * 1024 * 1024)
        let pictures = requests.map(picture)
        for (request, picture) in zip(requests, pictures) {
            all.insert(picture, for: request, version: 0)
        }
        for (request, picture) in zip(requests, pictures) {
            XCTAssertTrue(all.covering(request)?.image === picture.image, "\(request)")
        }

        func isWhole(_ request: ImageRequest) -> Bool {
            request.target.piece == nil && request.target.crop == .whole
        }
        for held in requests {
            let cache = ImageMemoryCache(costLimit: 64 * 1024 * 1024)
            cache.insert(picture(for: held), for: held, version: 0)
            for asked in requests where asked != held {
                XCTAssertEqual(cache.covering(asked) != nil,
                               asked.tone == held.tone && isWhole(asked) && isWhole(held),
                               "\(held.target) for \(asked.target)")
                // On the screen, any picture of the page but a piece will do
                // until the right one is there.
                XCTAssertEqual(cache.standIn(for: asked) != nil,
                               asked.tone == held.tone && held.target.piece == nil,
                               "\(held.target) while \(asked.target) is made")
            }
        }
    }

    /// What shows all of the frame stands in before what does not, however
    /// sharp that is.
    func testTheStandInThatShowsAllOfItGoesFirst() throws {
        let cache = ImageMemoryCache(costLimit: 64 * 1024 * 1024)
        let url = try Self.url("view/a/1.png")
        let sides = PageCrop(x: 0.068, y: 0, width: 0.864, height: 1)
        let cut = ImageRequest(url: url, target: .exact(width: 400, height: 600, crop: sides))
        var sharp = Self.decoded(width: 400, height: 600)
        sharp.crop = sides
        cache.insert(sharp, for: cut, version: 0)
        let whole = ImageRequest(url: url, target: .exact(width: 390, height: 585, crop: .whole))
        XCTAssertEqual(cache.standIn(for: whole)?.crop, sides)

        cache.insert(Self.decoded(width: 200, height: 300),
                     for: ImageRequest(url: url, target: .fit(width: 200, height: 300)), version: 0)
        XCTAssertEqual(cache.standIn(for: whole)?.crop, .whole)
        XCTAssertEqual(cache.standIn(for: ImageRequest(
            url: url, target: .exact(width: 300, height: 450, crop: sides)))?.crop, sides)
    }

    /// A white page must not flash on a dark screen: a bitmap stands in only
    /// for the paper it was made for.
    func testABitmapOfAnotherLevelDoesNotStandIn() throws {
        let cache = ImageMemoryCache(costLimit: 64 * 1024 * 1024)
        let page = try Self.url("view/a/1.png"), thumb = try Self.url("thumb/a/1.png?w=400")
        let night = Tone(level: 7)
        func request(_ url: URL, _ tone: Tone) -> ImageRequest {
            ImageRequest(url: url, target: .fit(width: 256, height: 256), tone: tone)
        }
        for url in [page, thumb] {
            cache.insert(Self.decoded(width: 256, height: 256), for: request(url, .white), version: 0)
        }
        XCTAssertNotNil(cache.covering(request(page, .white)))
        XCTAssertNotNil(cache.largest(for: page, on: .white))
        XCTAssertNotNil(cache.largestOtherRendition(ofPage: page, on: .white))
        XCTAssertNil(cache.covering(request(page, night)))
        XCTAssertNil(cache.largest(for: page, on: night))
        XCTAssertNil(cache.largestOtherRendition(ofPage: page, on: night))

        cache.insert(Self.decoded(width: 256, height: 256), for: request(page, night), version: 0)
        XCTAssertNotNil(cache.covering(request(page, night)))
        XCTAssertNotNil(cache.largest(for: page, on: night))
        // New bytes drop the page on every paper.
        cache.invalidate(page)
        XCTAssertNil(cache.covering(request(page, night)))
        XCTAssertNil(cache.covering(request(page, .white)))
    }

    /// Replaced bytes drop every decode of the URL, and a decode of the
    /// old bytes that finishes afterwards (its version taken before the
    /// replacement) is refused — it can never overwrite the newer result.
    func testDecodeOfReplacedBytesIsRefused() throws {
        let cache = ImageMemoryCache(costLimit: 64 * 1024 * 1024)
        let url = try Self.url("view/a/1.png")
        let big = ImageRequest(url: url, target: .fit(width: 400, height: 600))
        let small = ImageRequest(url: url, target: .fit(width: 100, height: 150))
        let before = cache.version(for: url)
        XCTAssertTrue(cache.insert(Self.decoded(width: 400, height: 600),
                                   for: big, version: before))
        XCTAssertNotNil(cache.covering(small), "a larger decode serves a smaller box")

        cache.invalidate(url)
        XCTAssertNil(cache.covering(big))
        XCTAssertNil(cache.covering(small))
        XCTAssertNil(cache.largest(for: url))

        // A decode of the old bytes, started before the invalidation.
        XCTAssertFalse(cache.insert(Self.decoded(width: 100, height: 150),
                                    for: small, version: before))
        XCTAssertNil(cache.covering(small))

        let after = cache.version(for: url)
        XCTAssertNotEqual(after, before)
        XCTAssertTrue(cache.insert(Self.decoded(width: 100, height: 150),
                                   for: small, version: after))
        XCTAssertNotNil(cache.covering(small))
    }

    /// Other URLs are untouched by an invalidation, and `removeAll` (memory
    /// warning, scope change) does not reset versions — an old decode
    /// still in flight stays refused.
    func testInvalidationIsPerURLAndSurvivesRemoveAll() throws {
        let cache = ImageMemoryCache(costLimit: 64 * 1024 * 1024)
        let replaced = try Self.url("thumb/a/1.png")
        let other = try Self.url("thumb/a/2.png")
        let box = ImageRequest.Target.fit(width: 64, height: 96)
        let before = cache.version(for: replaced)
        cache.insert(Self.decoded(width: 64, height: 96),
                     for: ImageRequest(url: other, target: box),
                     version: cache.version(for: other))
        cache.invalidate(replaced)
        XCTAssertNotNil(cache.covering(ImageRequest(url: other, target: box)))
        cache.removeAll()
        XCTAssertFalse(cache.insert(Self.decoded(width: 64, height: 96),
                                    for: ImageRequest(url: replaced, target: box),
                                    version: before))
    }

    /// The page-list thumbnail (`/thumb/` of a page) is a thumbnail too,
    /// and lookups by URL find each side's entries (any-size stand-in,
    /// smaller box served by a larger decode).
    func testLookupsReadTheirOwnSide() throws {
        let cache = ImageMemoryCache(costLimit: 64 * 1024 * 1024)
        let thumbURL = try Self.url("thumb/a/2.png?w=200")
        let pageURL = try Self.url("view/a/2.png")
        cache.insert(Self.decoded(width: 200, height: 300),
                     for: ImageRequest(url: thumbURL, target: .fit(width: 200, height: 300)),
                     version: 0)
        cache.insert(Self.decoded(width: 800, height: 1200),
                     for: ImageRequest(url: pageURL, target: .fit(width: 800, height: 1200)),
                     version: 0)
        XCTAssertEqual(cache.largest(for: thumbURL)?.pixelSize, CGSize(width: 200, height: 300))
        XCTAssertEqual(cache.largest(for: pageURL)?.pixelSize, CGSize(width: 800, height: 1200))
        XCTAssertNotNil(cache.covering(ImageRequest(url: pageURL,
                                                    target: .fit(width: 400, height: 600))))
        cache.removeAll()
        XCTAssertNil(cache.largest(for: thumbURL))
        XCTAssertNil(cache.largest(for: pageURL))
    }

    /// A page's other renditions: the largest thumbnail of the same page,
    /// never the URL itself, never another page; a thumbnail whose bytes
    /// were replaced stops counting, and `removeAll` forgets them all.
    func testLargestOtherRenditionOfAPage() throws {
        let cache = ImageMemoryCache(costLimit: 64 * 1024 * 1024)
        let pageURL = try Self.url("view/a/3.png")
        let small = try Self.url("thumb/a/3.png?w=200")
        let large = try Self.url("thumb/a/3.png?w=400")
        let neighbour = try Self.url("thumb/a/4.png?w=800")
        cache.insert(Self.decoded(width: 800, height: 1200),
                     for: ImageRequest(url: pageURL, target: .fit(width: 800, height: 1200)),
                     version: 0)
        XCTAssertNil(cache.largestOtherRendition(ofPage: pageURL), "the page is not its own stand-in")
        cache.insert(Self.decoded(width: 800, height: 1200),
                     for: ImageRequest(url: neighbour, target: .fit(width: 800, height: 1200)),
                     version: 0)
        XCTAssertNil(cache.largestOtherRendition(ofPage: pageURL), "another page stood in")
        cache.insert(Self.decoded(width: 100, height: 150),
                     for: ImageRequest(url: small, target: .fit(width: 100, height: 150)),
                     version: 0)
        cache.insert(Self.decoded(width: 200, height: 300),
                     for: ImageRequest(url: large, target: .fit(width: 200, height: 300)),
                     version: 0)
        XCTAssertEqual(cache.largestOtherRendition(ofPage: pageURL)?.pixelSize,
                       CGSize(width: 200, height: 300))
        // From a thumbnail, the page itself is the other rendition.
        XCTAssertEqual(cache.largestOtherRendition(ofPage: small)?.pixelSize,
                       CGSize(width: 800, height: 1200))

        cache.invalidate(large)
        XCTAssertEqual(cache.largestOtherRendition(ofPage: pageURL)?.pixelSize,
                       CGSize(width: 100, height: 150))
        cache.removeAll()
        XCTAssertNil(cache.largestOtherRendition(ofPage: pageURL))
    }
}
