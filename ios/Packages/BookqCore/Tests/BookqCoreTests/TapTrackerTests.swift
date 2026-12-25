import XCTest
@testable import BookqCore

final class TapTrackerTests: XCTestCase {
    private let a = CGPoint(x: 40, y: 100)
    private let b = CGPoint(x: 40, y: 220)

    /// Two fingers overlap: each counts, in the order the fingers lift.
    func testOverlappingFingersCountInTheOrderTheyLift() {
        var tracker = TapTracker()
        tracker.touchBegan("A", at: a, time: 0.00)
        tracker.touchBegan("B", at: b, time: 0.05)
        let first = tracker.touchEnded("A", time: 0.08)
        let second = tracker.touchEnded("B", time: 0.13)
        XCTAssertEqual([first, second].compactMap { $0 }, [
            TapTracker.Tap(id: "A", location: a),
            TapTracker.Tap(id: "B", location: b),
        ])

        var reversed = TapTracker()
        reversed.touchBegan("A", at: a, time: 0.00)
        reversed.touchBegan("B", at: b, time: 0.05)
        let firstB = reversed.touchEnded("B", time: 0.08)
        let secondA = reversed.touchEnded("A", time: 0.13)
        XCTAssertEqual([firstB, secondA].compactMap { $0 }, [
            TapTracker.Tap(id: "B", location: b),
            TapTracker.Tap(id: "A", location: a),
        ])
    }

    /// Held too long, moved too far (at 1× or zoomed), cancelled, or down
    /// when a pinch began: none of those count as a tap.
    func testLongMovedAndCancelledTouchesAreNotTaps() {
        func held(_ seconds: TimeInterval) -> Bool {
            var tracker = TapTracker()
            tracker.touchBegan("f", at: .zero, time: 0)
            return tracker.touchEnded("f", time: seconds) != nil
        }
        XCTAssertTrue(held(0.59))
        XCTAssertFalse(held(0.60))

        func moved(_ distance: CGFloat, zoomed: Bool = false) -> Bool {
            var tracker = TapTracker(zoomed: zoomed)
            tracker.touchBegan("f", at: .zero, time: 0)
            tracker.touchMoved("f", to: CGPoint(x: distance, y: 0))
            return tracker.touchEnded("f", time: 0.1) != nil
        }
        XCTAssertTrue(moved(20))
        XCTAssertFalse(moved(20.5))
        XCTAssertTrue(moved(12, zoomed: true))
        XCTAssertFalse(moved(12.5, zoomed: true))

        var cancelled = TapTracker()
        cancelled.touchBegan("f", at: .zero, time: 0)
        cancelled.touchCancelled("f")
        XCTAssertNil(cancelled.touchEnded("f", time: 0.1))

        var pinch = TapTracker()
        pinch.touchBegan("A", at: a, time: 0.00)
        pinch.touchBegan("B", at: b, time: 0.05)
        pinch.pinchBegan()
        XCTAssertNil(pinch.touchEnded("A", time: 0.10))
        XCTAssertNil(pinch.touchEnded("B", time: 0.12))
        let c = CGPoint(x: 80, y: 160)
        pinch.touchBegan("C", at: c, time: 0.20)
        XCTAssertEqual(pinch.touchEnded("C", time: 0.30),
                       TapTracker.Tap(id: "C", location: c))
    }
}
