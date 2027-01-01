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

    // MARK: - ImagePageKey

    private func page(_ string: String) -> ImagePageKey? {
        URL(string: string).flatMap { ImagePageKey(url: $0) }
    }

    /// The reader page, the original and every thumbnail width of the same
    /// path are one page; the query does not count.
    func testRenditionsOfOnePageShareTheKey() throws {
        let view = try XCTUnwrap(page("https://h.example/view/Series/vol1/p01.png"))
        XCTAssertEqual(page("https://h.example/image/Series/vol1/p01.png"), view)
        XCTAssertEqual(page("https://h.example/thumb/Series/vol1/p01.png?w=400"), view)
        XCTAssertEqual(page("https://h.example/thumb/Series/vol1/p01.png?w=200"), view)
        XCTAssertEqual(page("https://h.example/view/Series/vol1/p01.png?w=1600"), view)
        XCTAssertEqual(page("HTTPS://H.EXAMPLE/view/Series/vol1/p01.png"), view)
    }

    func testOtherPagesAndServersDiffer() {
        let view = page("https://h.example/view/Series/vol1/p01.png")
        XCTAssertNotEqual(page("https://h.example/view/Series/vol1/p02.png"), view)
        XCTAssertNotEqual(page("https://h.example/view/Series/vol2/p01.png"), view)
        XCTAssertNotEqual(page("https://other.example/view/Series/vol1/p01.png"), view)
        XCTAssertNotEqual(page("https://h.example:8443/view/Series/vol1/p01.png"), view)
        XCTAssertNotEqual(page("http://h.example/view/Series/vol1/p01.png"), view)
        XCTAssertNotEqual(page("https://h.example/view/Series/vol1p01.png"), view)
    }

    /// Bytes, not characters: the composed and decomposed spellings of a
    /// name are different files on the server, so different pages. How a
    /// byte is escaped does not matter.
    func testThePathIsComparedAsBytes() throws {
        let nfc = "\u{30AC}.png"           // ガ
        let nfd = "\u{30AB}\u{3099}.png"   // カ + combining dakuten
        let composed = try XCTUnwrap(page("https://h.example/view/" + ImageURL.encodePath(nfc)))
        let decomposed = try XCTUnwrap(page("https://h.example/thumb/"
                                            + ImageURL.encodePath(nfd) + "?w=400"))
        XCTAssertNotEqual(composed, decomposed)
        XCTAssertEqual(page("https://h.example/thumb/" + ImageURL.encodePath(nfc) + "?w=400"),
                       composed)
        XCTAssertEqual(page("https://h.example/view/%e3%82%ac.png"), composed)
        XCTAssertEqual(page("https://h.example/view/a%2Db.png"), page("https://h.example/view/a-b.png"))
    }

    /// The first image segment is the route: a prefix before it belongs to
    /// the server, a `thumb` folder after it to the page path.
    func testRouteIsTheFirstImageSegment() throws {
        let mounted = try XCTUnwrap(page("https://h.example/bookq/view/a/1.png"))
        XCTAssertEqual(page("https://h.example/bookq/thumb/a/1.png?w=200"), mounted)
        XCTAssertNotEqual(page("https://h.example/view/a/1.png"), mounted)
        XCTAssertEqual(page("https://h.example/view/thumb/1.png"),
                       page("https://h.example/thumb/thumb/1.png?w=400"))
        XCTAssertNotEqual(page("https://h.example/view/thumb/1.png"),
                          page("https://h.example/view/1.png"))
    }

    /// A sprite sheet shows several pages; unknown routes and empty page
    /// paths show none.
    func testURLsThatAreNotOnePageHaveNoKey() {
        XCTAssertNil(page("https://h.example/api/v1/thumb-sprite?folder=a&w=400"))
        XCTAssertNil(page("https://h.example/static/icon.png"))
        XCTAssertNil(page("https://h.example/view/"))
        XCTAssertNil(page("https://h.example/thumb"))
        XCTAssertNil(page("https://h.example/thumbnails/a.png"))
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

    // MARK: - ImageRevalidationPolicy

    func testFreshBytesAreNotRechecked() {
        let policy = ImageRevalidationPolicy()
        XCTAssertFalse(policy.needsRevalidation(
            etag: "\"e1\"", validatedAt: t0, now: t0.addingTimeInterval(day - 1)))
    }

    func testBytesOlderThanTheIntervalAreRechecked() {
        let policy = ImageRevalidationPolicy()
        XCTAssertTrue(policy.needsRevalidation(
            etag: "\"e1\"", validatedAt: t0, now: t0.addingTimeInterval(day)))
        XCTAssertTrue(policy.needsRevalidation(
            etag: "\"e1\"", validatedAt: t0, now: t0.addingTimeInterval(3 * day)))
    }

    /// Nothing to send without an ETag: such bytes are never re-checked,
    /// however old.
    func testNoETagMeansNoRecheck() {
        let policy = ImageRevalidationPolicy()
        XCTAssertFalse(policy.needsRevalidation(
            etag: nil, validatedAt: t0, now: t0.addingTimeInterval(30 * day)))
        XCTAssertFalse(policy.needsRevalidation(
            etag: "", validatedAt: nil, now: t0))
    }

    func testMissingStampIsDueAtOnce() {
        XCTAssertTrue(ImageRevalidationPolicy().needsRevalidation(
            etag: "\"e1\"", validatedAt: nil, now: t0))
    }

    /// A stamp from the future (the clock moved back) is re-checked now;
    /// ordinary jitter within the slack is not.
    func testFutureStampIsRechecked() {
        let policy = ImageRevalidationPolicy(interval: day, futureSlack: 300)
        XCTAssertFalse(policy.needsRevalidation(
            etag: "\"e1\"", validatedAt: t0.addingTimeInterval(60), now: t0))
        XCTAssertTrue(policy.needsRevalidation(
            etag: "\"e1\"", validatedAt: t0.addingTimeInterval(2 * day), now: t0))
    }

    /// The user asked what is new: only what was confirmed since then counts.
    func testBytesConfirmedBeforeTheUserAskedAreRechecked() {
        let policy = ImageRevalidationPolicy()
        let asked = t0.addingTimeInterval(60)
        func isDue(_ etag: String?, confirmed: TimeInterval) -> Bool {
            policy.needsRevalidation(etag: etag, validatedAt: t0.addingTimeInterval(confirmed),
                                     now: t0.addingTimeInterval(120), askedAt: asked)
        }
        XCTAssertTrue(isDue("\"e1\"", confirmed: 59))
        XCTAssertFalse(isDue("\"e1\"", confirmed: 61))
        XCTAssertFalse(isDue(nil, confirmed: 59), "nothing to send")
    }

    // MARK: - RevalidationFailure

    func testStatusClassification() {
        XCTAssertEqual(RevalidationFailure.classify(status: 404), .answered)
        XCTAssertEqual(RevalidationFailure.classify(status: 410), .answered)
        XCTAssertEqual(RevalidationFailure.classify(status: 400), .answered)
        // A volume whose files have other names now: this one has no picture,
        // the next one may.
        XCTAssertEqual(RevalidationFailure.classify(status: 501), .answered)
        for status in [401, 403, 408, 429, 500, 502, 503, 504] {
            XCTAssertEqual(RevalidationFailure.classify(status: status), .unreachable,
                           "status \(status)")
        }
    }

    // MARK: - RevalidationBackoff

    func testBackoffStartsOpen() {
        XCTAssertTrue(RevalidationBackoff().allows(at: t0))
    }

    /// Each failure doubles the pause, up to the cap.
    func testBackoffDoublesUpToTheCap() {
        var backoff = RevalidationBackoff(base: 30, cap: 120)
        backoff.recordFailure(at: t0)
        XCTAssertFalse(backoff.allows(at: t0.addingTimeInterval(29)))
        XCTAssertTrue(backoff.allows(at: t0.addingTimeInterval(30)))
        backoff.recordFailure(at: t0)
        XCTAssertFalse(backoff.allows(at: t0.addingTimeInterval(59)))
        XCTAssertTrue(backoff.allows(at: t0.addingTimeInterval(60)))
        backoff.recordFailure(at: t0)
        backoff.recordFailure(at: t0)
        backoff.recordFailure(at: t0)
        XCTAssertEqual(backoff.failures, 5)
        XCTAssertEqual(backoff.pausedUntil, t0.addingTimeInterval(120))
    }

    func testSuccessLiftsThePause() {
        var backoff = RevalidationBackoff(base: 30, cap: 120)
        backoff.recordFailure(at: t0)
        backoff.recordFailure(at: t0)
        backoff.recordSuccess()
        XCTAssertTrue(backoff.allows(at: t0))
        XCTAssertEqual(backoff.failures, 0)
        // The next failure starts from the base again.
        backoff.recordFailure(at: t0)
        XCTAssertEqual(backoff.pausedUntil, t0.addingTimeInterval(30))
    }

    /// A pause that reaches further ahead than the cap can only mean the
    /// clock moved back; it must not silence revalidation for days.
    func testClockMovedBackDoesNotStrandThePause() {
        var backoff = RevalidationBackoff(base: 30, cap: 120)
        backoff.recordFailure(at: t0)
        XCTAssertTrue(backoff.allows(at: t0.addingTimeInterval(-day)))
    }

    /// Hundreds of failures do not overflow the exponent.
    func testManyFailuresStayAtTheCap() {
        var backoff = RevalidationBackoff(base: 30, cap: 900)
        for _ in 0..<500 { backoff.recordFailure(at: t0) }
        XCTAssertEqual(backoff.pausedUntil, t0.addingTimeInterval(900))
    }
}
