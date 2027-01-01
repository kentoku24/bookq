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

    /// Wait until `readerCounter` reads one of `texts`. Counter updates are async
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
    private func expectCounter(_ texts: String..., timeout: TimeInterval = 15,
                               file: StaticString = #filePath, line: UInt = #line) {
        let match = app.staticTexts.matching(NSPredicate(
            format: "identifier == %@ AND label IN %@", "readerCounter", texts)).firstMatch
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
        XCTFail("counter never became '\(texts.joined(separator: "' or '"))' (was \(shown))", file: file, line: line)
    }

    /// Starts over with no reading position and no bookmark on the device or
    /// the server, and leaves none behind: these tests turn pages and rotate,
    /// and the next one expects to open its book upright on page 1.
    private func startOver(extraArguments: [String] = []) throws {
        app.terminate()
        try forgetReading()
        addTeardownBlock {
            MainActor.assumeIsolated {
                XCUIDevice.shared.orientation = .portrait
                self.app.terminate()
                try? self.forgetReading()
            }
        }
        UITestSupport.launch(app, extraArguments: extraArguments)
    }

    private func forgetReading() throws {
        try fromServer("the server forgot every position and note") {
            try await Server.forget()
            try await Server.forgetNotes()
        }
    }

    /// Turns the device and waits until the reader shows the controls of
    /// that orientation.
    private func rotate(to orientation: UIDeviceOrientation) {
        XCUIDevice.shared.orientation = orientation
        let spread = app.buttons["readerSpreadToggle"]
        if orientation.isLandscape {
            app.assertExists(spread, within: 15, "no landscape controls after the turn")
        } else {
            app.assertGone(spread, within: 15, "landscape controls left after the turn")
        }
    }

    /// The panel and everything on it, where the thumb is: inside the
    /// panel, clear of each other, and low enough on the screen.
    private func checkPanel(landscape: Bool, shows expected: [String],
                            file: StaticString = #filePath, line: UInt = #line) {
        let screen = app.frame
        XCTAssertEqual(screen.width > screen.height, landscape, file: file, line: line)
        let panel = element("readerPanel")
        app.assertExists(panel, within: 10, "no panel", file: file, line: line)
        let bounds = panel.frame.insetBy(dx: -0.5, dy: -0.5)
        XCTAssertGreaterThanOrEqual(panel.frame.minY / screen.height, landscape ? 0.6 : 0.65,
                                    "the panel covers the page", file: file, line: line)

        let buttons = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'reader'"))
            .allElementsBoundByIndex.map { (id: $0.identifier, frame: $0.frame, isHittable: $0.isHittable) }
        for id in expected {
            XCTAssertTrue(buttons.contains { $0.id == id }, "\(id) missing from \(buttons.map(\.id))",
                          file: file, line: line)
        }
        for (i, button) in buttons.enumerated() {
            let what = "\(button.id) at \(button.frame), panel \(panel.frame), screen \(screen)"
            XCTAssertTrue(button.isHittable, "cannot be pressed: \(what)", file: file, line: line)
            XCTAssertTrue(screen.contains(button.frame), "off screen: \(what)", file: file, line: line)
            XCTAssertTrue(bounds.contains(button.frame), "outside: \(what)", file: file, line: line)
            XCTAssertGreaterThanOrEqual(button.frame.midY / screen.height, landscape ? 0.5 : 0.6,
                                        "out of reach: \(what)", file: file, line: line)
            for other in buttons[(i + 1)...] {
                let shared = button.frame.intersection(other.frame)
                XCTAssertTrue(shared.isNull || min(shared.width, shared.height) <= 1,
                              "\(other.id) at \(other.frame) overlaps \(what)", file: file, line: line)
            }
        }
        for id in ["readerCounter", "readerSlider", "readerTitle"] {
            let found = app.descendants(matching: .any).matching(identifier: id)
            XCTAssertEqual(found.count, 1, "\(id) on screen", file: file, line: line)
            XCTAssertTrue(bounds.contains(found.firstMatch.frame),
                          "\(id) at \(found.firstMatch.frame) outside \(panel.frame)",
                          file: file, line: line)
        }
    }

    private static let portraitButtons = ["readerClose", "readerOverviewBtn", "readerSettingsBtn"]
    private static let landscapeButtons = portraitButtons + ["readerSpreadToggle", "readerPairsBtn"]

    /// Every control sits in the one panel at the bottom, whichever way the
    /// device is held and however often it was turned. A touch between the
    /// buttons does nothing: it lies in the left turn zone, so one that fell
    /// through would turn to page 2.
    func testControlsStayAtBottomInPortraitAndLandscape() throws {
        try startOver()
        openVol1Reader()
        expectCounter("1 / 3")
        checkPanel(landscape: false, shows: Self.portraitButtons)

        let panel = element("readerPanel")
        let row = app.buttons["readerClose"].frame.midY - panel.frame.minY
        panel.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: 4, dy: row)).tap()
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertTrue(panel.exists, "a touch beside the buttons closed the panel")
        XCTAssertEqual(counter.label, "1 / 3")

        // Which pages face each other is settled once the server has looked
        // at the book: the cover alone, then page 2 with page 3.
        rotate(to: .landscapeLeft)
        expectCounter("1 / 3")
        checkPanel(landscape: true, shows: Self.landscapeButtons)
        let pairs = app.buttons["readerPairsBtn"]
        pairs.tap()
        expectPair("1ページだけ")
        pairs.tap()
        app.assertGone(app.buttons["1ページだけ"], within: 10, "the choices stayed open")
        rotate(to: .portrait)
        expectCounter("1 / 3")

        tap(atX: 0.15)
        expectCounter("2 / 3")
        checkPanel(landscape: false, shows: Self.portraitButtons)
        rotate(to: .landscapeLeft)
        expectCounter("2 / 3")
        checkPanel(landscape: true, shows: Self.landscapeButtons)
        rotate(to: .portrait)
        expectCounter("2 / 3")
        checkPanel(landscape: false, shows: Self.portraitButtons)
    }

    /// Waits until 見開きの組み says that these pages are on screen.
    private func expectPair(_ label: String, file: StaticString = #filePath, line: UInt = #line) {
        let current = app.buttons.matching(NSPredicate(
            format: "label == %@ AND selected == YES", label)).firstMatch
        app.assertExists(current, within: 10, "\(label) is not the current pair",
                         file: file, line: line)
    }

    /// One correction lasts, and one button takes it back.
    func testPairCorrectionSurvivesRelaunchAndCanBeUndone() throws {
        let pairs = app.buttons["readerPairsBtn"]
        let alone = "1ページだけ", together = "1ページと2ページを組む"
        let undo = app.buttons["この巻の直しをすべて取り消す"]
        try startOver()
        openVol1Reader()
        rotate(to: .landscapeLeft)
        pairs.tap()
        expectPair(alone)
        XCTAssertTrue(app.buttons[together].exists)
        XCTAssertFalse(app.buttons[together].isSelected)
        XCTAssertFalse(undo.exists)

        app.buttons[together].tap()
        expectPair(together)
        app.assertExists(undo, within: 10)

        app.terminate()
        UITestSupport.launch(app, reset: false)
        // The app may come up in the book that was being read.
        if !counter.waitForExistence(timeout: 20) { openVol1Reader() }
        rotate(to: .landscapeLeft)
        app.assertGone(app.buttons[together], within: 5, "the choices were open")
        // From the one drawer straight to the other.
        let paper = app.segmentedControls["readerPaper"]
        app.buttons["readerLightBtn"].tap()
        app.assertExists(paper, within: 10)
        XCTAssertFalse(app.buttons[together].exists)
        pairs.tap()
        expectPair(together)
        XCTAssertFalse(paper.exists)

        undo.tap()
        expectPair(alone)
        app.assertGone(undo, within: 10, "there is nothing left to take back")
        pairs.tap()
        app.assertGone(app.buttons[alone], within: 10, "the choices stayed open")
        XCTAssertFalse(app.buttons[together].exists)
    }

    /// The chapter jumps work from the panel upright and on the side, where
    /// a phone had none before.
    func testChapterButtonsAndCoverToggleWorkFromThePanel() throws {
        try startOver()
        for path in ["Series", "Series/x-chapters", "Series/x-chapters/a"] {
            app.assertExists(tile(path), within: 60)
            tile(path).tap()
        }
        app.assertExists(counter, within: 60, "reader never opened (counter missing)")
        expectCounter("1 / 4")

        let next = app.buttons["readerNextChapterBtn"], previous = app.buttons["readerPrevChapterBtn"]
        let title = element("readerTitle")
        func jumpThereAndBack() {
            XCTAssertTrue(next.isHittable)
            XCTAssertTrue(previous.isHittable)
            next.tap()
            expectCounter("1 / 2")
            XCTAssertTrue(title.label.hasSuffix("b"), title.label)
            previous.tap()
            expectCounter("1 / 4")
            XCTAssertTrue(title.label.hasSuffix("a"), title.label)
        }
        jumpThereAndBack()
        rotate(to: .landscapeLeft)
        expectCounter("1 / 4")
        jumpThereAndBack()
    }

    /// The panel's text grows with the setting only up to a point, and the
    /// chapter buttons drop their words: their size is the one that would
    /// follow the text.
    func testControlsFitAtTheLargestTextSize() throws {
        let title = element("readerTitle")
        openVol1Reader()
        let usualHeight = title.frame.height
        try startOver(extraArguments: [
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
        ])
        app.assertExists(tile("Series"), within: 60)
        tile("Series").tap()
        // The header of the series fills the screen at this size.
        let open = app.buttons["seriesPrimaryBtn"]
        app.assertExists(open, within: 30)
        open.tap()
        app.assertExists(counter, within: 60, "reader never opened (counter missing)")
        expectCounter("1 / 3")
        XCTAssertGreaterThan(title.frame.height, usualHeight * 1.2, "the text did not grow")
        checkPanel(landscape: false, shows: Self.portraitButtons)
        rotate(to: .landscapeLeft)
        checkPanel(landscape: true, shows: Self.landscapeButtons)

        rotate(to: .portrait)
        app.buttons["readerClose"].tap()
        app.assertGone(counter, within: 10, "reader cover did not dismiss")
        let chapters = tile("Series/x-chapters")
        for _ in 0..<15 where !(chapters.exists && chapters.isHittable) { app.swipeUp() }
        app.assertExists(chapters, within: 10)
        chapters.tap()
        app.assertGone(chapters, within: 15, "the level of the chapters did not open")
        app.assertExists(open, within: 30)
        open.tap()
        app.assertExists(counter, within: 60, "reader never opened (counter missing)")
        expectCounter("1 / 4")
        let jumps = ["readerPrevChapterBtn", "readerNextChapterBtn"]
        func checkArrows() {
            for id in jumps { XCTAssertEqual(app.buttons[id].frame.width, 44, accuracy: 0.5, id) }
        }
        checkPanel(landscape: false, shows: Self.portraitButtons + jumps)
        checkArrows()
        rotate(to: .landscapeLeft)
        checkPanel(landscape: true, shows: Self.landscapeButtons + jumps)
        checkArrows()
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

    /// The app leaves the screen and comes back: it asks the server what
    /// other devices have read and noted since.
    private func leaveAndReturn(meanwhile: () throws -> Void = {}) throws {
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 15)
                      || app.state == .runningBackgroundSuspended)
        try meanwhile()
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15))
    }

    /// Starts over on a server nobody has read on, opens vol1 and turns to
    /// its second page; returns once the server has it.
    private func readVol1ToPage2() throws {
        app.terminate()
        try fromServer("forget") { try await Server.forget() }
        UITestSupport.launch(app)
        openVol1Reader()
        expectCounter("1 / 3")
        tap(atX: 0.15)
        expectCounter("2 / 3")
        let arrived = try fromServer("vol1 page 2", within: 50) {
            try await Server.waits("Series/vol1", for: 1)
        }
        XCTAssertTrue(arrived, "the page never reached the server")
    }

    /// The 札 or the way back, once it takes a tap: not in its first half
    /// second (`TapBurstGuard`).
    private func offer(_ identifier: String, reads label: String, within timeout: TimeInterval,
                       file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        app.assertLabel(identifier, in: app.buttons, equals: label, within: timeout,
                        file: file, line: line)
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        return element(identifier)
    }

    /// Another device read on in the same book: the page on screen stays,
    /// and a tap on the 札 goes there.
    func testAnotherDevicesPageIsOfferedNotTaken() throws {
        try readVol1ToPage2()
        try fromServer("put vol1") { try await Server.put("Series/vol1", page: 2, of: 3) }
        try leaveAndReturn()
        let elsewhere = offer("readerElsewhere", reads: "別の端末の続き: vol1 3ページへ", within: 30)
        expectCounter("2 / 3")
        // The way back comes up where the second tap lands.
        elsewhere.doubleTap()
        expectCounter("3 / 3")
        let back = offer("readerReturn", reads: "vol1 2ページへ戻る", within: 10)
        XCTAssertEqual(counter.label, "3 / 3", "the second tap led back")
        back.tap()
        expectCounter("2 / 3")
        // The next test must not open vol1 where this one left it.
        app.terminate()
        try fromServer("forget") { try await Server.forget() }
    }

    /// The 札 keeps to the top and the controls to the bottom, at any text
    /// size and whichever way the device is held.
    func testTheOfferStaysClearOfTheControlsAtTheLargestTextSize() throws {
        try startOver(extraArguments: [
            "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
        ])
        app.assertExists(tile("Series"), within: 60)
        tile("Series").tap()
        let open = app.buttons["seriesPrimaryBtn"]
        app.assertExists(open, within: 30)
        open.tap()
        expectCounter("1 / 3", timeout: 60)
        // Not before: leaving records the page just opened, as the newest.
        try leaveAndReturn {
            try fromServer("put Other") { try await Server.put("Other", page: 0, of: 1) }
        }
        let offer = app.buttons["readerElsewhere"], panel = element("readerPanel")
        app.assertExists(offer, within: 30)
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft] {
            if orientation.isLandscape { rotate(to: orientation) }
            let what = "offer \(offer.frame), panel \(panel.frame), screen \(app.frame)"
            XCTAssertTrue(app.frame.contains(offer.frame), what)
            XCTAssertLessThan(offer.frame.maxY, panel.frame.minY, what)
            XCTAssertLessThan(offer.frame.maxY, app.frame.midY, "covers the page: \(what)")
            XCTAssertTrue(offer.isHittable, what)
        }
    }

    /// Another device reads another book: the 札 opens it, and from there
    /// one leads back to the page that was left.
    func testAnotherDevicesBookOpensAndLeadsBack() throws {
        try readVol1ToPage2()
        try fromServer("put Other") { try await Server.put("Other", page: 0, of: 1) }
        try leaveAndReturn()
        offer("readerElsewhere", reads: "別の端末の続き: Other 1ページへ", within: 30).tap()
        expectCounter("1 / 1", timeout: 30)
        offer("readerReturn", reads: "Series vol1 2ページへ戻る", within: 10).tap()
        expectCounter("2 / 3", timeout: 30)
        // The next test must not open vol1 where this one left it.
        app.terminate()
        try fromServer("forget") { try await Server.forget() }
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

    /// Series/x-rapid/a (8 pages) on its first page, whatever a test before
    /// left on the server. Launched again after the server forgot: the app
    /// may have fetched its positions already.
    private func openRapidReader(extraArguments: [String] = []) throws {
        try fromServer("the server forgets") { try await Server.forget() }
        app.terminate()
        UITestSupport.launch(app, extraArguments: extraArguments)
        for path in ["Series", "Series/x-rapid", "Series/x-rapid/a"] {
            app.assertExists(tile(path), within: 60)
            tile(path).tap()
        }
        app.assertExists(counter, within: 60, "reader never opened (counter missing)")
        expectCounter("1 / 8")
    }

    private func point(_ x: CGFloat, _ y: CGFloat = 0.5) -> CGPoint {
        let frame = app.frame
        return CGPoint(x: frame.width * x, y: frame.height * y)
    }

    /// Five taps 0.12 s apart — far faster than XCUITest's own — turn five
    /// pages, and five on the other side turn them back.
    func testFiveRapidTapsAdvanceFivePages() throws {
        try openRapidReader()
        try Fingers.drum([point(0.1)], count: 5, every: 0.12).perform()
        expectCounter("6 / 8")
        try Fingers.drum([point(0.9)], count: 5, every: 0.12).perform()
        expectCounter("1 / 8")
    }

    /// Two thumbs on the glass at once: each counts when it lifts, five in
    /// all. (`UITapGestureRecognizer` takes two for one two-finger touch and
    /// drops both.) The first finger lifting first, as thumbs do in turn,
    /// is beyond XCTest (`Fingers`):
    /// `ReaderPagerControllerTests/testDrummingThumbsTurnAPageAtEveryLift`.
    func testOverlappingFingersCountEachTap() throws {
        try openRapidReader()
        let upper = point(0.1, 0.4), lower = point(0.1, 0.6)
        try Fingers(touches: [
            .init(from: upper, to: nil, down: 0, up: 0.16),
            .init(from: lower, to: nil, down: 0, up: 0.08),
            .init(from: upper, to: nil, down: 0.24, up: 0.40),
            .init(from: lower, to: nil, down: 0.24, up: 0.32),
            .init(from: upper, to: nil, down: 0.48, up: 0.56),
        ]).perform()
        expectCounter("6 / 8")
    }

    /// A tap on the strip that a swipe has sent on its way turns one page
    /// further than the swipe, and slides there.
    func testTapDuringASwipeTurnsOneMore() throws {
        try openRapidReader(extraArguments: ["-uitestTurnProbe"])
        try Fingers(touches: [
            .init(from: point(0.3), to: point(0.8), down: 0, up: 0.15),
            .init(from: point(0.1), to: nil, down: 0.23, up: 0.27),
        ]).perform()
        expectCounter("3 / 8")
        // The swipe's own landing is not counted there.
        let slid = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@ AND value CONTAINS %@", "readerPager", "slid:1")).firstMatch
        app.assertExists(slid, within: 30,
                         "the tap's turn did not slide (\(String(describing: element("readerPager").value)))")
    }

    /// The same with the strip still short of the midpoint, where the page
    /// left behind fills more of the screen: a tap whose finger slips halts
    /// it at once, about an eighth of the way.
    func testTapThatCatchesASwipeEarlyTurnsOneMore() throws {
        try openRapidReader()
        let edge = point(0.1)
        try Fingers(touches: [
            .init(from: point(0.3), to: point(0.5), down: 0, up: 0.1),
            .init(from: edge, to: CGPoint(x: edge.x + 6, y: edge.y), down: 0.12, up: 0.22),
        ]).perform()
        expectCounter("3 / 8")
    }

    /// Fingers that pinch do not tap, even one that never moves: not in the
    /// zone that turns the page, not in the one that hides the controls.
    func testPinchingFingersDoNotTap() throws {
        try openRapidReader()
        for (still, from, to) in [(0.15, 0.85, 0.70), (0.50, 0.90, 0.78)] {
            try Fingers(touches: [
                .init(from: point(still), to: nil, down: 0, up: 0.32),
                .init(from: point(from), to: point(to), down: 0, up: 0.30),
            ]).perform()
            RunLoop.current.run(until: Date().addingTimeInterval(1))
            XCTAssertTrue(counter.exists, "the controls went away (still at \(still))")
            XCTAssertEqual(counter.label, "1 / 8", "still at \(still)")
            XCTAssertFalse(element("readerOverview").exists)
        }
    }

    /// A finger that slowly drags the page a little and lets go puts it back.
    /// That is no tap — which would turn the other way here — from 8 pt of
    /// the page's own travel on; it follows 10 pt behind the finger.
    func testSlowDragIsATapOnlyWhileThePageStaysPut() throws {
        try openRapidReader()
        try Fingers.drum([point(0.1)], count: 1, every: 1).perform()
        expectCounter("2 / 8")
        func drag(_ distance: CGFloat) throws {
            let from = point(0.8)
            try Fingers(touches: [.init(from: from, to: CGPoint(x: from.x + distance, y: from.y),
                                        down: 0, up: 0.35)]).perform()
            RunLoop.current.run(until: Date().addingTimeInterval(1))
        }
        try drag(19)
        expectCounter("2 / 8")
        try drag(12)
        expectCounter("1 / 8")
    }

    /// The middle page of three holds no picture. The book says so in its
    /// place and reads on.
    func testAnUnreadablePageDoesNotStopTheBook() throws {
        try fromServer("positions forgotten") { try await Server.forget() }
        app.assertExists(tile("Series"), within: 60)
        tile("Series").tap()
        app.assertExists(tile("Series/y-damaged"), within: 30)
        tile("Series/y-damaged").tap()
        app.assertExists(tile("Series/y-damaged/第1巻.zip"), within: 30)
        tile("Series/y-damaged/第1巻.zip").tap()
        app.assertExists(counter, within: 60, "reader never opened (counter missing)")
        expectCounter("1 / 3")

        tap(atX: 0.05)
        let said = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == 'readerPager' AND value CONTAINS %@",
            "2 ページ目 このページは開けません")).firstMatch
        app.assertExists(said, within: 30, "the page does not say why it is empty")
        XCTAssertFalse(element("readerError").exists)

        tap(atX: 0.05)
        expectCounter("3 / 3")
    }

    // MARK: - Volume after volume, and the end

    private var endFace: XCUIElement { element("readerEndFace") }

    func testLastPageTurnsIntoTheNextVolume() throws {
        try startOver()
        openVol1Reader()
        expectCounter("1 / 3")
        for page in 2...3 {
            tap(atX: 0.05)
            expectCounter("\(page) / 3")
        }
        tap(atX: 0.05)
        expectCounter("1 / 2")
        XCTAssertFalse(endFace.exists)
        tap(atX: 0.95)
        expectCounter("3 / 3")
    }

    /// A one-page book. The taps of a burst that began on its page do not
    /// close it, and every way of turning leads to the end face and back.
    func testTheEndFaceClosesOnlyAfterAPause() throws {
        try startOver()
        app.assertExists(tile("Other"), within: 60)
        tile("Other").tap()
        expectCounter("1 / 1", timeout: 60)

        let edge = CGPoint(x: app.frame.width * 0.05, y: app.frame.height / 2)
        try Fingers.drum([edge], count: 4, every: 0.12).perform()
        app.assertExists(endFace, within: 10, "no end face after the last page")
        XCTAssertTrue(endFace.label.hasPrefix("Otherを読み終えました"), endFace.label)
        // Longer than closing the reader takes.
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        XCTAssertTrue(endFace.exists, "the burst closed the book")

        // A pinch whose one finger stays where a tap would lead on.
        try Fingers(touches: [
            .init(from: edge, to: nil, down: 0, up: 0.32),
            .init(from: CGPoint(x: app.frame.width * 0.75, y: edge.y),
                  to: CGPoint(x: app.frame.width * 0.35, y: edge.y), down: 0, up: 0.30),
        ]).perform()
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        XCTAssertTrue(endFace.exists, "a pinch closed the book")

        app.swipeLeft()
        app.assertGone(endFace, within: 10, "a swipe did not lead back to the page")
        expectCounter("1 / 1")
        app.swipeRight()
        app.assertExists(endFace, within: 10, "a swipe did not reach the end face")

        app.typeKey(.rightArrow, modifierFlags: [])
        app.assertGone(endFace, within: 10, "a key did not lead back to the page")
        app.typeKey(.leftArrow, modifierFlags: [])
        app.assertExists(endFace, within: 10, "a key did not reach the end face")
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        app.typeKey(.leftArrow, modifierFlags: [])
        app.assertExists(tile("Other"), within: 15, "the turn did not lead to the shelf")
        app.assertGone(endFace, within: 10)
    }

    /// 第2巻 and 第4巻 are files of 0 bytes, 第1巻 has three pages and
    /// 第3巻 two.
    func testReadingOnPastDamagedVolumes() throws {
        try startOver()
        let folder = "Series/y-damaged"
        app.assertExists(tile("Series"), within: 60)
        tile("Series").tap()
        app.assertExists(tile(folder), within: 30)
        tile(folder).tap()
        for name in ["第2巻.zip", "第4巻.zip"] {
            let marked = app.buttons.matching(NSPredicate(
                format: "identifier == %@ AND value == %@", "tile:\(folder)/\(name)",
                "ファイルが壊れていて開けません")).firstMatch
            app.assertExists(marked, within: 30, "\(name) does not say that it is damaged")
        }
        tile("\(folder)/第1巻.zip").tap()
        expectCounter("1 / 3", timeout: 60)

        for _ in 0..<3 { tap(atX: 0.05) }
        let third = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == 'readerPager' AND value CONTAINS %@", "第3巻.zip")).firstMatch
        app.assertExists(third, within: 15, "the third turn did not reach 第3巻")
        expectCounter("1 / 2")

        for _ in 0..<2 { tap(atX: 0.05) }
        app.assertExists(endFace, within: 10, "no end face after the last volume")
        XCTAssertTrue(endFace.label.contains("第3巻.zipまで読みました"), endFace.label)
        XCTAssertTrue(endFace.label.contains("第4巻.zipはファイルが壊れていて開けません"), endFace.label)

        // Two thumbs back, both down at once: the face goes with the first
        // that lifts, the page with the other.
        func thumb(_ y: CGFloat) -> CGPoint {
            CGPoint(x: app.frame.width * 0.95, y: app.frame.height * y)
        }
        try Fingers(touches: [
            .init(from: thumb(0.4), to: nil, down: 0, up: 0.24),
            .init(from: thumb(0.6), to: nil, down: 0, up: 0.08),
        ]).perform()
        app.assertGone(endFace, within: 10, "the taps did not lead back")
        expectCounter("1 / 2")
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
        tap(atX: 0.85)
        expectCounter("1 / 3")
        expectTurns("paper:0、slid:2")
        switchPaper(to: "1")
        // Until the shaders are compiled the pages go on sliding.
        expectTurns("style:paper", within: 60)
        expectCounter("1 / 3")
        // Page 2 faces page 1 or page 3, as the cover lies alone or not: one
        // of the two turns is paper, and within the opening it slides.
        tap(atX: 0.15)
        expectCounter("2 / 3")
        expectTurns("slid:3")
        tap(atX: 0.15)
        expectCounter("3 / 3")
        expectTurns("paper:1、slid:4")
        // The finger turns them too: slow drags to the left and back again,
        // one of them on the paper and one on the strip.
        let pager = element("readerPager")
        pager.coordinate(withNormalizedOffset: CGVector(dx: 0.60, dy: 0.5))
            .press(forDuration: 0.05,
                   thenDragTo: pager.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.5)),
                   withVelocity: 150, thenHoldForDuration: 0.4)
        expectCounter("2 / 3")
        pager.coordinate(withNormalizedOffset: CGVector(dx: 0.60, dy: 0.5))
            .press(forDuration: 0.05,
                   thenDragTo: pager.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.5)),
                   withVelocity: 150, thenHoldForDuration: 0.4)
        expectCounter("1 / 3")
        pager.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.5))
            .press(forDuration: 0.05,
                   thenDragTo: pager.coordinate(withNormalizedOffset: CGVector(dx: 0.60, dy: 0.5)),
                   withVelocity: 150, thenHoldForDuration: 0.4)
        expectCounter("2 / 3")
        switchPaper(to: "0")
        expectTurns("style:strip")
        // Back on page 1, where the next test resumes.
        tap(atX: 0.85)
        expectCounter("1 / 3")
        expectTurns("paper:1、slid:5")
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
        // Page 2 or 3 first, as the cover lies alone or beside page 2: the
        // server may still be measuring the book.
        tap(atX: 0.15)
        expectCounter("2 / 3", "3 / 3")
        tap(atX: 0.85)
        expectCounter("1 / 3")
        let pager = element("readerPager")
        pager.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.6))
            .press(forDuration: 0.05,
                   thenDragTo: pager.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.55)),
                   withVelocity: .slow, thenHoldForDuration: 0.3)
        expectCounter("2 / 3", "3 / 3")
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

    /// Down from the middle closes the book, sliding pages or paper; from an
    /// edge, too short, or on an enlarged page it does not.
    func testSwipeDownFromTheMiddleClosesTheBook() throws {
        try startOver()
        openVol1Reader()
        let size = app.frame.size
        func swipeDown(x: CGFloat, by distance: CGFloat, taking time: TimeInterval) throws {
            let from = CGPoint(x: size.width * x, y: size.height * 0.35)
            try Fingers(touches: [.init(from: from, to: CGPoint(x: from.x, y: from.y + distance),
                                        down: 0, up: time)]).perform()
        }
        func expectOpen(_ message: String) {
            // Longer than closing the reader takes.
            RunLoop.current.run(until: Date().addingTimeInterval(1.5))
            XCTAssertTrue(element("readerPager").exists, message)
            expectCounter("1 / 3")
            // On the screen behind the reader, but not for VoiceOver.
            XCTAssertFalse(tile("Series/vol1").exists, "the shelf behind the reader can be reached")
        }
        try swipeDown(x: 0.15, by: 250, taking: 0.4)
        expectOpen("a swipe at the edge closed the book")
        try swipeDown(x: 0.5, by: 60, taking: 0.8)
        expectOpen("a short drag closed the book")

        try swipeDown(x: 0.5, by: 250, taking: 0.4)
        app.assertGone(element("readerPager"), within: 10, "the swipe did not close the book")
        app.assertExists(tile("Series/vol1"), within: 30)

        // The same book again, enlarged: the finger pans it.
        tile("Series/vol1").tap()
        app.assertExists(counter, within: 60)
        element("readerPager").pinch(withScale: 2.5, velocity: 2)
        try swipeDown(x: 0.5, by: 250, taking: 0.4)
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        XCTAssertTrue(element("readerPager").exists, "panning an enlarged page closed the book")
    }

    /// The same with paper pages, and from the face after the last page.
    func testSwipeDownClosesPaperPagesAndTheEndFace() throws {
        try startOver(extraArguments: ["-bookq.reader.paperPageTurn", "<true/>"])
        app.assertExists(tile("Other"), within: 60)
        tile("Other").tap()
        expectCounter("1 / 1", timeout: 60)
        let from = CGPoint(x: app.frame.width / 2, y: app.frame.height * 0.35)
        let down = Fingers(touches: [.init(from: from, to: CGPoint(x: from.x, y: from.y + 250),
                                           down: 0, up: 0.4)])
        try down.perform()
        app.assertGone(element("readerPager"), within: 10, "the swipe did not close the paper book")

        tile("Other").tap()
        expectCounter("1 / 1", timeout: 60)
        tap(atX: 0.05)
        app.assertExists(endFace, within: 10)
        try down.perform()
        app.assertGone(endFace, within: 10, "the swipe did not close the end face")
        app.assertExists(tile("Other"), within: 15)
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

    func testTrimMarginsSettingSurvivesRelaunch() throws {
        try startOver()
        openVol1Reader()
        let toggle = app.switches["readerPrefTrimsMargins"]
        func openSettings() {
            let button = app.buttons["readerSettingsBtn"]
            if !button.exists { tap(atX: 0.5) }
            app.assertExists(button, within: 10)
            button.tap()
            let sheet = element("readerSettings")
            app.assertExists(sheet, within: 10)
            for _ in 0..<4 where !(toggle.exists && toggle.isHittable) { sheet.swipeUp() }
            app.assertExists(toggle, within: 5, "no margin setting in the sheet")
        }
        openSettings()
        XCTAssertEqual(toggle.label, "余白を詰める")
        XCTAssertEqual(toggle.value as? String, "1")
        // The element is the whole row; the switch itself lies inside it.
        let knob = toggle.switches.firstMatch
        (knob.exists ? knob : toggle).tap()
        let off = app.switches.matching(NSPredicate(
            format: "identifier == %@ AND value == '0'", "readerPrefTrimsMargins")).firstMatch
        app.assertExists(off, within: 10, "the margin setting did not turn off")

        app.terminate()
        UITestSupport.launch(app, reset: false)
        // The app comes up in the book that was being read.
        if !counter.waitForExistence(timeout: 20) { openVol1Reader() }
        openSettings()
        XCTAssertEqual(toggle.value as? String, "0")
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

    // MARK: - Bookmarks

    private var bookmark: XCUIElement { app.buttons["readerBookmarkBtn"] }

    private func expectBookmark(_ value: String, _ message: String = "",
                                file: StaticString = #filePath, line: UInt = #line) {
        let match = app.buttons.matching(NSPredicate(
            format: "identifier == %@ AND value == %@", "readerBookmarkBtn", value)).firstMatch
        app.assertExists(match, within: 20, "the bookmark button is not '\(value)' \(message)",
                         file: file, line: line)
    }

    func testBookmarkedPageIsFoundThroughTheFilter() throws {
        try startOver()
        openVol1Reader()
        tap(atX: 0.15)
        expectCounter("2 / 3")
        expectBookmark("オフ")
        bookmark.tap()
        expectBookmark("オン")

        let overview = element("readerOverview"), filter = app.buttons["overviewMarksOnly"]
        func openOverview() {
            app.buttons["readerOverviewBtn"].tap()
            app.assertExists(overview, within: 10, "page overview did not open")
        }
        func closeOverview() {
            app.buttons["overviewClose"].tap()
            app.assertGone(overview, within: 10, "overview did not close")
        }
        func page(_ index: Int) -> XCUIElement { app.buttons["overviewCell:\(index)"] }
        func expectFilter(_ name: String, line: UInt = #line) {
            app.assertLabel("overviewMarksOnly", in: app.buttons, equals: name, within: 10, line: line)
        }

        openOverview()
        app.assertLabel("overviewCell:1", in: app.buttons, equals: "2 ページ、しおり", within: 10)
        XCTAssertEqual(page(0).label, "1 ページ")
        expectFilter("しおりだけ")
        filter.tap()
        expectFilter("すべて")
        app.assertGone(page(0), within: 10)
        XCTAssertTrue(page(1).exists)
        XCTAssertFalse(page(2).exists)
        filter.tap()
        expectFilter("しおりだけ")
        app.assertExists(page(0), within: 10)

        filter.tap()
        app.assertGone(page(0), within: 10)
        closeOverview()
        openOverview()
        app.assertExists(page(0), within: 10, "the overview opened filtered")
        expectFilter("しおりだけ")
        closeOverview()

        bookmark.tap()
        expectBookmark("オフ")
        // A bookmark in another book counts for nothing here. It is on this
        // device once the one that came with it shows.
        try fromServer("another device bookmarked two books") {
            try await Server.setBookmark(true, "Other/p00.jpg", "Series/vol1/p01.jpg")
        }
        try leaveAndReturn()
        expectBookmark("オン", "with the bookmark of the other book")
        bookmark.tap()
        expectBookmark("オフ")
        openOverview()
        filter.tap()
        app.assertExists(app.staticTexts["この巻にはまだしおりがありません"], within: 10)
        for index in 0..<3 { XCTAssertFalse(page(index).exists, "page \(index)") }
    }

    func testBookmarkSurvivesARestart() throws {
        try startOver()
        openVol1Reader()
        tap(atX: 0.15)
        expectCounter("2 / 3")
        bookmark.tap()
        expectBookmark("オン")
        let arrived = try fromServer("the bookmark is on the server", within: 60) {
            try await Server.waitsForBookmark("Series/vol1/p01.jpg")
        }
        XCTAssertTrue(arrived)

        app.terminate()
        UITestSupport.launch(app, reset: false)
        // The app comes up in the book that was being read.
        if !counter.waitForExistence(timeout: 20) { openVol1Reader() }
        expectCounter("2 / 3")
        expectBookmark("オン")
    }

    func testBookmarkFromAnotherDeviceArrives() throws {
        try startOver()
        openVol1Reader()
        expectCounter("1 / 3")
        expectBookmark("オフ")
        for on in [true, false] {
            try fromServer("another device changed the bookmark") {
                try await Server.setBookmark(on, "Series/vol1/p00.jpg")
            }
            try leaveAndReturn()
            expectBookmark(on ? "オン" : "オフ", "after the return to the front")
        }
        expectCounter("1 / 3")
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

    /// The app under test falls asleep this fast. A loaded runner takes many
    /// seconds for one look at the screen (44 s for two, once), so nothing
    /// here counts on being awake still: `stayAwake` first.
    private static let idle = ["-idleSeconds", "20"]
    /// For that, the four seconds of getting dark, and a slow look.
    private static let untilDark: TimeInterval = 120

    /// Ends the dark, or puts it off: the key for the page before does
    /// nothing else on page 1, nor in the page list. (XCUITest's Home never
    /// reaches the app.)
    private func stayAwake() {
        app.typeKey(.rightArrow, modifierFlags: [])
    }

    /// How bright the screen is while nobody sleeps.
    private func awakeLuminance() throws -> Double {
        stayAwake()
        // It gets bright within a quarter of a second.
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        let bright = try Display.luminance()
        XCTAssertGreaterThan(bright, 0.005, "nothing to compare with")
        return bright
    }

    /// Left alone, the reader goes dark. What ends the dark — a touch or a
    /// key — does nothing else; the next one works.
    func testTheTouchThatWakesTheScreenTurnsNothing() throws {
        try startOver(extraArguments: Self.idle)
        openVol1Reader()
        let awake = try awakeLuminance()

        try Display.waitForDark(comparedTo: awake, within: Self.untilDark, "never went dark")
        tap(atX: 0.15)
        tap(atX: 0.15)
        expectCounter("2 / 3")

        // Compared with the same picture: a new one may already be dark.
        try Display.waitForDark(comparedTo: awake, within: Self.untilDark, "did not go dark again")
        app.typeKey(.leftArrow, modifierFlags: [])
        app.typeKey(.leftArrow, modifierFlags: [])
        // Had the first key turned the page too, this would be the next volume.
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        expectCounter("3 / 3")
    }

    /// The page list lies over the pager and has keys of its own.
    func testTheKeyThatWakesTheScreenLeavesThePageListOpen() throws {
        try startOver(extraArguments: Self.idle)
        openVol1Reader()
        let overview = element("readerOverview")
        // XCUITest's Esc never reaches the app. ⌘. does, and iOS makes the
        // same command of it.
        let keys: [(String, XCUIElement.KeyModifierFlags)] = [("g", []), (".", .command)]
        for (key, modifiers) in keys {
            stayAwake()
            app.typeKey("g", modifierFlags: [])
            app.assertExists(overview, within: 10, "page overview did not open")
            let bright = try awakeLuminance()
            try Display.waitForDark(comparedTo: bright, within: Self.untilDark, "never went dark")
            app.typeKey(key, modifierFlags: modifiers)
            // It has arrived when the screen is bright.
            try Display.waitForLight(comparedTo: bright, within: 10, "\(key) did not wake")
            XCTAssertFalse(overview.waitForNonExistence(timeout: 2),
                           "\(key) closed the page list, too")
            stayAwake()
            app.typeKey(key, modifierFlags: modifiers)
            app.assertGone(overview, within: 10, "\(key) did not close it")
        }
    }

    /// The book opened at launch has no tile to grow from and comes up as a
    /// plain cover. It goes dark all the same, and the touch that ends the
    /// dark turns nothing.
    func testABookOpenedAtLaunchGoesDark() throws {
        try startOver()
        openVol1Reader()
        tap(atX: 0.15)
        expectCounter("2 / 3")
        // The position is saved 0.5 s after the turn.
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        // The same picture as after the launch, which may be dark too soon.
        let bright = try Display.luminance()
        XCTAssertGreaterThan(bright, 0.005, "nothing to compare with")
        app.terminate()

        UITestSupport.launch(app, reset: false, extraArguments: Self.idle)
        app.assertExists(counter, within: 60, "the book was not opened")
        try Display.waitForDark(comparedTo: bright, within: Self.untilDark, "never went dark")
        tap(atX: 0.15)
        tap(atX: 0.15)
        // Had the first touch turned the page too, this would be the next volume.
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        expectCounter("3 / 3")
    }

    // MARK: - Long pages

    /// How deep in a long page the screen is, in percent, once `isRight`
    /// says that is it.
    private func waitForDepth(_ what: String, within seconds: TimeInterval = 20,
                              file: StaticString = #filePath, line: UInt = #line,
                              _ isRight: (Int) -> Bool) -> Int {
        let deadline = Date().addingTimeInterval(seconds)
        var value = ""
        repeat {
            value = element("readerPager").value as? String ?? ""
            if let depth = value.firstMatch(of: /(\d+)パーセント/).flatMap({ Int($0.1) }),
               isRight(depth) {
                return depth
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        } while Date() < deadline
        app.attachUIState()
        XCTFail("\(what): the page is at '\(value)'", file: file, line: line)
        return -1
    }

    /// The reader on `Series/webtoon`, from the library or already open.
    private func openWebtoon() {
        let deadline = Date().addingTimeInterval(60)
        while !tile("Series").exists, !counter.exists, Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        guard !counter.exists else { return }
        app.assertExists(tile("Series"), within: 5)
        tile("Series").tap()
        app.assertExists(tile("Series/vol1"), within: 30)
        for _ in 0..<10 where !tile("Series/webtoon").isHittable { app.swipeUp() }
        app.assertExists(tile("Series/webtoon"), within: 5)
        tile("Series/webtoon").tap()
        app.assertExists(counter, within: 60, "reader never opened (counter missing)")
    }

    /// Whether white shows a quarter in from the left, `y` points down. The
    /// panels of `Series/webtoon`'s long page are dark there.
    private func isWhite(at y: CGFloat) -> Bool {
        guard let screen = XCUIScreen.main.screenshot().image.cgImage else { return false }
        let scale = CGFloat(screen.width) / app.frame.width
        var pixel: [UInt8] = [0]
        guard let point = screen.cropping(to: CGRect(
                  x: CGFloat(screen.width) / 4, y: y * scale, width: 1, height: 1)),
              let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8,
                                      bytesPerRow: 1, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
        context.draw(point, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return pixel[0] > 230
    }

    private func waitFor(_ what: String, within seconds: TimeInterval = 20,
                         file: StaticString = #filePath, line: UInt = #line,
                         _ isSo: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while !isSo() {
            guard Date() < deadline else {
                app.attachUIState()
                return XCTFail(what, file: file, line: line)
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
    }

    /// A real finger is still down when its tap is judged. With the turn
    /// animation off the page itself must move all the same, not only the
    /// depth it is said to be at.
    func testStepsMoveTheLongPageWithoutAnimation() throws {
        app.terminate()
        try fromServer("forgetting") { try await Server.forget() }
        UITestSupport.launch(app, extraArguments: ["-bookq.reader.pageTurnAnimation", "<false/>"])
        openWebtoon()
        tap(atX: 0.15)
        expectCounter("2 / 3")
        XCTAssertEqual(waitForDepth("the top") { $0 == 0 }, 0)
        // The first gutter: rows 560 to 600 of a page 400 wide.
        let gutter = app.frame.width * 580 / 400
        waitFor("the page is not drawn") { isWhite(at: gutter) }

        tap(atX: 0.15)
        var depth = waitForDepth("a step down") { $0 > 0 }
        waitFor("the page did not move") { !isWhite(at: gutter) }
        // The server may tell of the gutters only now: the steps are other
        // ones then, and the top is not always one away.
        while depth > 0 {
            tap(atX: 0.85)
            depth = waitForDepth("back up") { $0 < depth }
        }
        waitFor("the page did not move back") { isWhite(at: gutter) }

        app.terminate()
        try fromServer("forgetting") { try await Server.forget() }
    }

    /// Real fingers slip as they tap, and tap again right after they have
    /// stopped the page. UIKit calls that a drag, and says so only when the
    /// step has set out: the page itself must still get there.
    func testFingersThatSlipOrStopTheLongPageStillStep() throws {
        app.terminate()
        try fromServer("forgetting") { try await Server.forget() }
        UITestSupport.launch(app)
        openWebtoon()
        tap(atX: 0.15)
        XCTAssertEqual(waitForDepth("the top") { $0 == 0 }, 0)
        // The first gutter: rows 560 to 600 of a page 400 wide.
        let gutter = app.frame.width * 580 / 400
        let next = point(0.15), previous = point(0.85)
        func backToTheTop() {
            var depth = waitForDepth("somewhere") { _ in true }
            while depth > 0 {
                tap(atX: 0.85)
                depth = waitForDepth("back up") { $0 < depth }
            }
            waitFor("the page is not at its top") { isWhite(at: gutter) }
        }
        backToTheTop()

        try Fingers(touches: [.init(from: next, to: CGPoint(x: next.x, y: next.y - 17),
                                    down: 0, up: 0.3)]).perform()
        _ = waitForDepth("a step down") { $0 > 0 }
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertFalse(isWhite(at: gutter), "the page did not follow the finger that slipped")
        backToTheTop()

        // One finger slowly pulls the page up by an eightieth of it at most,
        // and another taps meanwhile. The page goes where the tap sends it.
        // They stay as far apart as they were, or it would be a pinch.
        try Fingers(touches: [
            .init(from: point(0.9, 0.55), to: point(0.9, 0.45), down: 0, up: 1),
            .init(from: point(0.15, 0.525), to: nil, down: 0, up: 0.5),
        ]).perform()
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertGreaterThan(waitForDepth("a tap beside a drag") { _ in true }, 4)
        XCTAssertFalse(isWhite(at: gutter))
        backToTheTop()

        // In the middle it is about the controls, which the last tap has
        // hidden.
        let middle = point(0.5)
        for isShown in [true, false] {
            XCTAssertEqual(counter.exists, !isShown)
            try Fingers(touches: [.init(from: middle, to: CGPoint(x: middle.x, y: middle.y - 17),
                                        down: 0, up: 0.3)]).perform()
            RunLoop.current.run(until: Date().addingTimeInterval(1))
            XCTAssertEqual(counter.exists, isShown)
        }
        // The fingers have moved the page a little.
        tap(atX: 0.15)
        _ = waitForDepth("a step down") { $0 > 0 }
        backToTheTop()

        // The tap that stops the page does no more; the one after it steps.
        // The page would come to rest within a step of its top, so that one
        // step leads back however late the taps arrive.
        let flick = Fingers.Touch(from: point(0.5, 0.7), to: point(0.5, 0.57), down: 0, up: 0.15)
        let stop = Fingers.Touch(from: previous, to: nil, down: 0.3, up: 0.34)
        try Fingers(touches: [flick, stop]).perform()
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertGreaterThan(waitForDepth("where it was stopped") { _ in true }, 0)
        backToTheTop()
        try Fingers(touches: [flick, stop, .init(from: previous, to: nil, down: 0.42, up: 0.46)]).perform()
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        XCTAssertEqual(waitForDepth("back at the top") { $0 == 0 }, 0)
        XCTAssertTrue(isWhite(at: gutter), "the page did not follow the second tap")

        app.terminate()
        try fromServer("forgetting") { try await Server.forget() }
    }

    /// The middle page of `Series/webtoon` is 400 x 6000: taps go down (and
    /// up) it before they turn the page, and the app opens it again at the
    /// height it was left at.
    func testALongPageIsReadDownwardsAndRememberedHalfway() throws {
        app.terminate()
        try fromServer("forgetting") { try await Server.forget() }
        UITestSupport.launch(app)
        openWebtoon()
        expectCounter("1 / 3")
        tap(atX: 0.15)
        expectCounter("2 / 3")
        XCTAssertEqual(waitForDepth("the top") { $0 == 0 }, 0)

        tap(atX: 0.15)
        let one = waitForDepth("a step down") { $0 > 0 }
        tap(atX: 0.15)
        let two = waitForDepth("two steps down") { $0 > one }
        expectCounter("2 / 3")
        tap(atX: 0.85)
        let back = waitForDepth("a step back up") { $0 < two }
        expectCounter("2 / 3")
        let isSaved = try fromServer("the position", within: 60) {
            try await Server.waits("Series/webtoon", for: 1)
        }
        XCTAssertTrue(isSaved)
        app.terminate()

        UITestSupport.launch(app, reset: false)
        openWebtoon()
        expectCounter("2 / 3")
        XCTAssertEqual(waitForDepth("where it was left") { $0 == back }, back)

        app.swipeUp()
        _ = waitForDepth("moved on by a finger") { $0 > back }
        expectCounter("2 / 3")
        app.swipeRight()
        expectCounter("3 / 3")
        tap(atX: 0.85)
        expectCounter("2 / 3")
        XCTAssertGreaterThanOrEqual(waitForDepth("entered from its end") { $0 >= 60 }, 60)

        app.terminate()
        try fromServer("forgetting") { try await Server.forget() }
    }
}
