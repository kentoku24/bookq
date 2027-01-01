import XCTest
@testable import BookqCore

final class CloseSwipeTests: XCTestCase {
    private func begins(_ frac: CGFloat, _ x: CGFloat, _ y: CGFloat, top: CGFloat = 300) -> Bool {
        CloseSwipe.begins(at: CGPoint(x: 400 * frac, y: top), width: 400, heading: CGPoint(x: x, y: y))
    }

    private func closes(_ x: CGFloat, _ y: CGFloat, speed: CGFloat = 0, height: CGFloat = 844) -> Bool {
        CloseSwipe.closes(moved: CGPoint(x: x, y: y), velocity: CGPoint(x: 0, y: speed), height: height)
    }

    func testBeginsOnlyInTheMiddleAndDownwards() {
        XCTAssertTrue(begins(0.5, 0, 300))
        XCTAssertTrue(begins(0.35, 100, 300))
        XCTAssertTrue(begins(0.65, -100, 300))
        XCTAssertFalse(begins(0.2, 0, 300), "the edges turn pages")
        XCTAssertFalse(begins(0.8, 0, 300), "the edges turn pages")
        XCTAssertFalse(begins(0.5, 0, -300), "up")
        XCTAssertFalse(begins(0.5, 200, 300), "slanting")
        XCTAssertFalse(begins(0.5, 0, 0), "not moving")
        XCTAssertTrue(begins(0.5, 0, 300, top: 60))
        XCTAssertFalse(begins(0.5, 0, 300, top: 59), "the system's edge")
    }

    func testClosesByDistance() {
        XCTAssertTrue(closes(0, 140))
        XCTAssertFalse(closes(0, 139))
        XCTAssertTrue(closes(0, 78, height: 390), "a low screen asks for less")
        XCTAssertFalse(closes(0, 77, height: 390))
        XCTAssertFalse(closes(100, 150), "it went off to the side")
    }

    func testClosesByFlick() {
        XCTAssertTrue(closes(0, 60, speed: 1_000))
        XCTAssertFalse(closes(0, 60, speed: 300))
        XCTAssertFalse(closes(0, 20, speed: 3_000), "as little as a tap may slip")
    }

    func testAFingerOnItsWayBackKeepsTheBookOpen() {
        XCTAssertFalse(closes(0, 200, speed: -300))
        XCTAssertFalse(closes(0, -200))
        XCTAssertFalse(closes(0, 200, height: 0))
    }
}
