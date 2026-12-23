import XCTest

/// Measures turning pages the way a reader does it. Only on request:
///
///     TEST_RUNNER_BOOKQ_PERF_WORK=<題名> xcodebuild test … -only-testing:BookqUITests/PerfUITests
///
/// Numbers mean something only next to others from the same machine, device,
/// book and build configuration.
@MainActor
final class PerfUITests: XCTestCase {
    func testTurningIsMeasured() throws {
        guard let title = UITestSupport.setting("BOOKQ_PERF_WORK") else { throw XCTSkip("BOOKQ_PERF_WORK is not set") }
        let app = XCUIApplication()
        UITestSupport.launch(app, ["-perfMonitor"])
        let work = app.descendants(matching: .any)["work:\(title)"].firstMatch
        XCTAssertTrue(work.waitForExistence(timeout: 30))
        work.tap()
        XCTAssertTrue(app.page.waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 2)
        for i in 0..<21 {
            app.tap(at: i < 14 ? 0.15 : 0.85)
            Thread.sleep(forTimeInterval: 0.5)
        }
        Thread.sleep(forTimeInterval: 1)
        print("PERF_SUMMARY \(app.staticTexts["perfHUD"].value as? String ?? "-")")
    }
}
