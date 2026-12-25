import XCTest
@testable import BookqCore

/// Which failures are the page's own, and how often such a page may be
/// asked for.
final class PageFailureTests: XCTestCase {
    func testOnlyAnswersThatCannotChangeAreUnreadable() {
        let unreadable: [PageFailure.Cause] =
            [.undecodable] + [404, 410, 415, 501].map { .status($0) }
        for cause in unreadable {
            XCTAssertEqual(PageFailure(cause), .unreadable, "\(cause)")
        }
        let temporary: [PageFailure.Cause] =
            [.noAnswer] + [401, 403, 408, 429, 500, 502, 503, 504].map { .status($0) }
        for cause in temporary {
            XCTAssertEqual(PageFailure(cause), .temporary, "\(cause)")
        }
        XCTAssertEqual(PageFailure.unreadable.text, "このページは開けません")
        XCTAssertEqual(PageFailure.temporary.text, "このページは読み込めませんでした")
    }

    func testLedgerStopsAfterTwoAsks() {
        let page = "http://h/view/S/v1/p01.jpg"
        var ledger = PageFailureLedger()
        var ask: UInt64 = 0
        func fail(_ cause: PageFailure.Cause, _ page: String) {
            ask += 1
            ledger.record(cause, for: page, ask: ask)
        }

        XCTAssertNil(ledger.refusal(for: page))
        XCTAssertFalse(ledger.hasFailed(page))
        fail(.status(404), page)
        XCTAssertTrue(ledger.hasFailed(page))
        XCTAssertNil(ledger.refusal(for: page), "one answer may have been a fluke")
        ledger.record(.status(404), for: page, ask: ask)
        XCTAssertNil(ledger.refusal(for: page), "the same request, reported twice")
        fail(.undecodable, page)
        XCTAssertEqual(ledger.refusal(for: page), .undecodable, "the last answer stands")

        // 再読み込み: one request, not two.
        ledger.allowOneMore(for: page)
        XCTAssertNil(ledger.refusal(for: page))
        fail(.status(404), page)
        XCTAssertEqual(ledger.refusal(for: page), .status(404))

        // The book is opened again: two, as at first. Another book's pages
        // stay as they are.
        let other = "http://h/view/S/v10/p01.jpg"
        fail(.status(404), other)
        fail(.status(404), other)
        ledger.startOver(prefix: "http://h/view/S/v1/")
        fail(.status(404), page)
        XCTAssertNil(ledger.refusal(for: page))
        fail(.status(404), page)
        XCTAssertNotNil(ledger.refusal(for: page))
        XCTAssertNotNil(ledger.refusal(for: other))

        // It loaded after all: the count is back at nothing.
        ledger.recordSuccess(for: page)
        XCTAssertFalse(ledger.hasFailed(page))
        fail(.status(404), page)
        XCTAssertNil(ledger.refusal(for: page))

        let flaky = "http://h/view/S/v1/p02.jpg"
        for _ in 0..<3 { fail(.noAnswer, flaky) }
        fail(.status(503), flaky)
        XCTAssertNil(ledger.refusal(for: flaky), "temporary failures are not counted")
    }
}
