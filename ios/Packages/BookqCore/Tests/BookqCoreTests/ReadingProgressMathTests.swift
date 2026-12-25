import XCTest
@testable import BookqCore

final class ReadingProgressMathTests: XCTestCase {
    /// The review case: 3 pages, stopped on page 2 in single-page mode —
    /// one page is left, so it is not finished.
    func testOnePageLeftIsNotFinished() {
        XCTAssertFalse(ReadingProgressMath.isFinished(page: 1, total: 3, lastVisible: nil))
        XCTAssertFalse(ReadingProgressMath.isFinished(page: 1, total: 3, lastVisible: 1))
    }

    func testLastPageIsFinished() {
        XCTAssertTrue(ReadingProgressMath.isFinished(page: 2, total: 3, lastVisible: nil))
        XCTAssertTrue(ReadingProgressMath.isFinished(page: 2, total: 3, lastVisible: 2))
    }

    /// Spread mode saves the final spread's first page; the recorded last
    /// visible page says the end was on screen.
    func testFinalSpreadIsFinishedThroughLastVisible() {
        XCTAssertTrue(ReadingProgressMath.isFinished(page: 8, total: 10, lastVisible: 9))
        XCTAssertFalse(ReadingProgressMath.isFinished(page: 8, total: 10, lastVisible: nil))
    }

    /// A stale `lastVisible` behind the saved page never hides progress.
    func testSavedPageWinsOverSmallerLastVisible() {
        XCTAssertTrue(ReadingProgressMath.isFinished(page: 9, total: 10, lastVisible: 3))
        XCTAssertEqual(ReadingProgressMath.furthestPage(page: 9, total: 10, lastVisible: 3), 9)
    }

    func testEmptyWorkIsNeverFinished() {
        XCTAssertFalse(ReadingProgressMath.isFinished(page: 0, total: 0, lastVisible: nil))
        XCTAssertEqual(ReadingProgressMath.fraction(page: 0, total: 0, lastVisible: nil), 0)
    }

    func testFractionCountsTheFurthestPageSeen() {
        XCTAssertEqual(ReadingProgressMath.fraction(page: 0, total: 4, lastVisible: nil), 0.25)
        XCTAssertEqual(ReadingProgressMath.fraction(page: 2, total: 4, lastVisible: 3), 1)
        // Out-of-range values clamp instead of overshooting the bar.
        XCTAssertEqual(ReadingProgressMath.fraction(page: 7, total: 4, lastVisible: 12), 1)
        XCTAssertEqual(ReadingProgressMath.furthestPage(page: -3, total: 4, lastVisible: nil), 0)
    }

    func testANewRecordIsLaterThanTheLast() {
        XCTAssertEqual(ReadingProgressMath.nextTimestamp(after: nil, now: 1000), 1000)
        XCTAssertEqual(ReadingProgressMath.nextTimestamp(after: 999, now: 1000), 1000)
        XCTAssertEqual(ReadingProgressMath.nextTimestamp(after: 1000, now: 1000), 1001)
        XCTAssertEqual(ReadingProgressMath.nextTimestamp(after: 300_999, now: 1000), 301_000)
        XCTAssertEqual(ReadingProgressMath.nextTimestamp(after: 301_000, now: 1000), 1000,
                       "the server would refuse it")
    }
}
