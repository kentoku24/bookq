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

    private func activeLoadCount(_ app: XCUIApplication, _ key: String) -> Int {
        guard let data = app.staticTexts["perfSummary"].label.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return 0
        }
        return object[key] as? Int ?? 0
    }

    /// Wait until image fetches have drained. The quiet period reduces the
    /// chance of racing SwiftUI's asynchronous `.task` startup immediately
    /// after new views appear; it is test synchronization only, not a measurement.
    private func waitForImageLoadsToSettle(_ app: XCUIApplication,
                                           key: String,
                                           label: String,
                                           timeout: TimeInterval = 45,
                                           file: StaticString = #filePath,
                                           line: UInt = #line) {
        let deadline = Date().addingTimeInterval(timeout)
        var quietSince = Date()
        while Date() < deadline {
            if activeLoadCount(app, key) == 0 {
                if Date().timeIntervalSince(quietSince) >= 1.0 { return }
            } else {
                quietSince = Date()
            }
            usleep(100_000)
        }
        XCTFail("\(label) loads did not settle", file: file, line: line)
    }

    private func waitForCoverLoadsToSettle(_ app: XCUIApplication,
                                           timeout: TimeInterval = 45,
                                           file: StaticString = #filePath,
                                           line: UInt = #line) {
        waitForImageLoadsToSettle(app, key: "activeCoverLoads", label: "cover",
                                  timeout: timeout, file: file, line: line)
    }

    private func waitForPageLoadsToSettle(_ app: XCUIApplication,
                                          timeout: TimeInterval = 45,
                                          file: StaticString = #filePath,
                                          line: UInt = #line) {
        waitForImageLoadsToSettle(app, key: "activePageLoads", label: "page",
                                  timeout: timeout, file: file, line: line)
    }

    private func signpostMetrics(_ app: XCUIApplication, _ names: [String]) -> [XCTMetric] {
        names.map { XCTOSSignpostMetric(subsystem: "dev.bookq.reader.perf", category: "ux", name: $0) as XCTMetric }
    }

    private func expectLabel(_ element: XCUIElement, _ text: String,
                             timeout: TimeInterval = 10,
                             file: StaticString = #filePath,
                             line: UInt = #line) {
        let pred = NSPredicate(format: "label == %@", text)
        let exp = XCTNSPredicateExpectation(predicate: pred, object: element)
        let result = XCTWaiter.wait(for: [exp], timeout: timeout)
        XCTAssertEqual(result, .completed,
                       "label never became '\(text)' (was '\(element.label)')",
                       file: file, line: line)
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
            let scroll = app.collectionViews["browseScroll"]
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
            let scroll = app.collectionViews["browseScroll"]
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
        measure(metrics: metrics, options: measureOptions(5)) {
            leaf.tap()
            XCTAssertTrue(app.buttons["readerClose"].waitForExistence(timeout: 10))
            // The signpost ends when the first image actually renders. Drain
            // the parallel page fetches too; closing early and clearing the
            // cache would cancel them and perturb the next iteration.
            waitForPageLoadsToSettle(app)
            stopMeasuring()
            app.buttons["readerClose"].tap()
            _ = waitTile(app, "tile:\(volume1)", timeout: 5)
            app.buttons["perfClearImageCache"].tap()
        }
        flush(app)
        app.terminate()
    }

    /// Paced repeated turns through the small three-page volume. The counter
    /// lands at turn start, so the short inter-turn pause is deliberate test
    /// synchronization: it lets the chase settle and keeps each in-app
    /// `readerPageTurn` span independent instead of superseded by the next tap.
    func test35ReaderPageTurnPerf() throws {
        let app = launch("page-turn")
        waitTile(app, "tile:\(series1)").tap()
        waitTile(app, "tile:\(volume1)").tap()
        let counter = app.staticTexts["readerCounter"]
        XCTAssertTrue(counter.waitForExistence(timeout: 10), "reader never opened")
        expectLabel(counter, "1 / 3")
        waitForPageLoadsToSettle(app)

        measure(metrics: [XCTClockMetric()], options: measureOptions(3)) {
            let forward = app.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5))
            let backward = app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5))
            let steps: [(XCUICoordinate, String)] = [
                (forward, "2 / 3"),
                (forward, "3 / 3"),
                (backward, "2 / 3"),
                (backward, "1 / 3"),
            ]
            for (zone, label) in steps {
                zone.tap()
                expectLabel(counter, label, timeout: 5)
                usleep(260_000)
            }
            stopMeasuring()
        }
        // The perf flush control lives on the root overlay underneath the
        // full-screen reader. Close the reader before flushing, exactly as
        // the reader-open scenario does after each iteration.
        app.buttons["readerClose"].tap()
        _ = waitTile(app, "tile:\(volume1)", timeout: 5)
        flush(app)
        app.terminate()
    }
}
