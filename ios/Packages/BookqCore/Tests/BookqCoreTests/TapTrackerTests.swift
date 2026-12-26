import XCTest
@testable import BookqCore

/// Pins which touches the reader counts as taps (`TapTracker`): every finger
/// on its own, in the order the fingers lift.
final class TapTrackerTests: XCTestCase {
    private let a = CGPoint(x: 40, y: 300)
    private let b = CGPoint(x: 60, y: 500)

    /// Two thumbs drumming: the second lands before the first lifts.
    func testOverlappingFingersCountInTheOrderTheyLift() {
        var taps = TapTracker<String>()
        taps.began("A", at: a, time: 0)
        taps.began("B", at: b, time: 0.05)
        XCTAssertEqual(taps.ended("A", at: a, time: 0.08, zoomed: false), a)
        XCTAssertEqual(taps.ended("B", at: b, time: 0.13, zoomed: false), b)
        XCTAssertEqual(taps.candidates, [], "each finger counts once")

        // The later finger may leave first.
        taps.began("A", at: a, time: 1)
        taps.began("B", at: b, time: 1.05)
        XCTAssertEqual(taps.ended("B", at: b, time: 1.08, zoomed: false), b)
        XCTAssertEqual(taps.candidates, ["A"])
        XCTAssertEqual(taps.ended("A", at: a, time: 1.13, zoomed: false), a)
        XCTAssertNil(taps.ended("A", at: a, time: 1.14, zoomed: false), "it has already lifted")
    }

    func testLongMovedAndCancelledTouchesAreNotTaps() {
        /// One finger down at `a` for `seconds`, lifted `slide` points away.
        func isTap(seconds: TimeInterval = 0.1, slide: CGFloat = 0, zoomed: Bool = false) -> Bool {
            var taps = TapTracker<String>()
            taps.began("A", at: a, time: 0)
            return taps.ended("A", at: CGPoint(x: a.x, y: a.y + slide), time: seconds,
                              zoomed: zoomed) != nil
        }
        XCTAssertTrue(isTap(seconds: 0.59))
        XCTAssertFalse(isTap(seconds: 0.60))
        XCTAssertTrue(isTap(slide: 20))
        XCTAssertFalse(isTap(slide: 20.5))
        XCTAssertTrue(isTap(slide: 12, zoomed: true))
        XCTAssertFalse(isTap(slide: 12.5, zoomed: true))

        var taps = TapTracker<String>()
        // Slid too far, then came back to where it landed.
        taps.began("A", at: a, time: 0)
        taps.moved("A", to: CGPoint(x: a.x + 12, y: a.y + 16), zoomed: false)
        XCTAssertEqual(taps.candidates, ["A"], "20 pt away")
        taps.moved("A", to: CGPoint(x: a.x + 13, y: a.y + 16), zoomed: false)
        XCTAssertNil(taps.ended("A", at: a, time: 0.1, zoomed: false))

        taps.began("A", at: a, time: 1)
        taps.cancelled("A")
        XCTAssertNil(taps.ended("A", at: a, time: 1.1, zoomed: false))

        // A pinch takes both of its fingers, and no finger after them.
        taps.began("A", at: a, time: 2)
        taps.began("B", at: b, time: 2.02)
        taps.pinchBegan()
        XCTAssertNil(taps.ended("A", at: a, time: 2.1, zoomed: false))
        XCTAssertNil(taps.ended("B", at: b, time: 2.1, zoomed: false))
        taps.began("C", at: b, time: 2.2)
        XCTAssertEqual(taps.ended("C", at: b, time: 2.3, zoomed: false), b)
    }
}
