import XCTest
@testable import BookqCore

/// Pins `PagerSpring`, the critically damped spring that carries the
/// pager's programmatic turns (taps, keys, VoiceOver): the exact step,
/// how long a turn takes to land and to rest, that a burst of turns or a
/// reversal re-targets a running chase without overshooting, and that a
/// display-link hitch cannot jump.
final class PagerSpringTests: XCTestCase {

    // MARK: - PagerSpring helpers

    /// One programmatic chase in points: the strip at `position` moving at
    /// `velocity`, pulled towards `target` exactly as the engine's display
    /// link does (displacement = position − target).
    private struct Chase {
        var position: Double
        var velocity: Double = 0
        var target: Double

        var state: PagerSpring.State {
            PagerSpring.State(displacement: position - target, velocity: velocity)
        }

        /// Advances one frame; true once the spring is at rest (the
        /// engine then snaps onto the target).
        mutating func step(_ dt: Double) -> Bool {
            let next = PagerSpring.step(state, dt: dt)
            if next.isAtRest {
                position = target
                velocity = 0
                return true
            }
            position = target + next.displacement
            velocity = next.velocity
            return false
        }
    }

    /// Seconds until a chase from rest over `distance` points comes to rest
    /// at `frame` seconds per display-link tick.
    private func restTime(distance: Double, frame: Double) -> Double {
        var chase = Chase(position: 0, target: distance)
        var elapsed = 0.0
        while elapsed < 5 {
            elapsed += frame
            if chase.step(frame) { return elapsed }
        }
        return .infinity
    }

    // MARK: - PagerSpring

    func testSpringConstantsArePinned() {
        // The engine's feel: changing these changes every tap turn.
        XCTAssertEqual(PagerSpring.omega, 24)
        XCTAssertEqual(PagerSpring.maxFrameInterval, 1.0 / 30, accuracy: 1e-12)
        XCTAssertEqual(PagerSpring.restDistance, 0.5)
        XCTAssertEqual(PagerSpring.restSpeed, 20)
    }

    func testSpringStepIsTheClosedFormSolution() {
        // From rest: x(t) = x0 (1 + ωt) e^(−ωt), v(t) = −ω² x0 t e^(−ωt).
        let x0 = 406.0
        let omega = PagerSpring.omega
        for t in [0.001, 1.0 / 120, 1.0 / 60, 0.02, 1.0 / 30] {
            let next = PagerSpring.step(.init(displacement: x0, velocity: 0), dt: t)
            let decay = exp(-omega * t)
            XCTAssertEqual(next.displacement, x0 * (1 + omega * t) * decay,
                           accuracy: 1e-9, "dt \(t)")
            XCTAssertEqual(next.velocity, -omega * omega * x0 * t * decay,
                           accuracy: 1e-9, "dt \(t)")
        }
        // Exact, so frame rate does not change the path: two 1/120 s steps
        // land where one 1/60 s step does.
        let start = PagerSpring.State(displacement: 300, velocity: -2_000)
        let twice = PagerSpring.step(PagerSpring.step(start, dt: 1.0 / 120), dt: 1.0 / 120)
        let once = PagerSpring.step(start, dt: 1.0 / 60)
        XCTAssertEqual(twice.displacement, once.displacement, accuracy: 1e-9)
        XCTAssertEqual(twice.velocity, once.velocity, accuracy: 1e-9)
    }

    func testOneTurnRestsWithinItsTimeWindow() {
        // Slot widths: a narrow landscape peek page, iPhone portrait
        // (390 + 16), iPhone landscape, iPad landscape (1194 + 16).
        for distance in [300.0, 406.0, 860.0, 1210.0] {
            for frame in [1.0 / 120, 1.0 / 60] {
                let time = restTime(distance: distance, frame: frame)
                XCTAssertGreaterThan(time, 0.3, "\(distance) pt at \(frame)")
                XCTAssertLessThan(time, 0.5, "\(distance) pt at \(frame)")
            }
        }
    }

    func testOneTurnVisuallyLandsInAQuarterSecond() {
        // ≈ 0.25 s: within 2% of the slot by then, whatever the width.
        for distance in [300.0, 406.0, 1210.0] {
            var chase = Chase(position: 0, target: distance)
            for _ in 0..<30 { _ = chase.step(1.0 / 120) }
            XCTAssertLessThan(abs(distance - chase.position), distance * 0.02, "\(distance)")
        }
    }

    func testSpringFromRestNeverCrossesItsTarget() {
        for distance in [406.0, -406.0, 1.0, -0.6] {
            var chase = Chase(position: 0, target: distance)
            var previousGap = abs(distance)
            for _ in 0..<240 {
                let done = chase.step(1.0 / 120)
                let gap = abs(chase.target - chase.position)
                // Same side of the target the whole way, and always closing.
                XCTAssertGreaterThanOrEqual((chase.target - chase.position) * distance, 0,
                                            "\(distance)")
                XCTAssertLessThanOrEqual(gap, previousGap + 1e-9, "\(distance)")
                previousGap = gap
                if done { break }
            }
            XCTAssertEqual(chase.position, distance)
        }
    }

    func testBurstOfTurnsRetargetsWithoutOvershooting() {
        // Four forward taps 60 ms apart: each one moves the target a slot
        // on while the spring keeps its speed. The strip never passes the
        // target it is heading for and never moves backwards.
        let pitch = 406.0
        var chase = Chase(position: 0, target: pitch)
        var previous = chase.position
        var settled = false
        for frame in 0..<240 {
            if frame > 0, frame % 7 == 0, chase.target < 4 * pitch {
                chase.target += pitch
            }
            settled = chase.step(1.0 / 120)
            XCTAssertLessThanOrEqual(chase.position, chase.target + 1e-9, "frame \(frame)")
            XCTAssertGreaterThanOrEqual(chase.position, previous - 1e-9, "frame \(frame)")
            previous = chase.position
            if settled { break }
        }
        XCTAssertTrue(settled)
        XCTAssertEqual(chase.position, 4 * pitch)
    }

    func testReversedTurnMidFlightNeverCrossesTheNewTarget() {
        // A forward tap, then a back tap 100 ms in: the strip coasts on,
        // turns round and comes back without passing the spread it left.
        let pitch = 406.0
        for reverseAt in [1, 6, 12, 24] {
            var chase = Chase(position: 0, target: pitch)
            var settled = false
            for frame in 0..<360 {
                if frame == reverseAt { chase.target = 0 }
                settled = chase.step(1.0 / 120)
                if frame >= reverseAt {
                    XCTAssertGreaterThanOrEqual(chase.position, -1e-9,
                                                "reverse at \(reverseAt), frame \(frame)")
                }
                if settled { break }
            }
            XCTAssertTrue(settled, "reverse at \(reverseAt)")
            XCTAssertEqual(chase.position, 0)
        }
    }

    func testLongFrameDoesNotJump() {
        // A 1 s display-link hitch integrates one 1/30 s step: the strip
        // moves ≈ 19% of the way instead of teleporting.
        let start = PagerSpring.State(displacement: 406, velocity: 0)
        let hitch = PagerSpring.step(start, dt: 1)
        XCTAssertEqual(hitch, PagerSpring.step(start, dt: PagerSpring.maxFrameInterval))
        XCTAssertGreaterThan(hitch.displacement, 406 * 0.75)
        XCTAssertGreaterThan(hitch.displacement, 0)
        // Mid-flight too: a hitch never carries the strip past the target.
        let moving = PagerSpring.State(displacement: 120, velocity: -1_500)
        XCTAssertGreaterThan(PagerSpring.step(moving, dt: 10).displacement, 0)
    }

    func testDegenerateFramesLeaveTheStateAlone() {
        let state = PagerSpring.State(displacement: 200, velocity: -800)
        for dt in [0, -0.016, .nan, .infinity, -.infinity] {
            XCTAssertEqual(PagerSpring.step(state, dt: dt), state, "dt \(dt)")
        }
        XCTAssertEqual(PagerSpring.step(state, dt: 1.0 / 60, omega: 0), state)
        XCTAssertEqual(PagerSpring.step(state, dt: 1.0 / 60, omega: .nan), state)
    }

    func testRestNeedsBothCloseAndSlow() {
        XCTAssertTrue(PagerSpring.State(displacement: 0.4, velocity: 19).isAtRest)
        XCTAssertTrue(PagerSpring.State(displacement: -0.4, velocity: -19).isAtRest)
        XCTAssertFalse(PagerSpring.State(displacement: 0.6, velocity: 0).isAtRest)
        XCTAssertFalse(PagerSpring.State(displacement: 0, velocity: 25).isAtRest)
        XCTAssertFalse(PagerSpring.State(displacement: 0, velocity: -25).isAtRest)
    }

    /// A target more than two spreads away starts one spread short of it
    /// (the rest is jumped over before the last spread slides); two or less
    /// starts from where the strip is.
    func testAFarTargetStartsOneSpreadShort() {
        XCTAssertEqual(PagerChase.startPosition(from: 0, to: 2), 0)
        XCTAssertEqual(PagerChase.startPosition(from: 0, to: 3), 2)
        XCTAssertEqual(PagerChase.startPosition(from: 5, to: 2), 3)
        XCTAssertEqual(PagerChase.startPosition(from: 0.9, to: 3), 2)
    }

    // MARK: - PagerChase (a turn drawn on a pixel-rounded scroll view)

    /// What a scroll view does to an offset: round it to device pixels.
    private static func rounded(_ x: Double, scale: Double) -> Double {
        (x * scale).rounded() / scale
    }

    /// Reading the turn's position back from the rounded offset — what the
    /// pager did — stalls short of rest on a 120 Hz 3× screen: the last
    /// steps are each under a pixel and rounded away. Pins the cause.
    func testSpringFedRoundedOffsetsNeverSettlesAt120Hz() {
        var offset = 440.0
        var velocity = 0.0
        var settled = false
        for _ in 0..<600 {
            let next = PagerSpring.step(.init(displacement: offset, velocity: velocity),
                                        dt: 1.0 / 120)
            if next.isAtRest { settled = true; break }
            offset = Self.rounded(next.displacement, scale: 3)
            velocity = next.velocity
        }
        XCTAssertFalse(settled, "if this settles, the stall is gone from PagerSpring itself")
    }

    /// The turn keeps the spring's exact state and only writes rounded
    /// offsets: it comes to rest within half a second at every common
    /// refresh rate and scale, from a turn either way.
    func testChaseSettlesOnRoundedOffsetsAtEveryRateAndScale() {
        for hz in [60.0, 90, 120, 240] {
            for scale in [1.0, 2, 3] {
                for start in [440.0, -440, 880] {
                    var chase = PagerChase(target: 1)
                    var shown = start            // the scroll view's (rounded) offset
                    var frames = 0
                    while let next = chase.step(offset: shown, targetOffset: 0, dt: 1 / hz) {
                        shown = Self.rounded(next, scale: scale)
                        frames += 1
                        if frames > Int(hz) { break }
                    }
                    XCTAssertLessThanOrEqual(Double(frames), hz / 2,
                                             "\(hz) Hz \(scale)× from \(start)")
                }
            }
        }
    }

    /// A further turn mid-slide keeps the momentum and measures the new
    /// distance from where the strip is; a jump starts over from rest.
    func testChaseRetargetKeepsMomentumAndRestartStops() {
        var chase = PagerChase(target: 1)
        _ = chase.step(offset: 440, targetOffset: 0, dt: 1.0 / 60)
        let moving = chase.velocity
        XCTAssertNotEqual(moving, 0)
        chase.retarget(2)
        XCTAssertEqual(chase.target, 2)
        XCTAssertNil(chase.displacement, "measured anew from the strip")
        XCTAssertEqual(chase.velocity, moving)
        let next = chase.step(offset: 300, targetOffset: -440, dt: 1.0 / 60)
        XCTAssertNotNil(next)
        chase.restart()
        XCTAssertEqual(chase.velocity, 0)
        XCTAssertNil(chase.displacement)
    }
}
