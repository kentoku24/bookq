import XCTest

/// Measurement-only tile UX scenarios. These tests are skipped in normal CI;
/// set BOOKQ_PERF_UI=1 in the test runner environment and use BookqPerf.xcscheme.
final class PerfUITests: XCTestCase {
    private let fixture = "ios-perf-v1"
    private let series1 = "性能シリーズ001"
    private let volume1 = "性能シリーズ001/第01巻"

    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
        guard ProcessInfo.processInfo.environment["BOOKQ_PERF_UI"] == "1" else {
            throw XCTSkip("BOOKQ_PERF_UI=1 is required for perf measurement tests")
        }
    }

    private func launch(_ test: String) -> XCUIApplication {
        UITestSupport.launchPerfApp(
            serverURL: UITestSupport.serverURL,
            token: UITestSupport.testToken,
            session: "\(test)-\(UUID().uuidString)",
            fixture: fixture)
    }

    private func waitTile(_ app: XCUIApplication, _ id: String,
                          timeout: TimeInterval = 60) -> XCUIElement {
        let tile = app.buttons[id]
        XCTAssertTrue(tile.waitForExistence(timeout: timeout), "missing tile \(id)")
        return tile
    }

    private func flush(_ app: XCUIApplication) {
        let button = app.buttons["perfFlush"]
        XCTAssertTrue(button.waitForExistence(timeout: 5), "perf flush control missing")
        button.tap()
        let status = app.staticTexts["perfFlushStatus"]
        let done = expectation(
            for: NSPredicate(format: "label != 'epoch:0'"),
            evaluatedWith: status)
        wait(for: [done], timeout: 5)
    }

    private func activeCoverLoads(_ app: XCUIApplication) -> Int {
        guard let data = app.staticTexts["perfSummary"].label.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return 0
        }
        return object["activeCoverLoads"] as? Int ?? 0
    }

    /// Wait until cover fetches have both started and drained. The quiet period
    /// avoids racing SwiftUI's asynchronous `.task` startup immediately after
    /// new tiles appear; it is test synchronization only, not a measurement.
    private func waitForCoverLoadsToSettle(_ app: XCUIApplication,
                                           timeout: TimeInterval = 45,
                                           file: StaticString = #filePath,
                                           line: UInt = #line) {
        let deadline = Date().addingTimeInterval(timeout)
        var quietSince = Date()
        while Date() < deadline {
            if activeCoverLoads(app) == 0 {
                if Date().timeIntervalSince(quietSince) >= 1.0 { return }
            } else {
                quietSince = Date()
            }
            usleep(100_000)
        }
        XCTFail("cover loads did not settle", file: file, line: line)
    }

    private func signpostMetrics(_ app: XCUIApplication, _ names: [String]) -> [XCTMetric] {
        names.map { XCTOSSignpostMetric(subsystem: "dev.bookq.reader.perf", category: "ux", name: $0) as XCTMetric }
    }

    private func measureOptions(_ iterations: Int) -> XCTMeasureOptions {
        let options = XCTMeasureOptions()
        options.iterationCount = iterations
        options.invocationOptions = [.manuallyStop]
        return options
    }

    func test10InitialGridPerf() throws {
        var app: XCUIApplication?
        measure(metrics: [XCTClockMetric()], options: measureOptions(3)) {
            let launched = launch("initial-grid")
            app = launched
            _ = waitTile(launched, "tile:\(series1)")
            stopMeasuring()
            flush(launched)
            launched.terminate()
        }
        _ = app
    }

    func test20DrilldownPerf() throws {
        let app = launch("drilldown")
        let rootTile = waitTile(app, "tile:\(series1)")
        let metrics = signpostMetrics(app, ["bookq.ux.browseDrilldown"])
        measure(metrics: metrics, options: measureOptions(3)) {
            rootTile.tap()
            _ = waitTile(app, "tile:\(volume1)", timeout: 10)
            stopMeasuring()
            let back = app.navigationBars.buttons.element(boundBy: 0)
            XCTAssertTrue(back.waitForExistence(timeout: 5))
            back.tap()
            _ = waitTile(app, "tile:\(series1)", timeout: 5)
        }
        flush(app)
        app.terminate()
    }

    func test40ScrollPerf() throws {
        let app = launch("scroll")
        _ = waitTile(app, "tile:\(series1)")
        measure(metrics: [XCTOSSignpostMetric.scrollingAndDecelerationMetric, XCTClockMetric()], options: measureOptions(3)) {
            let scroll = app.scrollViews["browseScroll"]
            XCTAssertTrue(scroll.waitForExistence(timeout: 5))
            for _ in 0..<6 {
                scroll.swipeUp()
                usleep(120_000)
            }
            stopMeasuring()
        }
        waitForCoverLoadsToSettle(app)
        flush(app)
        app.terminate()
    }

    func test50ColdCoverLoadPerf() throws {
        let app = launch("cover-load")
        _ = waitTile(app, "tile:\(series1)")
        // Start from a quiescent initial grid, then use one explicit cache
        // clear only as the measurement boundary. The three iterations keep
        // scrolling forward into previously unseen series, so per-iteration
        // clears are unnecessary and would cancel in-flight measured loads.
        waitForCoverLoadsToSettle(app)
        app.buttons["perfClearImageCache"].tap()
        measure(metrics: [XCTClockMetric()], options: measureOptions(3)) {
            let scroll = app.scrollViews["browseScroll"]
            XCTAssertTrue(scroll.waitForExistence(timeout: 5))
            for _ in 0..<4 {
                scroll.swipeUp()
                usleep(150_000)
            }
            waitForCoverLoadsToSettle(app)
            stopMeasuring()
        }
        flush(app)
        app.terminate()
    }

    func test30ReaderOpenPerf() throws {
        let app = launch("reader-open")
        waitTile(app, "tile:\(series1)").tap()
        let leaf = waitTile(app, "tile:\(volume1)")
        let metrics = signpostMetrics(app, ["bookq.ux.readerOpen"])
        measure(metrics: metrics, options: measureOptions(3)) {
            leaf.tap()
            XCTAssertTrue(app.buttons["readerClose"].waitForExistence(timeout: 10))
            // The signpost ends when the first image actually renders. Give the
            // loader a short bounded window before closing outside measurement.
            usleep(700_000)
            stopMeasuring()
            app.buttons["readerClose"].tap()
            _ = waitTile(app, "tile:\(volume1)", timeout: 5)
            app.buttons["perfClearImageCache"].tap()
        }
        flush(app)
        app.terminate()
    }
}
