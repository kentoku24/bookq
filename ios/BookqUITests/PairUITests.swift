import XCTest

/// Two devices reading one book on the real TEST_MODE server: turns, the
/// leader closing and returning, a follower going black and reading alone
/// on their own shelf, and the pair surviving a dead line and a relaunch.
@MainActor
final class PairUITests: XCTestCase {
    private let app = XCUIApplication()
    private var others: [OtherDevice] = []

    override func setUp() async throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        try await Server.forget()
        try? await Server.setHidden("Other", hidden: false)
    }

    override func tearDown() async throws {
        for other in others { other.leave() }
        try? await Task.sleep(for: .milliseconds(400))
        // The hidden list and pair seats stay on the server: put Other back
        // for the next test and wipe the reading positions.
        try? await Server.setHidden("Other", hidden: false)
        try await Server.forget()
    }

    // MARK: - Helpers

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier)
            .firstMatch
    }

    private func openPairSheet() {
        let button = app.buttons["pairBtn"].firstMatch
        app.assertExists(button, within: 60, "pairBtn missing")
        button.tap()
        app.assertExists(app.buttons["コードを発行する"].firstMatch, within: 10,
                         "pair sheet did not open")
    }

    /// Async on purpose: the leader-side OtherDevice lives in this test
    /// process, so it must get main-actor turns to approve the join.
    private func waitPairSheetGone() async {
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            let present = app.navigationBars["ペアリング"].exists ||
                app.buttons["コードを発行する"].exists ||
                app.buttons["参加する"].exists ||
                app.buttons["ペアを解除"].exists ||
                app.textFields["6桁のコード"].exists
            if !present { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
        app.attachUIState()
        XCTFail("pair sheet did not close")
    }

    private func issueCode() async -> String {
        openPairSheet()
        let issue = app.buttons["コードを発行する"].firstMatch
        app.assertExists(issue, within: 10)
        issue.tap()
        let codeEl = element("pairCode")
        app.assertExists(codeEl, within: 15, "pairCode did not appear")
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            let digits = codeEl.label.filter(\.isNumber)
            if digits.count == 6 { return digits }
            try? await Task.sleep(for: .milliseconds(100))
        }
        app.attachUIState()
        XCTFail("pair code never became six digits: '\(codeEl.label)'")
        return ""
    }

    private func join(code: String) {
        openPairSheet()
        let field = app.textFields["6桁のコード"].firstMatch
        app.assertExists(field, within: 10, "join code field missing")
        app.typeTextReliably(code, into: field)
        let join = app.buttons["参加する"].firstMatch
        app.assertExists(join, within: 10)
        join.tap()
    }

    private func selectWork(_ path: String) {
        let series = app.buttons["tile:Series"].firstMatch
        app.assertExists(series, within: 60, "Series tile missing")
        if path.hasPrefix("Series/") {
            series.tap()
            let leaf = app.buttons["tile:\(path)"].firstMatch
            app.assertExists(leaf, within: 30, "\(path) tile missing")
            leaf.tap()
        } else {
            app.buttons["tile:\(path)"].firstMatch.tap()
        }
    }

    private func expectPairPage(_ prefix: String, timeout: TimeInterval = 20,
                                file: StaticString = #filePath,
                                line: UInt = #line) async {
        let page = element("pairPage")
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if page.exists, let value = page.value as? String,
               value.hasPrefix(prefix) {
                return
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        app.attachUIState()
        let value = page.exists ? (page.value as? String ?? "-") : "missing"
        XCTFail("pairPage never became '\(prefix)…' (was \(value))",
                file: file, line: line)
    }

    private func expectReaderCounter(_ text: String, timeout: TimeInterval = 60,
                                     file: StaticString = #filePath,
                                     line: UInt = #line) async {
        let counter = app.staticTexts["readerCounter"].firstMatch
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if counter.exists, counter.label == text { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
        app.attachUIState()
        XCTFail("readerCounter never read '\(text)' (was '\(counter.exists ? counter.label : "missing")')",
                file: file, line: line)
    }

    // MARK: - C28, C29, C31

    func testTwoDevicesTurnCloseAndComeBack() async throws {
        UITestSupport.launch(app)
        let code = await issueCode()
        let other = try await OtherDevice(joining: code)
        others.append(other)
        await waitPairSheetGone()
        // The leader is on the shelf, with no shared book yet.
        app.assertExists(app.buttons["pairBanner"].firstMatch, within: 15)

        selectWork("Series/vol1")
        await expectPairPage("1 / ")
        let ready = await other.sees { $0.phase == "reading" }
        XCTAssertTrue(ready, "the pair never reached reading")
        let firstSpread = other.spread
        // Left edge zone = next page for the leader.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5)).tap()
        await expectPairPage("2 / ")
        let turned = await other.sees { $0.spread != firstSpread }
        XCTAssertTrue(turned, "the other device's spread did not turn")
        other.turn(-1)
        await expectPairPage("1 / ")

        // Close the reader: the shelf line says selecting; pressing it
        // returns to the same book's spread.
        let close = element("pairClose")
        app.assertExists(close, within: 15, "pairClose missing")
        close.tap()
        let banner = app.buttons["pairBanner"].firstMatch
        app.assertLabel("pairBanner", in: app.buttons,
                        equals: "ペア中: 次の作品を選ぶか、ここから戻る",
                        within: 15,
                        "shelf pair line did not say selecting: '\(banner.exists ? banner.label : "-")'")
        banner.tap()
        await expectPairPage("1 / ")
    }

    // MARK: - C5, C15

    func testThePairOutlivesTheOtherLineAndARelaunch() async throws {
        UITestSupport.launch(app)
        let code = await issueCode()
        let other = try await OtherDevice(joining: code)
        others.append(other)
        await waitPairSheetGone()
        app.assertExists(app.buttons["pairBanner"].firstMatch, within: 15)

        selectWork("Series/vol1")
        await expectPairPage("1 / ")
        let ready = await other.sees { $0.phase == "reading" }
        XCTAssertTrue(ready, "the pair never reached reading")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5)).tap()
        await expectPairPage("2 / ")

        // The other device's line goes away; the leader keeps the page.
        other.cut()
        try await Task.sleep(for: .seconds(10))
        await expectPairPage("2 / ")

        // It comes back with RESUME and turns back one spread.
        try await other.resume()
        other.turn(-1)
        await expectPairPage("1 / ", timeout: 20)

        // Kill and relaunch the app (keeping the device's data): the seat
        // resumes within 30s and turns still reach the other device.
        app.terminate()
        UITestSupport.launch(app, reset: false)
        await expectPairPage("1 / ", timeout: 30)
        let resumed = await other.sees { $0.phase == "reading" }
        XCTAssertTrue(resumed, "the resumed pair never reached reading")
        let before = other.spread
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5)).tap()
        let moved = await other.sees { $0.spread != before }
        XCTAssertTrue(moved, "a turn after relaunch did not reach the other device")
    }

    // MARK: - C1, C2, C3, C23, C27

    func testAFollowerGoesDarkAndReadsAlone() async throws {
        try await Server.setHidden("Other", hidden: true)
        UITestSupport.launch(app)
        app.assertExists(app.buttons["tile:Series"].firstMatch, within: 60,
                         "Series not shown after hide")

        // The other device is the leader; the app joins as follower.
        let other = try await OtherDevice.leader()
        others.append(other)
        let code = try XCTUnwrap(other.code)
        join(code: code)
        await waitPairSheetGone()

        try await other.openWork(folder: "Series/vol1", page: "p00.jpg")
        await expectPairPage("1 / ", timeout: 20)

        // The leader's line is cut: the follower's screen goes black with
        // no page, close control or text, and taps do nothing.
        other.cut()
        let blackout = element("pairBlackout")
        app.assertExists(blackout, within: 20, "follower did not go black")
        XCTAssertFalse(element("pairPage").exists)
        XCTAssertFalse(element("pairClose").exists)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5)).tap()
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        try await Task.sleep(for: .seconds(1))
        XCTAssertTrue(blackout.exists, "the dark screen is not interactable")
        XCTAssertFalse(element("pairPage").exists)

        // The leader RESUME returns the page.
        try await other.resume()
        await expectPairPage("1 / ", timeout: 20)

        // Sharing a hidden work shows only the refusal and no work name.
        try await other.openWork(folder: "Other", page: "p00.jpg")
        let message = app.staticTexts["この端末では開けない作品です"].firstMatch
        app.assertExists(message, within: 20,
                         "hidden shared book did not show the refusal")
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(
            format: "label CONTAINS %@", "Other")).firstMatch.exists,
                       "hidden work name appeared on the paired screen")
        XCTAssertFalse(app.buttons.matching(NSPredicate(
            format: "label CONTAINS %@", "Other")).firstMatch.exists)

        // Closing the refusal leaves the shelf: the follower picks a work
        // alone; the other device's book stays what it was.
        let close = element("pairClose")
        app.assertExists(close, within: 10)
        close.tap()
        app.assertGone(message, within: 15)
        let epochBefore = other.workEpoch
        let spreadBefore = other.spread

        app.assertExists(app.buttons["tile:Series"].firstMatch, within: 20)
        selectWork("Series/vol1")
        await expectReaderCounter("1 / 3")
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(other.workEpoch, epochBefore,
                       "the follower's solo read changed the pair's book")
        XCTAssertEqual(other.spread, spreadBefore)
        XCTAssertEqual(other.phase, "reading")
    }
}
