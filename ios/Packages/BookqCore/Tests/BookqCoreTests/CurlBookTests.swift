import XCTest
@testable import BookqCore

/// Pins how turns overlap: bursts, reversals, sheets caught in the air,
/// the order of the sheets, single pages between double spreads, and that a
/// turn always comes to rest — once — on the spread it was sent to.
final class CurlBookTests: XCTestCase {
    private let frame = 1.0 / 120

    /// Runs the book until it rests; returns the time it took and checks at
    /// every frame that the sheets are one ordered run.
    @discardableResult
    private func settle(_ book: inout CurlBook, limit: Double = 5,
                        file: StaticString = #filePath, line: UInt = #line) -> Double {
        var time = 0.0
        var landings = 0
        while !book.isResting, time < limit {
            if book.step(frame) { landings += 1 }
            time += frame
            check(book, file: file, line: line)
        }
        XCTAssertTrue(book.isResting, "still moving after \(limit) s", file: file, line: line)
        XCTAssertEqual(landings, 1, "comes to rest once", file: file, line: line)
        XCTAssertFalse(book.step(frame), file: file, line: line)
        return time
    }

    private func check(_ book: CurlBook, file: StaticString = #filePath, line: UInt = #line) {
        for (a, b) in zip(book.leaves, book.leaves.dropFirst()) {
            XCTAssertEqual(a.high, b.low, "one run", file: file, line: line)
            XCTAssertGreaterThanOrEqual(a.turned, b.turned, "no sheet passes another",
                                        file: file, line: line)
            XCTAssertFalse(book.shared.contains(a.high), "page \(a.high) on two sheets",
                           file: file, line: line)
        }
        for leaf in book.leaves {
            XCTAssertTrue((0...1).contains(leaf.turned), file: file, line: line)
        }
    }

    // MARK: - Turning by itself

    func testTapTurnShowsAtOnceAndLandsInFourTenths() {
        var book = CurlBook(count: 10, at: 3)
        book.turn(to: 4, hold: 0.7)
        XCTAssertEqual(book.leaves.count, 1)
        XCTAssertEqual(book.leaves[0].hold, 0.7)
        // The edge of a 400 pt page has come 2 pt on the first frame.
        XCTAssertLessThan(book.leaves[0].edge * 400, 398)
        var time = 0.0
        var middle: Double?, flat: Double?
        while !book.isResting {
            _ = book.step(frame)
            time += frame
            let edge = book.leaves.first?.edge ?? -1
            if middle == nil, edge < 0 { middle = time }
            if flat == nil, edge < -0.99 { flat = time }
        }
        XCTAssertEqual(middle ?? 9, 0.12, accuracy: 0.03)
        XCTAssertEqual(flat ?? 9, 0.4, accuracy: 0.05)
        XCTAssertLessThan(time, 0.7)
        XCTAssertEqual(book.target, 4)
    }

    func testBackwardTurnMirrorsTheForwardOne() {
        var forward = CurlBook(count: 10, at: 3)
        forward.turn(to: 4, hold: 0.5)
        var back = CurlBook(count: 10, at: 4)
        back.turn(to: 3, hold: 0.5)
        while !forward.isResting {
            _ = forward.step(frame)
            _ = back.step(frame)
            XCTAssertEqual(forward.leaves.first?.turned ?? 1,
                           1 - (back.leaves.first?.turned ?? 0), accuracy: 1e-9)
        }
        XCTAssertTrue(back.isResting)
    }

    func testBurstOfTapsKeepsEverySheetInTheAir() {
        var book = CurlBook(count: 30, at: 0)
        for tap in 1...4 {
            book.turn(to: tap, hold: 0.5)
            for _ in 0..<10 { _ = book.step(frame); check(book) }
        }
        XCTAssertGreaterThan(book.leaves.count, 2, "a new turn does not wait for the last")
        settle(&book)
        XCTAssertEqual(book.target, 4)
    }

    func testTooManySheetsLandTheFirstOnes() {
        var book = CurlBook(count: 100, at: 0)
        for tap in 1...20 {
            book.turn(to: tap, hold: 0.5)
            check(book)
        }
        XCTAssertEqual(book.leaves.count, CurlBook.maxLeaves)
        XCTAssertEqual(book.leaves.last?.high, 20)
        settle(&book)
        for tap in (0..<20).reversed() {
            book.turn(to: tap, hold: 0.5)
            check(book)
        }
        XCTAssertEqual(book.leaves.count, CurlBook.maxLeaves)
        XCTAssertEqual(book.leaves.first?.low, 0)
        settle(&book)
        XCTAssertEqual(book.target, 0)
    }

    func testReversalBringsTheSameSheetBack() {
        var book = CurlBook(count: 10, at: 3)
        book.turn(to: 4, hold: 0.5)
        for _ in 0..<12 { _ = book.step(frame) }
        let turned = book.leaves[0].turned
        book.turn(to: 3, hold: 0.5)
        XCTAssertEqual(book.leaves.count, 1, "the sheet in the air turns round")
        XCTAssertEqual(book.leaves[0].turned, turned)
        XCTAssertGreaterThan(book.leaves[0].speed, 0, "it keeps its momentum")
        settle(&book)
        XCTAssertEqual(book.target, 3)
    }

    func testSheetsSentOffAtOnceLeaveOneAfterTheOther() {
        // Held keys repeat faster than a sheet leaves: no two fly as one.
        var book = CurlBook(count: 20, at: 9)
        for step in 1...4 {
            book.turn(to: 9 + step, hold: 0.5)
            check(book)
        }
        for _ in 0..<20 { _ = book.step(frame) }
        for (a, b) in zip(book.leaves, book.leaves.dropFirst()) {
            XCTAssertGreaterThan(a.turned, b.turned + 0.03)
        }
        settle(&book)
        for step in 1...4 { book.turn(to: 13 - step, hold: 0.5) }
        for _ in 0..<20 { _ = book.step(frame) }
        for (a, b) in zip(book.leaves, book.leaves.dropFirst()) {
            XCTAssertGreaterThan(a.turned, b.turned + 0.03)
        }
        settle(&book)
        XCTAssertEqual(book.target, 9)
    }

    func testHeldKeyKeepsPagesFlying() {
        // The fastest key repeat of an iPad: a turn every 33 ms. The paper
        // keeps moving all along, and comes down as soon as after one tap.
        for direction in [1, -1] {
            var book = CurlBook(count: 200, at: 100)
            var most = 0.0
            for turn in 1...60 {
                book.turn(to: 100 + direction * turn, hold: 0.5)
                check(book)
                for _ in 0..<4 { _ = book.step(frame) }
                if turn > 10 {
                    let gone = book.leaves.map { direction > 0 ? $0.turned : 1 - $0.turned }
                    most = max(most, gone.max() ?? 0)
                    XCTAssertGreaterThan(gone.max() ?? 0, 0.3, "after \(turn) turns")
                }
            }
            XCTAssertGreaterThan(most, 0.4)
            XCTAssertLessThan(settle(&book), 0.8)
            XCTAssertEqual(book.target, 100 + direction * 60)
        }
    }

    func testTwoSpreadsAreTwoSheetsOneAfterTheOther() {
        var book = CurlBook(count: 10, at: 3)
        book.turn(to: 5, hold: 0.5)
        XCTAssertEqual(book.leaves.map(\.low), [3, 4])
        for _ in 0..<12 { _ = book.step(frame) }
        XCTAssertGreaterThan(book.leaves[0].turned, book.leaves[1].turned + 0.2)
        settle(&book)
        XCTAssertEqual(book.target, 5)
    }

    func testFarJumpIsOneSheet() {
        var book = CurlBook(count: 200, at: 3)
        book.turn(to: 150, hold: 0.5)
        XCTAssertEqual(book.leaves.map(\.low), [3])
        XCTAssertEqual(book.leaves.map(\.high), [150])
        for _ in 0..<5 { _ = book.step(frame) }
        // One more tap extends it…
        book.turn(to: 151, hold: 0.5)
        XCTAssertEqual(book.leaves.map(\.high), [150, 151])
        // …and one back again returns only that sheet.
        book.turn(to: 150, hold: 0.5)
        XCTAssertEqual(book.leaves.map(\.goal), [1, 0])
        // A spread in its middle is on no sheet: the jump lands first.
        book.turn(to: 149, hold: 0.5)
        XCTAssertEqual(book.leaves.map(\.low), [149])
        XCTAssertEqual(book.leaves.map(\.goal), [0])
        settle(&book)
        XCTAssertEqual(book.target, 149)
    }

    func testTurnToWhereItAlreadyIsDoesNothing() {
        var book = CurlBook(count: 10, at: 3)
        book.turn(to: 3, hold: 0.5)
        XCTAssertTrue(book.isResting)
        book.turn(to: 10, hold: 0.5)
        book.turn(to: -1, hold: 0.5)
        XCTAssertTrue(book.isResting)
        XCTAssertEqual(book.target, 3)
    }

    func testHitchAdvancesByOneShortFrame() {
        var slow = CurlBook(count: 10, at: 3), quick = slow
        slow.turn(to: 4, hold: 0.5)
        quick.turn(to: 4, hold: 0.5)
        _ = slow.step(2)
        _ = quick.step(PagerSpring.maxFrameInterval)
        XCTAssertEqual(slow.leaves, quick.leaves)
        XCTAssertFalse(slow.step(.nan))
        XCTAssertFalse(slow.step(-1))
        XCTAssertEqual(slow.leaves, quick.leaves)
    }

    // MARK: - Single pages between double spreads

    func testPageOnTwoSheetsMakesTheNextOneWait() {
        // Spread 4 is a single page: the back of the sheet to it, the front
        // of the sheet from it.
        for (from, to) in [(3, 5), (5, 3)] {
            var book = CurlBook(count: 10, at: from, shared: [4])
            book.turn(to: to, hold: 0.5)
            XCTAssertEqual(book.leaves.count, 1)
            let time = settle(&book)
            XCTAssertEqual(book.target, to)
            // Both turns, the first one hurried.
            XCTAssertLessThan(time, 1.1)
        }
    }

    func testLandKeepsTheTargetOfAWaitingSheet() {
        var book = CurlBook(count: 10, at: 3, shared: [4])
        book.turn(to: 5, hold: 0.5)
        _ = book.step(frame)
        book.land()
        XCTAssertTrue(book.isResting)
        XCTAssertEqual(book.target, 5)
    }

    // MARK: - Under the finger

    func testDragLiftsTheNextSheetAndReleaseDecides() throws {
        var book = CurlBook(count: 10, at: 3)
        let leaf = try XCTUnwrap(book.grab(forward: true, hold: 0.9))
        XCTAssertEqual(leaf.low, 3)
        XCTAssertEqual(leaf.turned, 0)
        book.drag(turned: 0.3, hold: 0.8, lean: 0.2)
        XCTAssertFalse(book.step(frame), "a held sheet stays where the finger is")
        XCTAssertEqual(book.leaves[0].turned, 0.3)
        XCTAssertEqual(book.leaves[0].hold, 0.8)
        XCTAssertEqual(book.facing, 3)
        book.drag(turned: 0.6, hold: 0.8, lean: 0.2)
        XCTAssertEqual(book.facing, 4, "past the middle the next spread shows")
        XCTAssertEqual(book.target, 3, "but nothing is decided yet")

        var kept = book
        kept.release(commit: nil, speed: 0)
        settle(&kept)
        XCTAssertEqual(kept.target, 3)

        book.release(commit: 1, speed: 3)
        XCTAssertEqual(book.leaves[0].speed, 3)
        settle(&book)
        XCTAssertEqual(book.target, 4)
    }

    func testDragBackLiftsTheSheetBefore() throws {
        var book = CurlBook(count: 10, at: 3)
        let leaf = try XCTUnwrap(book.grab(forward: false, hold: 0.5))
        XCTAssertEqual(leaf.high, 3)
        XCTAssertEqual(leaf.turned, 1)
        book.drag(turned: 0.7, hold: 0.5, lean: 0)
        book.release(commit: -1, speed: -2)
        settle(&book)
        XCTAssertEqual(book.target, 2)
    }

    func testNoSheetPastEitherEnd() {
        var first = CurlBook(count: 3, at: 0)
        XCTAssertNil(first.grab(forward: false, hold: 0.5))
        XCTAssertNotNil(first.grab(forward: true, hold: 0.5))
        XCTAssertNil(first.grab(forward: true, hold: 0.5), "one finger, one sheet")
        var last = CurlBook(count: 3, at: 2)
        XCTAssertNil(last.grab(forward: true, hold: 0.5))
    }

    func testDragAgainstAFlyingSheetCatchesIt() throws {
        var book = CurlBook(count: 10, at: 3)
        book.turn(to: 4, hold: 0.5)
        for _ in 0..<12 { _ = book.step(frame) }
        let turned = book.leaves[0].turned
        let caught = try XCTUnwrap(book.grab(forward: false, hold: 0.5))
        XCTAssertEqual(caught.low, 3)
        XCTAssertEqual(caught.turned, turned, "caught where it is")
        // Let go without a decision it goes on where it was going.
        var on = book
        on.release(commit: nil, speed: 0)
        settle(&on)
        XCTAssertEqual(on.target, 4)
        book.release(commit: -1, speed: -1)
        settle(&book)
        XCTAssertEqual(book.target, 3)
    }

    func testDragAlongAFlyingSheetLiftsTheNextOneAndPushes() throws {
        var book = CurlBook(count: 10, at: 3)
        book.turn(to: 4, hold: 0.5)
        for _ in 0..<6 { _ = book.step(frame) }
        let next = try XCTUnwrap(book.grab(forward: true, hold: 0.5))
        XCTAssertEqual(next.low, 4)
        book.drag(turned: 0.9, hold: 0.5, lean: 0)
        check(book)
        XCTAssertGreaterThan(book.leaves[0].turned, 0.9, "the finger's sheet pushes the one ahead")
        XCTAssertEqual(book.leaves[1].turned, 0.9)
        book.release(commit: 1, speed: 0)
        settle(&book)
        XCTAssertEqual(book.target, 5)
    }

    func testGrabNextToAWaitingOrSharedSheetLandsTheRest() throws {
        var waiting = CurlBook(count: 10, at: 3, shared: [4])
        waiting.turn(to: 5, hold: 0.5)
        let leaf = try XCTUnwrap(waiting.grab(forward: true, hold: 0.5))
        XCTAssertEqual(leaf.low, 5)
        XCTAssertEqual(waiting.leaves.count, 1)
        check(waiting)

        var shared = CurlBook(count: 10, at: 3, shared: [4])
        shared.turn(to: 4, hold: 0.5)
        _ = shared.step(frame)
        XCTAssertEqual(try XCTUnwrap(shared.grab(forward: true, hold: 0.5)).low, 4)
        XCTAssertEqual(shared.leaves.count, 1)
        check(shared)
    }

    func testTurnWhileHoldingLetsGo() throws {
        var book = CurlBook(count: 10, at: 3)
        _ = try XCTUnwrap(book.grab(forward: true, hold: 0.5))
        book.drag(turned: 0.4, hold: 0.5, lean: 0)
        book.turn(to: 4, hold: 0.5)
        XCTAssertEqual(book.leaves.count, 1)
        settle(&book)
        XCTAssertEqual(book.target, 4)
    }

    // MARK: - The finger's hold

    /// Edge at 0 before the turn, at 800 after it.
    private let path = CurlPath(start: 0, end: 800)

    func testPathOfASheetThatGetsWider() {
        // Width 400 → 440, spine 400 → 380.
        let wider = CurlPath(start: 0, end: 820, widening: 40)
        for i in 0...20 {
            let f = Double(i) / 20
            let edge = (400 - 20 * f) - (1 - 2 * f) * (400 + 40 * f)
            XCTAssertEqual(wider.edge(travel: f), edge, accuracy: 1e-9)
            XCTAssertEqual(wider.travel(edge: edge), f, accuracy: 1e-9)
        }
        XCTAssertEqual(wider.travel(edge: -50), 0)
        XCTAssertEqual(wider.travel(edge: 900), 1)
        // Narrower works the same, however much narrower.
        for widening in [-200.0, -250, -600] {
            let narrower = CurlPath(start: 0, end: 500, widening: widening)
            XCTAssertEqual(narrower.edge(travel: 1), 500, accuracy: 1e-9)
            for i in 0...20 {
                let f = Double(i) / 20
                XCTAssertEqual(narrower.travel(edge: narrower.edge(travel: f)), f, accuracy: 1e-6)
            }
        }
        // A page taken back where it lies does not move.
        let wide = CurlGrab(finger: 460, turned: 1, path: CurlPath(start: 0, end: 500, widening: -600))
        XCTAssertGreaterThan(wide.turned(finger: 459), 0.9)
    }

    func testGrabbingTheEdgeFollowsTheFingerExactly() {
        let grab = CurlGrab(finger: 0, turned: 0, path: path)
        for x in stride(from: 0.0, through: 800, by: 50) {
            XCTAssertEqual(CurlLeaf.travel(turned: grab.turned(finger: x)) * 800, x, accuracy: 1e-9)
        }
    }

    func testGrabbingThePageCatchesUpWithoutEverGoingAgainstTheFinger() {
        for finger in [80.0, 200, 390, 700] {
            for (turned, direction) in [(0.0, 1.0), (1.0, -1.0), (0.4, 1.0), (0.4, -1.0)] {
                let grab = CurlGrab(finger: finger, turned: turned, path: path)
                XCTAssertEqual(grab.turned(finger: finger), turned, accuracy: 1e-9, "no jump")
                var last = turned
                for i in 1...600 {
                    let x = finger + direction * Double(i)
                    let now = grab.turned(finger: x)
                    XCTAssertGreaterThanOrEqual((now - last) * direction, -1e-12)
                    let edge = CurlLeaf.travel(turned: now) * 800
                    let before = CurlLeaf.travel(turned: last) * 800
                    XCTAssertLessThan(abs(edge - before), 3.001, "at most 3× the finger")
                    last = now
                }
            }
        }
    }

    func testEdgeIsUnderTheFingerOnceItHasCaughtUp() {
        let grab = CurlGrab(finger: 240, turned: 0, path: path)
        XCTAssertEqual(CurlLeaf.travel(turned: grab.turned(finger: 240 + 180)) * 800, 420,
                       accuracy: 1e-9)
        // Going back the same way undoes it.
        XCTAssertEqual(grab.turned(finger: 240), 0, accuracy: 1e-9)
        XCTAssertFalse(grab.isBack(finger: 240, forward: true))
        XCTAssertTrue(grab.isBack(finger: 239, forward: true))
        let back = CurlGrab(finger: 700, turned: 1, path: path)
        XCTAssertFalse(back.isBack(finger: 690, forward: false))
        XCTAssertTrue(back.isBack(finger: 701, forward: false))
    }

    func testSpeedOfTheSheetFollowsTheFingers() {
        let grab = CurlGrab(finger: 0, turned: 0, path: path)
        // At the middle the edge moves at π/2 widths per half turn.
        XCTAssertEqual(grab.speed(finger: 400, speed: 1000), 1000 / 400 / .pi, accuracy: 0.01)
        XCTAssertLessThan(grab.speed(finger: 400, speed: -1000), 0)
        XCTAssertEqual(grab.speed(finger: 400, speed: 0), 0)
        XCTAssertTrue(grab.speed(finger: 0, speed: 4000).isFinite)
    }
}
