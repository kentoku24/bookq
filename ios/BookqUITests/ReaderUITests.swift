import XCTest

/// Reader UX tests — open a leaf work from the browse grid, turn pages
/// via the tap zones (web `zoneActionAt` parity: edge 30% zones follow
/// `tapForwardLeft`, default left = forward), then close back to browse.
///
/// The chrome (and with it `readerCounter`) is shown on open and hidden by
/// the first page turn, so every counter read goes through
/// `expectCounter`, which taps the centre to bring the chrome back when
/// it is hidden. Main-actor isolated: every XCUIElement API is.
@MainActor
final class ReaderUITests: XCTestCase {
    var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
        app = XCUIApplication()
        UITestSupport.launch(app)
    }

    private func tile(_ path: String) -> XCUIElement {
        app.buttons["tile:\(path)"]
    }

    /// Identifier lookup regardless of element type — sheets, overlays and
    /// grid cells surface as different XCUIElement types across OS
    /// releases.
    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private var counter: XCUIElement { app.staticTexts["readerCounter"] }

    private func tap(atX x: CGFloat) {
        app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.5)).tap()
    }

    /// Series → Series/vol1 → reader cover. Waits for the page counter
    /// so callers start from a settled reader (the chrome is shown on
    /// open).
    private func openVol1Reader() {
        app.assertExists(tile("Series"), within: 60)
        tile("Series").tap()
        app.assertExists(tile("Series/vol1"), within: 30)
        tile("Series/vol1").tap()
        app.assertExists(counter, within: 60, "reader never opened (counter missing)")
    }

    /// Wait until `readerCounter` reads `text`. Counter updates are async
    /// (page turn + observation), and a page turn hides the chrome: when
    /// the counter is gone, a centre tap shows it again (the toggle waits
    /// ~0.25 s for a possible double tap, so taps are spaced out). The
    /// match is one predicate query, so a counter fading out mid-read can
    /// never fail the lookup itself.
    ///
    /// On a loaded runner one query can outlast the whole timeout (a CI
    /// run spent 44 s on two lookups while the chrome was hidden): the
    /// deadline then passed right after the reveal, before anything read
    /// the counter it had shown. So the deadline only ends the polling;
    /// the counter is shown and read once more before failing.
    private func expectCounter(_ text: String, timeout: TimeInterval = 15,
                               file: StaticString = #filePath, line: UInt = #line) {
        let match = app.staticTexts.matching(NSPredicate(
            format: "identifier == %@ AND label == %@", "readerCounter", text)).firstMatch
        let deadline = Date().addingTimeInterval(timeout)
        var lastReveal = Date.distantPast
        func revealIfHidden() {
            if !counter.exists, Date().timeIntervalSince(lastReveal) > 2 {
                tap(atX: 0.5)
                lastReveal = Date()
            }
        }
        while Date() < deadline {
            if match.exists { return }
            revealIfHidden()
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        revealIfHidden()
        if match.waitForExistence(timeout: 5) { return }
        app.attachUIState()
        let shown = counter.exists ? "'\(counter.label)'" : "hidden"
        XCTFail("counter never became '\(text)' (was \(shown))", file: file, line: line)
    }

    func testReaderOpensAndTurnsPages() throws {
        openVol1Reader()
        expectCounter("1 / 3")

        // Left 30% zone = forward (tapForwardLeft default) → page 2. The
        // first page turn hides the chrome.
        tap(atX: 0.15)
        app.assertGone(counter, within: 10, "chrome did not hide on the first page turn")
        expectCounter("2 / 3")

        // Right 30% zone = back → page 1. Proves both directions work.
        tap(atX: 0.85)
        expectCounter("1 / 3")
    }

    /// A tap-zone turn slides to the next page instead of cutting to it, so
    /// the reader can see which way it went. The tap runs while its finger
    /// is still on the pager; gating the slide on `isTracking` made every
    /// tap turn an instant cut. `-uitestTurnProbe` makes the pager count
    /// slid turns in its accessibility value.
    func testTapTurnSlides() throws {
        app.terminate()
        UITestSupport.launch(app, extraArguments: ["-uitestTurnProbe"])
        openVol1Reader()
        expectCounter("1 / 3")
        tap(atX: 0.15)
        expectCounter("2 / 3")
        let slid = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@ AND value CONTAINS %@", "readerPager", "slid:1")).firstMatch
        app.assertExists(slid, within: 10, "the tap turn did not slide")
        // Back to page 1: the reading position syncs to the shared test
        // server, and the next test that opens vol1 would resume on page 2.
        tap(atX: 0.85)
        expectCounter("1 / 3")
    }

    /// Rapid taps on a turn zone turn one page per tap, even while the
    /// previous turn is still sliding, and every slide comes to rest on its
    /// page. The first turn runs at a third of its speed
    /// (`-uitestSlowFirstTurn`): XCUITest spaces its gestures ~0.4 s apart,
    /// about a whole turn, so this puts the second tap mid-slide. The
    /// second tap lasts 0.12 s and moves 2 pt, as a thumb's does.
    func testRapidTapsTurnOnePagePerTap() throws {
        app.terminate()
        UITestSupport.launch(app, extraArguments: ["-uitestTurnProbe", "-uitestSlowFirstTurn"])
        openVol1Reader()
        expectCounter("1 / 3")
        func rapidPair(atX x: CGFloat) {
            let spot = app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.5))
            spot.tap()
            spot.press(forDuration: 0.12, thenDragTo: spot.withOffset(CGVector(dx: 2, dy: 0)),
                       withVelocity: 40, thenHoldForDuration: 0)
        }
        // The pager whose probe reads `slid:` one of `counts`, as the last
        // part of its value. A predicate-matched element goes through
        // `waitForExistence`, which reads once more at its deadline.
        func pager(slid counts: [Int]) -> XCUIElement {
            let alternatives = counts.map(String.init).joined(separator: "|")
            return app.descendants(matching: .any).matching(NSPredicate(
                format: "identifier == %@ AND value MATCHES %@",
                "readerPager", ".*slid:(\(alternatives))")).firstMatch
        }
        func slidCount() -> Int? {
            let value = element("readerPager").value as? String ?? ""
            return value.components(separatedBy: "slid:").last.flatMap { Int($0) }
        }
        rapidPair(atX: 0.15)
        expectCounter("3 / 3")
        // The retargeted slide came to rest (it used to stop a pixel short):
        // slid:1. On a loaded runner the press can come after the slow
        // first slide has landed; then each turn slides on its own and
        // rests: slid:2. A slide that stops short counts nothing, so a
        // retarget that did not land still fails.
        app.assertExists(pager(slid: [1, 2]), within: 30,
                         "the first pair's slides did not come to rest (\(String(describing: element("readerPager").value)))")
        let first = try XCTUnwrap(slidCount())
        rapidPair(atX: 0.85)
        expectCounter("1 / 3")
        // One more if the second tap retargeted the slide, two if it
        // landed after it (at full speed, or with the slow first turn
        // still armed because the first pair never retargeted).
        app.assertExists(pager(slid: [first + 1, first + 2]), within: 30,
                         "the second pair's slides did not come to rest (\(String(describing: element("readerPager").value)))")
    }

    /// A turn past the last page brings up the end card, and its 閉じる
    /// closes the book. The pause is the card's own: it takes no tap that
    /// may still belong to the page turns (`TapBurstGuard`). ("Other" has
    /// one page, so its synced position is page 1 whatever happens here.)
    func testEndCardClosesTheBook() throws {
        app.assertExists(tile("Other"), within: 60)
        tile("Other").tap()
        app.assertExists(counter, within: 60, "reader never opened (counter missing)")
        tap(atX: 0.05)
        let close = app.buttons["readerEndCloseBtn"]
        app.assertExists(close, within: 10, "no end card after the last page")
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        close.tap()
        app.assertExists(tile("Other"), within: 15, "閉じる did not close the reader")
    }

    /// Web commit rule (`PagerStrip.releaseSpread`): a slow drag of about a
    /// fifth of the width — well short of the half page UIKit's own paging
    /// needs — turns the page, in manga order (finger to the right =
    /// forward). The hold before lifting takes the fling out of the
    /// release, so only the travel can decide.
    func testShortSlowDragTurnsThePage() throws {
        openVol1Reader()
        expectCounter("1 / 3")
        let pager = element("readerPager")
        app.assertExists(pager, within: 10, "pager missing")
        let from = pager.coordinate(withNormalizedOffset: CGVector(dx: 0.40, dy: 0.5))
        let forward = pager.coordinate(withNormalizedOffset: CGVector(dx: 0.60, dy: 0.5))
        from.press(forDuration: 0.05, thenDragTo: forward, withVelocity: 150,
                   thenHoldForDuration: 0.4)
        expectCounter("2 / 3")

        // And back: the same short drag to the left returns to page 1.
        let back = pager.coordinate(withNormalizedOffset: CGVector(dx: 0.40, dy: 0.5))
        forward.press(forDuration: 0.05, thenDragTo: back, withVelocity: 150,
                      thenHoldForDuration: 0.4)
        expectCounter("1 / 3")
    }

    func testReaderCloseReturnsToBrowse() throws {
        openVol1Reader()
        app.buttons["readerClose"].tap()
        // Dismiss is cover-local — no refetch — so a stuck cover and a
        // missing level are different bugs. Check them separately, and
        // give the restore the same headroom the other waits get.
        app.assertGone(app.buttons["readerClose"], within: 10,
                       "reader cover did not dismiss")
        app.assertExists(tile("Series/vol1"), within: 30,
                         "browse level did not restore after reader close")
    }

    func testReaderSettingsSheetOpensAndCloses() throws {
        openVol1Reader()
        app.buttons["readerSettingsBtn"].tap()
        let sheet = element("readerSettings")
        app.assertExists(sheet, within: 10, "reader settings sheet did not open")
        app.buttons["readerSettingsDone"].tap()
        app.assertGone(sheet, within: 10, "reader settings sheet did not close")
        // Back on the reader, still on the first page.
        expectCounter("1 / 3")
    }

    /// Review DC_kwDOU81-HM4BOHJA reported that a pinch-out from 1× does
    /// not zoom. A real two-finger pinch must zoom the spread; the pager
    /// announces "拡大中" in its accessibility value while zoomed.
    func testPinchOutFromOneZooms() throws {
        openVol1Reader()
        let pager = element("readerPager")
        app.assertExists(pager, within: 10, "pager missing")
        XCTAssertFalse((pager.value as? String ?? "").contains("拡大中"))
        pager.pinch(withScale: 2.5, velocity: 2)
        let zoomed = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@ AND value CONTAINS %@", "readerPager", "拡大中")).firstMatch
        app.assertExists(zoomed, within: 10, "pinch-out did not zoom")
    }

    /// Pinch-in from 1× opens the overview and moves no page. The chrome is
    /// hidden first: a pinch-in starts with the fingers far apart, and a
    /// finger that lands on the scrubber drags it instead (that is what an
    /// app-wide XCUITest pinch did here).
    func testPinchInOpensOverview() throws {
        openVol1Reader()
        expectCounter("1 / 3")
        tap(atX: 0.15)
        app.assertGone(counter, within: 10, "chrome did not hide on the first page turn")
        element("readerPager").pinch(withScale: 0.4, velocity: -2)
        let overview = element("readerOverview")
        app.assertExists(overview, within: 10, "pinch-in did not open the overview")
        XCTAssertTrue(element("overviewCell:1").isSelected, "the pinch moved the page")
        app.buttons["overviewClose"].tap()
        app.assertGone(overview, within: 10, "overview did not close")
        expectCounter("2 / 3")
    }

    func testOverviewJumpsToPage() throws {
        openVol1Reader()
        expectCounter("1 / 3")
        app.buttons["readerOverviewBtn"].tap()
        let overview = element("readerOverview")
        app.assertExists(overview, within: 10, "page overview did not open")
        let cell = element("overviewCell:2")
        app.assertExists(cell, within: 10, "overview cell for page 3 missing")
        cell.tap()
        app.assertGone(overview, within: 10, "overview did not close after a jump")
        expectCounter("3 / 3")
    }

    /// Landscape single page shows the neighbours in the margins; a tap on
    /// one goes to it (main's "tap the page you see"). Part of each margin
    /// lies in the centre zone (frac 0.30–0.35 here), where the tap only
    /// toggled the chrome.
    func testTapOnAPeekingNeighbourGoesToIt() throws {
        openVol1Reader()
        expectCounter("1 / 3")
        XCUIDevice.shared.orientation = .landscapeLeft
        addTeardownBlock { XCUIDevice.shared.orientation = .portrait }
        expectCounter("1 / 3")
        let spread = app.buttons["readerSpreadToggle"]
        app.assertExists(spread, within: 10, "landscape rail missing")
        if (spread.value as? String) == "オン" { spread.tap() }
        let single = app.buttons.matching(NSPredicate(
            format: "identifier == %@ AND value == %@", "readerSpreadToggle", "オフ")).firstMatch
        app.assertExists(single, within: 10, "spread view did not turn off")
        // The page (2:3) is ~35% of the width, centred: frac 0.32 is the
        // left margin — the next page in a right-to-left book.
        tap(atX: 0.32)
        expectCounter("2 / 3")
        // And the right margin is the previous page; back to page 1 so the
        // next test resumes there.
        tap(atX: 0.68)
        expectCounter("1 / 3")
    }

    /// A hardware keyboard's G opens and closes the overview with Shift
    /// too (capital G), as main and the web read the key — only the bare
    /// g did.
    func testShiftGTogglesOverview() throws {
        openVol1Reader()
        expectCounter("1 / 3")
        app.typeKey("g", modifierFlags: .shift)
        let overview = element("readerOverview")
        app.assertExists(overview, within: 10, "Shift+G did not open the overview")
        app.typeKey("g", modifierFlags: .shift)
        app.assertGone(overview, within: 10, "Shift+G did not close the overview")
    }

    // MARK: - Bottom panel (#778)

    private var panel: XCUIElement { element("readerPanel") }

    /// New-panel tests start after a clean relaunch: terminate, wipe the
    /// server's reading positions, launch again. Teardown resets the
    /// orientation to portrait and wipes the server positions once more.
    private func launchFresh(extraArguments: [String] = []) async throws {
        app.terminate()
        try await Server.forget()
        UITestSupport.launch(app, extraArguments: extraArguments)
        addTeardownBlock { XCUIDevice.shared.orientation = .portrait }
        addTeardownBlock { try await Server.forget() }
    }

    private func waitForOrientation(landscape: Bool, timeout: TimeInterval = 10,
                                    file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let frame = app.frame
            if (frame.width > frame.height) == landscape { break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        let frame = app.frame
        XCTAssertEqual(frame.width > frame.height, landscape,
                       "orientation did not change", file: file, line: line)
        // Let the first layout pass after the rotation settle.
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
    }

    private func readerButtons() -> [XCUIElement] {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "reader"))
            .allElementsBoundByIndex
    }

    private func frame(_ inner: CGRect, isInside outer: CGRect,
                       tolerance: CGFloat = 1) -> Bool {
        inner.minX >= outer.minX - tolerance && inner.maxX <= outer.maxX + tolerance
            && inner.minY >= outer.minY - tolerance && inner.maxY <= outer.maxY + tolerance
    }

    private func assertNoOverlap(_ elements: [XCUIElement], tolerance: CGFloat = 1,
                                 file: StaticString = #filePath, line: UInt = #line) {
        for i in elements.indices {
            for j in elements.indices where j > i {
                let width = min(elements[i].frame.maxX, elements[j].frame.maxX)
                    - max(elements[i].frame.minX, elements[j].frame.minX)
                let height = min(elements[i].frame.maxY, elements[j].frame.maxY)
                    - max(elements[i].frame.minY, elements[j].frame.minY)
                XCTAssertFalse(width > tolerance && height > tolerance,
                               "\(elements[i].identifier) overlaps \(elements[j].identifier)",
                               file: file, line: line)
            }
        }
    }

    private func assertPanelLayout(landscape: Bool, required: [String],
                                   file: StaticString = #filePath, line: UInt = #line) {
        let panelElement = panel
        app.assertExists(panelElement, within: 10, "readerPanel missing",
                         file: file, line: line)
        let screenFrame = app.frame
        let panelFrame = panelElement.frame
        let buttons = readerButtons()
        let identifiers = Set(buttons.map(\.identifier))
        for id in required {
            XCTAssertTrue(identifiers.contains(id),
                          "required button \(id) missing (have \(identifiers.sorted()))",
                          file: file, line: line)
        }
        XCTAssertFalse(buttons.isEmpty, "no reader buttons found", file: file, line: line)
        for button in buttons {
            let id = button.identifier
            let f = button.frame
            XCTAssertTrue(button.isHittable, "\(id) is not hittable", file: file, line: line)
            XCTAssertGreaterThanOrEqual(f.width, 44, "\(id) too narrow: \(f)", file: file, line: line)
            XCTAssertGreaterThanOrEqual(f.height, 44, "\(id) too short: \(f)", file: file, line: line)
            XCTAssertTrue(frame(f, isInside: screenFrame), "\(id) \(f) is outside the screen",
                          file: file, line: line)
            XCTAssertTrue(frame(f, isInside: panelFrame),
                          "\(id) \(f) is outside readerPanel \(panelFrame)",
                          file: file, line: line)
            let limit = (landscape ? 0.5 : 0.6) * screenFrame.height
            XCTAssertGreaterThanOrEqual(f.midY, limit,
                                        "\(id) midY \(f.midY) is above \(limit)",
                                        file: file, line: line)
        }
        assertNoOverlap(buttons, file: file, line: line)
        for id in ["readerCounter", "readerSlider", "readerTitle"] {
            let matches = app.descendants(matching: .any).matching(identifier: id)
            XCTAssertEqual(matches.count, 1, "\(id) count", file: file, line: line)
            let item = matches.firstMatch
            XCTAssertTrue(item.exists, "\(id) missing", file: file, line: line)
            XCTAssertTrue(frame(item.frame, isInside: panelFrame),
                          "\(id) \(item.frame) is outside readerPanel \(panelFrame)",
                          file: file, line: line)
        }
        let limit = (landscape ? 0.6 : 0.65) * screenFrame.height
        XCTAssertGreaterThanOrEqual(panelFrame.minY, limit,
                                    "readerPanel top \(panelFrame.minY) is above \(limit)",
                                    file: file, line: line)
    }

    func testControlsStayAtBottomInPortraitAndLandscape() async throws {
        try await launchFresh()
        openVol1Reader()
        expectCounter("1 / 3")

        let portraitRequired = ["readerClose", "readerOverviewBtn", "readerSettingsBtn"]
        let landscapeRequired = portraitRequired + ["readerSpreadToggle", "readerOffsetToggle"]
        assertPanelLayout(landscape: false, required: portraitRequired)
        XCTAssertFalse(element("readerSpreadToggle").exists,
                       "portrait panel should not show the spread toggle")
        XCTAssertFalse(element("readerOffsetToggle").exists,
                       "portrait panel should not show the cover-solo toggle")

        // Tapping an empty spot inside the panel — 4 pt from its left edge,
        // at the button row's height — must do nothing. Falling through
        // would hit the pager's left 30% turn zone and show "2 / 3".
        let screenFrame = app.frame
        let panelFrame = panel.frame
        let closeFrame = app.buttons["readerClose"].frame
        app.coordinate(withNormalizedOffset: CGVector(
            dx: (panelFrame.minX + 4) / screenFrame.width,
            dy: closeFrame.midY / screenFrame.height)).tap()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertTrue(panel.exists, "panel disappeared after tapping an empty spot")
        let stillFirst = app.staticTexts.matching(NSPredicate(
            format: "identifier == %@ AND label == %@", "readerCounter", "1 / 3")).firstMatch
        app.assertExists(stillFirst, within: 2, "tap on empty panel spot turned the page")

        // Turn to the last page, then repeat the layout checks in portrait,
        // landscape and portrait again.
        tap(atX: 0.15)
        tap(atX: 0.15)
        tap(atX: 0.5)
        expectCounter("3 / 3")
        assertPanelLayout(landscape: false, required: portraitRequired)

        XCUIDevice.shared.orientation = .landscapeLeft
        waitForOrientation(landscape: true)
        expectCounter("3 / 3")
        assertPanelLayout(landscape: true, required: landscapeRequired)

        XCUIDevice.shared.orientation = .portrait
        waitForOrientation(landscape: false)
        expectCounter("3 / 3")
        assertPanelLayout(landscape: false, required: portraitRequired)
    }

    func testChapterButtonsAndCoverToggleWorkFromThePanel() async throws {
        try await launchFresh()
        app.assertExists(tile("Series"), within: 60)
        tile("Series").tap()
        let xChapters = tile("Series/x-chapters")
        app.assertExists(xChapters, within: 30)
        xChapters.tap()
        let a = tile("Series/x-chapters/a")
        app.assertExists(a, within: 30)
        a.tap()
        app.assertExists(counter, within: 60, "reader never opened (counter missing)")
        expectCounter("1 / 4")

        let next = app.buttons["readerNextChapterBtn"]
        let previous = app.buttons["readerPrevChapterBtn"]
        app.assertExists(next, within: 10, "next chapter button missing")
        app.assertExists(previous, within: 10, "previous chapter button missing")
        next.tap()
        expectCounter("1 / 2")
        previous.tap()
        expectCounter("1 / 4")

        XCUIDevice.shared.orientation = .landscapeLeft
        waitForOrientation(landscape: true)
        expectCounter("1 / 4")
        app.assertExists(next, within: 10, "next chapter button missing in landscape")
        app.assertExists(previous, within: 10, "previous chapter button missing in landscape")
        XCTAssertTrue(next.isHittable, "next chapter button not hittable in landscape")
        XCTAssertTrue(previous.isHittable, "previous chapter button not hittable in landscape")
        next.tap()
        expectCounter("1 / 2")
        previous.tap()
        expectCounter("1 / 4")

        let offset = app.buttons["readerOffsetToggle"]
        app.assertExists(offset, within: 10, "cover-solo toggle missing in landscape")
        XCTAssertEqual(offset.value as? String, "オフ")
        offset.tap()
        let on = app.buttons.matching(NSPredicate(
            format: "identifier == %@ AND value == %@", "readerOffsetToggle", "オン")).firstMatch
        app.assertExists(on, within: 10, "cover-solo toggle did not switch on")
    }

    func testControlsFitAtTheLargestTextSize() async throws {
        try await launchFresh(extraArguments: [
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
        ])
        openVol1Reader()
        expectCounter("1 / 3")

        let portraitRequired = ["readerClose", "readerOverviewBtn", "readerSettingsBtn"]
        let landscapeRequired = portraitRequired + ["readerSpreadToggle", "readerOffsetToggle"]
        assertPanelLayout(landscape: false, required: portraitRequired)

        XCUIDevice.shared.orientation = .landscapeLeft
        waitForOrientation(landscape: true)
        expectCounter("1 / 3")
        assertPanelLayout(landscape: true, required: landscapeRequired)

        XCUIDevice.shared.orientation = .portrait
        waitForOrientation(landscape: false)
        expectCounter("1 / 3")
        assertPanelLayout(landscape: false, required: portraitRequired)
    }
}
