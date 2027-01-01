import XCTest
@testable import Bookq

/// The end card comes up under the thumb that is turning pages: the taps
/// already on their way must not press its buttons.
final class TapBurstGuardTests: XCTestCase {
    private let shown = ContinuousClock.now

    private func after(_ ms: Int) -> ContinuousClock.Instant { shown + .milliseconds(ms) }

    func testTapsOfTheRunningBurstAreNotForThePanel() {
        var taps = TapBurstGuard()
        taps.began(at: shown)
        XCTAssertFalse(taps.accepts(at: after(150)))
        // Each one keeps the burst going, however long it lasts.
        XCTAssertFalse(taps.accepts(at: after(400)))
        XCTAssertFalse(taps.accepts(at: after(700)))
    }

    func testATapAfterAPauseIsForThePanel() {
        var taps = TapBurstGuard()
        taps.began(at: shown)
        XCTAssertTrue(taps.accepts(at: after(600)))

        var late = TapBurstGuard()
        late.began(at: shown)
        XCTAssertFalse(late.accepts(at: after(200)))
        XCTAssertTrue(late.accepts(at: after(800)))
        XCTAssertTrue(late.accepts(at: after(900)), "a second press right after is one too")
    }
}
