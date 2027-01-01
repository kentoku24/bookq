import XCTest
@testable import BookqCore

/// Pins the web commit rule a released pager swipe settles by:
/// `PageTurnMath.projectedDistance` (the coast a release velocity
/// predicts) and `PagerStrip.releaseSpread` (the spread it lands on, in
/// both reading directions).
final class PagerReleaseTests: XCTestCase {

    // MARK: - PageTurnMath.projectedDistance

    func testProjectedDistanceIsUIScrollViewsCoast() {
        // v/1000 × r / (1 − r) at the normal rate 0.998: ≈ 0.5 s of speed.
        XCTAssertEqual(PageTurnMath.projectedDistance(velocity: 1_000), 499, accuracy: 1e-6)
        XCTAssertEqual(PageTurnMath.projectedDistance(velocity: -400), -199.6, accuracy: 1e-6)
        XCTAssertEqual(PageTurnMath.projectedDistance(velocity: 0), 0)
        // The pager's own .fast rate coasts a fifth as far.
        XCTAssertEqual(PageTurnMath.projectedDistance(velocity: 1_000, decelerationRate: 0.99),
                       99, accuracy: 1e-6)
    }

    func testProjectedDistanceRejectsGarbage() {
        XCTAssertEqual(PageTurnMath.projectedDistance(velocity: .nan), 0)
        XCTAssertEqual(PageTurnMath.projectedDistance(velocity: .infinity), 0)
        XCTAssertEqual(PageTurnMath.projectedDistance(velocity: 500, decelerationRate: 1), 0)
        XCTAssertEqual(PageTurnMath.projectedDistance(velocity: 500, decelerationRate: 0), 0)
        XCTAssertEqual(PageTurnMath.projectedDistance(velocity: 500, decelerationRate: 1.5), 0)
    }

    // MARK: - PagerStrip.releaseSpread

    /// 10 spreads, 400 pt slots: 10% of a slot is 40 pt, half is 200 pt.
    private let rtl = PagerStrip(count: 10, pitch: 400, direction: .rightToLeft)
    private let ltr = PagerStrip(count: 10, pitch: 400, direction: .leftToRight)

    /// Release of a drag that started settled on `spread` and moved the
    /// strip `forward` points towards higher spreads, leaving at
    /// `forwardSpeed` pt/s in that direction.
    private func release(_ strip: PagerStrip, from spread: Int, forward: CGFloat,
                         forwardSpeed: CGFloat = 0) -> Int? {
        let sign: CGFloat = strip.direction == .rightToLeft ? -1 : 1
        let start = strip.offsetX(of: spread)
        return strip.releaseSpread(startOffsetX: start, offsetX: start + sign * forward,
                                   velocityX: sign * forwardSpeed)
    }

    func testShortDeliberateDragTurns() {
        for strip in [rtl, ltr] {
            // 50 pt is short of UIKit's half-slot paging but past 10%.
            XCTAssertEqual(release(strip, from: 4, forward: 50), 5, "\(strip.direction)")
            XCTAssertEqual(release(strip, from: 4, forward: -50), 3, "\(strip.direction)")
            // (The exact 40 pt boundary is commitDirection's own test; here
            // offset ÷ pitch rounding would make it a coin toss.)
            XCTAssertEqual(release(strip, from: 4, forward: 41), 5, "\(strip.direction)")
        }
    }

    func testTooShortSlowDragLeavesPagingToTheScrollView() {
        for strip in [rtl, ltr] {
            XCTAssertNil(release(strip, from: 4, forward: 39), "\(strip.direction)")
            XCTAssertNil(release(strip, from: 4, forward: -30), "\(strip.direction)")
            XCTAssertNil(release(strip, from: 4, forward: 0), "\(strip.direction)")
        }
    }

    func testFlickTurnsOnItsProjectedEnd() {
        for strip in [rtl, ltr] {
            // 10 pt + 500 pt/s × 0.499 s ≈ 260 pt ≥ half a slot.
            XCTAssertEqual(release(strip, from: 4, forward: 10, forwardSpeed: 500), 5,
                           "\(strip.direction)")
            XCTAssertEqual(release(strip, from: 4, forward: -10, forwardSpeed: -500), 3,
                           "\(strip.direction)")
            // 10 pt + 300 pt/s ≈ 160 pt: neither rule fires.
            XCTAssertNil(release(strip, from: 4, forward: 10, forwardSpeed: 300),
                         "\(strip.direction)")
            // A flick that has not moved the strip yet still turns.
            XCTAssertEqual(release(strip, from: 4, forward: 0, forwardSpeed: 1_000), 5,
                           "\(strip.direction)")
        }
    }

    func testFlickBackAgainstAShortDragReturnsToTheStart() {
        // 50 pt forward, then thrown back hard: the projected end points
        // back past half a slot, so the release returns to spread 4 — not
        // on to 3.
        for strip in [rtl, ltr] {
            XCTAssertEqual(release(strip, from: 4, forward: 50, forwardSpeed: -1_000), 4,
                           "\(strip.direction)")
            XCTAssertEqual(release(strip, from: 4, forward: -50, forwardSpeed: 1_000), 4,
                           "\(strip.direction)")
        }
    }

    func testLongDragSettlesPastTheReleasedPosition() {
        for strip in [rtl, ltr] {
            // 1.6 slots along: on to the next spread past the finger.
            XCTAssertEqual(release(strip, from: 4, forward: 640), 6, "\(strip.direction)")
            XCTAssertEqual(release(strip, from: 4, forward: -640), 2, "\(strip.direction)")
            // Exactly one slot along: stays on the spread it shows.
            XCTAssertEqual(release(strip, from: 4, forward: 400), 5, "\(strip.direction)")
            XCTAssertEqual(release(strip, from: 4, forward: 400.0001), 5, "\(strip.direction)")
        }
    }

    func testReleaseClampsIntoTheBook() {
        for strip in [rtl, ltr] {
            XCTAssertEqual(release(strip, from: 9, forward: 60), 9, "\(strip.direction)")
            XCTAssertEqual(release(strip, from: 9, forward: 0, forwardSpeed: 2_000), 9,
                           "\(strip.direction)")
            XCTAssertEqual(release(strip, from: 0, forward: -60), 0, "\(strip.direction)")
        }
    }

    func testAForwardReleaseOnTheLastSpreadLeavesTheBook() {
        func leaves(_ strip: PagerStrip, from spread: Int, forward: CGFloat,
                    forwardSpeed: CGFloat = 0) -> Bool {
            let sign: CGFloat = strip.direction == .rightToLeft ? -1 : 1
            let start = strip.offsetX(of: spread)
            return strip.releaseLeavesBook(startOffsetX: start, offsetX: start + sign * forward,
                                           velocityX: sign * forwardSpeed)
        }
        for strip in [rtl, ltr] {
            let name = "\(strip.direction)"
            XCTAssertTrue(leaves(strip, from: 9, forward: 41), name)
            XCTAssertTrue(leaves(strip, from: 9, forward: 10, forwardSpeed: 500), name)
            XCTAssertFalse(leaves(strip, from: 9, forward: 39), name)
            XCTAssertFalse(leaves(strip, from: 9, forward: -100), name)
            XCTAssertFalse(leaves(strip, from: 8, forward: 41), name)
            XCTAssertFalse(leaves(strip, from: 9, forward: 50, forwardSpeed: -1_000),
                           "thrown back, \(name)")
            let only = PagerStrip(count: 1, pitch: 400, direction: strip.direction)
            XCTAssertTrue(leaves(only, from: 0, forward: 41), name)
            XCTAssertFalse(leaves(only, from: 0, forward: -100), name)
        }
        XCTAssertFalse(rtl.releaseLeavesBook(startOffsetX: 0, offsetX: .nan, velocityX: 0))
    }

    func testDragCaughtMidSlideStartsFromThatPosition() {
        // The finger caught the strip halfway between 4 and 5.
        let start = rtl.offsetX(of: 4) - 200
        XCTAssertEqual(rtl.releaseSpread(startOffsetX: start, offsetX: start - 50,
                                         velocityX: 0), 5)
        XCTAssertEqual(rtl.releaseSpread(startOffsetX: start, offsetX: start + 50,
                                         velocityX: 0), 4)
    }

    func testThresholdsFollowTheSlotAndTheSeventyPointCap() {
        // Landscape peek slot (287.35 pt): 10% is 28.7 pt.
        let peek = PagerStrip(count: 5, pitch: 287.35, direction: .rightToLeft)
        let start = peek.offsetX(of: 2)
        XCTAssertEqual(peek.releaseSpread(startOffsetX: start, offsetX: start - 30,
                                          velocityX: 0), 3)
        XCTAssertNil(peek.releaseSpread(startOffsetX: start, offsetX: start - 25,
                                        velocityX: 0))
        // iPad landscape slot (1210 pt): 10% would be 121 pt, capped at 70.
        let wide = PagerStrip(count: 5, pitch: 1210, direction: .leftToRight)
        let origin = wide.offsetX(of: 2)
        XCTAssertEqual(wide.releaseSpread(startOffsetX: origin, offsetX: origin + 71,
                                          velocityX: 0), 3)
        XCTAssertNil(wide.releaseSpread(startOffsetX: origin, offsetX: origin + 65,
                                        velocityX: 0))
    }

    func testReleaseRejectsEmptyStripsAndGarbage() {
        let empty = PagerStrip(count: 0, pitch: 400, direction: .rightToLeft)
        XCTAssertNil(empty.releaseSpread(startOffsetX: 0, offsetX: -100, velocityX: -900))
        let flat = PagerStrip(count: 5, pitch: 0, direction: .rightToLeft)
        XCTAssertNil(flat.releaseSpread(startOffsetX: 0, offsetX: -100, velocityX: -900))
        XCTAssertNil(rtl.releaseSpread(startOffsetX: .nan, offsetX: 0, velocityX: 0))
        XCTAssertNil(rtl.releaseSpread(startOffsetX: 0, offsetX: .infinity, velocityX: 0))
        XCTAssertNil(rtl.releaseSpread(startOffsetX: 1600, offsetX: 1550,
                                       velocityX: .infinity))
    }
}
