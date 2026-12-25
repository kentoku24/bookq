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

    /// Wait until the turn probe (`-uitestTurnProbe`) shows `probe`.
    private func expectTurns(_ probe: String, within timeout: TimeInterval = 10,
                             file: StaticString = #filePath, line: UInt = #line) {
        let pager = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@ AND value CONTAINS %@", "readerPager", probe)).firstMatch
        app.assertExists(pager, within: timeout,
                         "\(String(describing: element("readerPager").value)) is not \(probe)",
                         file: file, line: line)
    }

    /// The switch in the reader's settings changes how the open book turns:
    /// sliding, paper, and sliding again. The probe tells one from the other.
    func testPaperSwitchChangesTheOpenBook() throws {
        app.terminate()
        UITestSupport.launch(app, extraArguments: ["-uitestTurnProbe"], paper: false)
        openVol1Reader()
        expectCounter("1 / 3")
        func switchPaper(to value: String, line: UInt = #line) {
            app.buttons["readerSettingsBtn"].tap()
            let row = app.switches["readerPrefPaperPageTurn"]
            app.assertExists(element("readerSettings"), within: 10, line: line)
            // Below the fold: the first swipe opens the sheet fully.
            for _ in 0..<5 where !(row.exists && row.isHittable) { app.swipeUp(velocity: .slow) }
            app.assertExists(row, within: 5, "no switch for the paper", line: line)
            row.switches.firstMatch.tap()
            let switched = app.switches.matching(NSPredicate(
                format: "identifier == %@ AND value == %@", "readerPrefPaperPageTurn", value)).firstMatch
            app.assertExists(switched, within: 5, "the switch did not move", line: line)
            app.buttons["readerSettingsDone"].tap()
            app.assertGone(element("readerSettings"), within: 10, line: line)
        }

        tap(atX: 0.15)
        expectCounter("2 / 3")
        expectTurns("paper:0、slid:1")
        switchPaper(to: "1")
        // Until the shaders are compiled the pages go on sliding.
        expectTurns("style:paper", within: 60)
        expectCounter("2 / 3")
        tap(atX: 0.15)
        expectCounter("3 / 3")
        expectTurns("paper:1、slid:2")
        // The finger has the paper too: a slow drag to the left turns back.
        let pager = element("readerPager")
        pager.coordinate(withNormalizedOffset: CGVector(dx: 0.60, dy: 0.5))
            .press(forDuration: 0.05,
                   thenDragTo: pager.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.5)),
                   withVelocity: 150, thenHoldForDuration: 0.4)
        expectCounter("2 / 3")
        switchPaper(to: "0")
        expectTurns("style:strip")
        // Back on page 1, where the next test resumes.
        tap(atX: 0.85)
        expectCounter("1 / 3")
        expectTurns("paper:1、slid:3")
    }

    /// Landscape: two pages side by side, and the sheet of paper between two
    /// spreads has a page on either face. Tap, tap back, and a finger all
    /// turn it.
    func testSpreadTurnsAsPaperInLandscape() throws {
        app.terminate()
        UITestSupport.launch(app, extraArguments: ["-uitestTurnProbe"], paper: true)
        openVol1Reader()
        expectTurns("style:paper", within: 60)
        expectCounter("1 / 3")
        XCUIDevice.shared.orientation = .landscapeLeft
        addTeardownBlock { XCUIDevice.shared.orientation = .portrait }
        let spread = app.buttons.matching(NSPredicate(
            format: "identifier == %@ AND value == %@", "readerSpreadToggle", "オン")).firstMatch
        app.assertExists(spread, within: 10, "landscape did not open the spread view")
        tap(atX: 0.15)
        expectCounter("3 / 3")
        tap(atX: 0.85)
        expectCounter("1 / 3")
        let pager = element("readerPager")
        pager.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.6))
            .press(forDuration: 0.05,
                   thenDragTo: pager.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.55)),
                   withVelocity: .slow, thenHoldForDuration: 0.3)
        expectCounter("3 / 3")
        // Back on page 1, where the next test resumes.
        tap(atX: 0.85)
        expectCounter("1 / 3")
        expectTurns("paper:3、slid:3")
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
}
