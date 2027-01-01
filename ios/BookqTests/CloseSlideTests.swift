import XCTest
@testable import Bookq

/// The reader on its way down with a finger (`CloseSlide`).
@MainActor
final class CloseSlideTests: XCTestCase {
    private var uncovered = 0
    private var covered = 0
    private var gone = 0

    private func slide(reduceMotion: Bool = false) -> CloseSlide {
        let slide = CloseSlide()
        slide.onUncover = { [unowned self] in uncovered += 1 }
        slide.onCover = { [unowned self] in covered += 1 }
        slide.onGone = { [unowned self] in gone += 1 }
        slide.isReduceMotionEnabled = { reduceMotion }
        return slide
    }

    func testItFollowsTheFingerButNotAboveTheTop() {
        let slide = slide()
        slide.begin()
        slide.follow(120)
        XCTAssertEqual(slide.offset, 120)
        slide.follow(-30)
        XCTAssertEqual(slide.offset, 0)
        XCTAssertEqual(uncovered, 1)
    }

    func testLetGoTooEarlyItGoesBackAndStaysOpen() async {
        for reduceMotion in [false, true] {
            let slide = slide(reduceMotion: reduceMotion)
            slide.begin()
            slide.follow(60)
            slide.putBack()
            XCTAssertEqual(slide.offset, 0)
            XCTAssertFalse(slide.isLeaving)
        }
        for _ in 0..<40 where covered < 2 { try? await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(covered, 2)
        XCTAssertEqual(gone, 0)
    }

    /// A finger that comes too late neither holds it nor closes it twice.
    func testItLeavesOnce() {
        let slide = slide(reduceMotion: true)
        slide.begin()
        slide.follow(300)
        slide.leave(velocity: 800, height: 850)
        XCTAssertTrue(slide.isLeaving)
        XCTAssertEqual(gone, 1)
        slide.begin()
        slide.follow(10)
        slide.putBack()
        slide.leave(velocity: 0, height: 850)
        XCTAssertEqual(slide.offset, 300)
        XCTAssertEqual(gone, 1)
        XCTAssertEqual(uncovered, 1)
    }
}
