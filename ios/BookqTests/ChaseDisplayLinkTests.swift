import XCTest
@testable import Bookq

@MainActor
final class ChaseDisplayLinkTests: XCTestCase {
    func testStartStopControlsRunningState() {
        let driver = ChaseDisplayLink()
        XCTAssertFalse(driver.isRunning)
        driver.start { _ in }
        XCTAssertTrue(driver.isRunning)
        driver.start { _ in }
        XCTAssertTrue(driver.isRunning, "restarting keeps a single display link")
        driver.stop()
        XCTAssertFalse(driver.isRunning)
    }
}
