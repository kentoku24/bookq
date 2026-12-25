import XCTest

/// What would spoil an evening if it broke: the page count, the seam between
/// volumes, the place to continue, the pairing of pages and of devices, and
/// reading without a network.
///
/// The books are drawn by `.github/scripts/ios-ui-library.py`.
@MainActor
final class ReadingUITests: XCTestCase {
    private let app = XCUIApplication()

    override func setUp() async throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        try await Server.forget()
    }

    private func open(_ title: String) {
        let work = app.descendants(matching: .any)["work:\(title)"].firstMatch
        XCTAssertTrue(work.waitForExistence(timeout: 20), "\(title) is not on the shelf")
        work.tap()
        XCTAssertTrue(app.page.waitForExistence(timeout: 5))
    }

    private func expect(_ page: Int, in volume: String? = nil, timeout: TimeInterval = 5, line: UInt = #line) {
        XCTAssertTrue(app.waitForPage(page, timeout: timeout), "on \(app.page.value ?? "-") instead of page \(page)", line: line)
        if let volume { XCTAssertTrue(app.page.label.contains(volume), app.page.label, line: line) }
    }

    private func press(_ button: String, line: UInt = #line) {
        let b = app.buttons[button].firstMatch
        XCTAssertTrue(b.waitForExistence(timeout: 5), "there is no button \(button)", line: line)
        b.tap()
    }

    private func controls(_ button: String, line: UInt = #line) {
        app.tap(at: 0.5)
        press(button, line: line)
    }

    // MARK: Turning

    func testEveryTapOfADrumRollCounts() throws {
        UITestSupport.launch(app)
        open("Series")
        expect(1)
        let left = CGPoint(x: app.frame.width * 0.15, y: app.frame.midY)
        let right = CGPoint(x: app.frame.width * 0.85, y: app.frame.midY)
        try Fingers.drum([left], count: 9, every: 0.12).perform()
        expect(10)
        try Fingers.drum([right], count: 6, every: 0.12).perform()
        expect(4)
    }

    func testReadsOnIntoTheNextVolumeAndBack() throws {
        UITestSupport.launch(app)
        open("Series")
        for _ in 0..<11 { app.tap(at: 0.15) }
        expect(12, in: "vol1")
        app.tap(at: 0.15)
        expect(1, in: "vol2")
        app.tap(at: 0.15)
        expect(2, in: "vol2")
        app.tap(at: 0.85)
        app.tap(at: 0.85)
        expect(12, in: "vol1")
    }

    func testPagesPairAroundTheCoverAndADoublePageScan() throws {
        UITestSupport.launch(app)
        open("Scans")
        expect(1)
        XCUIDevice.shared.orientation = .landscapeLeft
        for faces in ["1ページ", "2、3ページ", "4ページ", "5、6ページ", "7、8ページ"] {
            // Nobody has opened this book before: the pairs are guessed until
            // the server has looked at the pages, and then put right.
            let there = expectation(for: NSPredicate(format: "value BEGINSWITH %@", faces), evaluatedWith: app.page)
            XCTAssertEqual(XCTWaiter.wait(for: [there], timeout: 20), .completed, "on \(app.page.value ?? "-") instead of \(faces)")
            app.tap(at: 0.15)
        }
    }

    // MARK: Two devices

    /// To look at afterwards.
    private func keep(_ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = name
        a.lifetime = .keepAlways
        add(a)
    }

    func testTwoDevicesShowOneBookBetweenThem() async throws {
        UITestSupport.launch(app)
        press("ペアリング")
        XCTAssertTrue(app.buttons["コードを発行する"].firstMatch.waitForExistence(timeout: 5))
        keep("pair-1-start")
        press("コードを発行する")
        let code = app.staticTexts["pairCodeShown"].firstMatch
        XCTAssertTrue(code.waitForExistence(timeout: 10))
        keep("pair-2-code")
        let other = try await OtherDevice(joining: code.label.filter(\.isNumber))

        // The sheet has done its work.
        let note = app.buttons["pairNote"].firstMatch
        func expectNote(_ words: String, line: UInt = #line) {
            let there = expectation(for: NSPredicate(format: "label CONTAINS %@ AND hittable == true", words), evaluatedWith: note)
            XCTAssertEqual(XCTWaiter.wait(for: [there], timeout: 15), .completed, "it says \(note.exists ? note.label : "-")", line: line)
        }
        expectNote("作品を選んでください")
        keep("pair-3-shelf")

        let page = app.descendants(matching: .any)["pairPage"].firstMatch
        func expectSpread(_ n: Int, line: UInt = #line) {
            let there = expectation(for: NSPredicate(format: "value BEGINSWITH %@", "\(n)、"), evaluatedWith: page)
            XCTAssertEqual(XCTWaiter.wait(for: [there], timeout: 15), .completed, "at \(page.exists ? page.value ?? "-" : "nothing")", line: line)
        }
        let work = app.descendants(matching: .any)["work:Series"].firstMatch
        XCTAssertTrue(work.waitForExistence(timeout: 20))
        work.tap()
        expectSpread(1)
        let isReading = await other.sees { $0.phase == "reading" }
        XCTAssertTrue(isReading)
        let first = other.spread
        app.tap(at: 0.15)
        expectSpread(2)
        let hasTurned = await other.sees { $0.spread != first }
        XCTAssertTrue(hasTurned)
        other.turn(-1)
        expectSpread(1)
        keep("pair-4-page")
        app.tap(at: 0.5)
        press("左右を入れ替え")
        let hasSwapped = await other.sees { $0.state["leaderSide"] as? String == "left" }
        XCTAssertTrue(hasSwapped)
        keep("pair-5-controls")

        // The leader looks for another book, and stays with this one.
        press("棚")
        expectNote("ここから戻る")
        let isWaiting = await other.sees { $0.phase == "selecting" }
        XCTAssertTrue(isWaiting)
        note.tap()
        expectSpread(1)

        // Then for one with a long page. A tap goes down on it, a finger turns
        // it sideways wherever it is.
        app.tap(at: 0.5)
        press("棚")
        expectNote("ここから戻る")
        let strips = app.descendants(matching: .any)["work:Strips"].firstMatch
        XCTAssertTrue(strips.waitForExistence(timeout: 5))
        strips.tap()
        let isOther = await other.sees { $0.phase == "reading" && $0.state["workEpoch"] as? Int == 2 }
        XCTAssertTrue(isOther)
        expectSpread(1)
        app.tap(at: 0.15)
        app.swipeRight()
        expectSpread(2)
        keep("pair-6-long")
        other.leave()
        expectNote("参加者を待っています")
        note.tap()
        XCTAssertTrue(code.waitForExistence(timeout: 5))
        press("キャンセル")
        XCTAssertTrue(note.waitForNonExistence(timeout: 5))
    }

    // MARK: Long pages and damaged ones

    /// How far down the page the screen is, in percent.
    private var depth: Int? {
        (app.page.value as? String)?.firstMatch(of: /(\d+)パーセント/).flatMap { Int($0.1) }
    }

    private func waitForDepth(line: UInt = #line, _ isRight: (Int) -> Bool) -> Int {
        let until = Date().addingTimeInterval(20)
        while Date() < until {
            if let d = depth, isRight(d) { return d }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        XCTFail("the page is at \(app.page.value ?? "-")", line: line)
        return 0
    }

    func testALongPageIsReadDownwardsAndRememberedHalfway() throws {
        UITestSupport.launch(app)
        open("Strips")
        expect(1)
        app.tap(at: 0.15)
        expect(2)
        // At first nobody knows how long the page is.
        XCTAssertEqual(waitForDepth { $0 == 0 }, 0)
        app.tap(at: 0.15)
        let one = waitForDepth { $0 > 0 }
        app.tap(at: 0.15)
        let two = waitForDepth { $0 > one }
        app.tap(at: 0.85)
        XCTAssertEqual(waitForDepth { $0 < two }, one)
        expect(2)
        app.terminate()

        UITestSupport.launch(app, reset: false)
        expect(2, timeout: 10)
        XCTAssertEqual(waitForDepth { $0 > 0 }, one)
        for _ in 0..<12 where app.pageNumber == 2 { app.tap(at: 0.15) }
        expect(3)
        XCTAssertEqual(waitForDepth { $0 == 0 }, 0)
        // Back to where the page before ends.
        app.tap(at: 0.85)
        expect(2)
        XCTAssertGreaterThan(waitForDepth { $0 > two }, 60)
        // A finger moves it, too, and turns it sideways.
        app.swipeDown()
        XCTAssertLessThan(waitForDepth { $0 < 80 }, 80)
        app.swipeRight()
        expect(3)
    }

    func testADamagedVolumeIsPassedOverAndSaidSo() throws {
        // What was passed over is said for four seconds. A slow machine has
        // taken nine to look.
        UITestSupport.launch(app, ["-noticeSeconds", "60"])
        open("Damaged")
        expect(1, in: "第1巻")
        for _ in 0..<3 { app.tap(at: 0.15) }
        expect(4, in: "第1巻")
        app.tap(at: 0.15)
        expect(1, in: "第3巻")
        let notice = app.descendants(matching: .any)["notice"].firstMatch
        XCTAssertTrue(notice.waitForExistence(timeout: 3))
        XCTAssertTrue(notice.label.contains("第2巻は開けません"), notice.label)
        // The other copy of the last volume does not come after it.
        for _ in 0..<4 { app.tap(at: 0.15) }
        let end = expectation(for: NSPredicate(format: "label BEGINSWITH '第3巻まで読みました'"), evaluatedWith: app.page)
        wait(for: [end], timeout: 5)

        controls("棚")
        let work = app.descendants(matching: .any)["work:Damaged"].firstMatch
        XCTAssertTrue(work.waitForExistence(timeout: 5))
        XCTAssertTrue(work.label.contains("3冊") && work.label.contains("読了"), work.label)
        work.press(forDuration: 0.8)
        let row = app.descendants(matching: .any)["volume:第2巻"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertTrue(row.staticTexts["ファイルが壊れていて開けません"].exists)
        XCTAssertFalse(row.buttons.firstMatch.exists)
        XCTAssertTrue(app.staticTexts["同じ巻の別のファイル"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["volume:第3巻 別版"].firstMatch.exists)
    }

    /// `BookqTests/LibraryTests` reads all of the untidy library; here a hand
    /// does it, with the names that are hardest to carry about.
    func testBooksWithAwkwardNamesAreFoundAndContinued() async throws {
        guard let server = UITestSupport.setting("BOOKQ_MESSY_SERVER_URL") else { throw XCTSkip("no server with the untidy library") }
        // Signs that mean something in an address; and in two spellings, of
        // which only one is on the disk.
        for (words, title, pages) in [("100%", "100% の空 & #海?", 2), ("ピアノ", "ピアノの部屋", 3)] {
            try await Server.forget(at: server)
            UITestSupport.launch(app, server: server)
            let field = app.textFields["search"].firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 20))
            field.tap()
            field.typeText(words + "\n")
            open(title)
            expect(1)
            for _ in 1..<pages { app.tap(at: 0.15) }
            expect(pages)
            XCTAssertTrue((app.page.value as? String)?.hasSuffix("全\(pages)ページ") == true, "\(app.page.value ?? "-")")
            app.terminate()
            UITestSupport.launch(app, reset: false, server: server)
            expect(pages, timeout: 10)
            XCTAssertTrue(app.page.label.contains(title), app.page.label)
        }
    }

    // MARK: The place to continue

    func testOpensWhereReadingStoppedEvenWhenKilledAtOnce() throws {
        UITestSupport.launch(app)
        open("Series")
        for _ in 0..<5 { app.tap(at: 0.15) }
        app.terminate()
        UITestSupport.launch(app, reset: false)
        expect(6, in: "vol1", timeout: 10)
    }

    func testLookingSomethingUpDoesNotLoseThePlace() throws {
        UITestSupport.launch(app)
        open("Series")
        for _ in 0..<4 { app.tap(at: 0.15) }
        expect(5)
        controls("ページ一覧")
        let other = app.cells["11ページ"].firstMatch
        XCTAssertTrue(other.waitForExistence(timeout: 5))
        other.tap()
        expect(11)
        app.terminate()
        UITestSupport.launch(app, reset: false)
        XCTAssertTrue(app.page.waitForExistence(timeout: 20))
        // The way back leaves the page by itself after a few seconds, which a
        // slow machine can miss. It stays as long as the controls are out.
        app.tap(at: 0.5)
        let back = app.descendants(matching: .any)["notice"].firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 10))
        back.tap()
        expect(5)
    }

    func testContinuesWhatAnotherDeviceRead() async throws {
        try await Server.put("Series/vol2", page: 6, of: 10)
        UITestSupport.launch(app)
        let reading = app.descendants(matching: .any)["reading:Series"].firstMatch
        XCTAssertTrue(reading.waitForExistence(timeout: 20))
        reading.tap()
        expect(7, in: "vol2")
        app.tap(at: 0.15)
        expect(8)
        let sent = try await Server.waits("Series/vol2", for: 7)
        XCTAssertTrue(sent, "the server still has the old page")
    }

    // MARK: Without a network

    func testReadsOnWithoutANetworkAndTellsTheServerLater() async throws {
        let line = try Line(to: UITestSupport.serverURL)
        UITestSupport.launch(app, server: line.url)
        open("Series")
        app.tap(at: 0.15)
        expect(2)
        controls("棚")
        let work = app.descendants(matching: .any)["work:Series"].firstMatch
        XCTAssertTrue(work.waitForExistence(timeout: 5))
        work.press(forDuration: 0.8)
        for volume in ["vol1", "vol2"] {
            let row = app.descendants(matching: .any)["volume:\(volume)"].firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            let whole = row.staticTexts.containing(NSPredicate(format: "label CONTAINS '圏外でも読めます'")).firstMatch
            XCTAssertTrue(whole.waitForExistence(timeout: 40), "\(volume) did not come to the device")
        }

        app.terminate()
        line.cut()
        UITestSupport.launch(app, reset: false, server: line.url)
        let reading = app.descendants(matching: .any)["reading:Series"].firstMatch
        XCTAssertTrue(reading.waitForExistence(timeout: 10))
        reading.tap()
        expect(2, in: "vol1")
        for _ in 0..<12 { app.tap(at: 0.15) }
        expect(2, in: "vol2")
        // Once the name of the new volume has gone, nothing is said: no page
        // is being waited for.
        try await Task.sleep(for: .seconds(6))
        XCTAssertFalse(app.descendants(matching: .any)["notice"].firstMatch.exists)

        line.mend()
        let sent = try await Server.waits("Series/vol2", for: 1)
        XCTAssertTrue(sent, "what was read without a network never reached the server")
    }

    // MARK: The shelf

    /// The app's name, pulled to the right edge of the screen.
    private func pullName(line: UInt = #line) {
        let name = app.descendants(matching: .any)["name"].firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 10), line: line)
        let middle = CGVector(dx: 0.5, dy: 0.5)
        let y = name.coordinate(withNormalizedOffset: middle).screenPoint.y - app.frame.minY
        name.coordinate(withNormalizedOffset: middle)
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: y / app.frame.height)))
    }

    private func openMenu(of work: XCUIElement) {
        work.press(forDuration: 0.8)
        let more = app.buttons["この作品の操作"].firstMatch
        if more.waitForExistence(timeout: 5) { more.tap() }
    }

    func testHiddenWorksAreThereOnlyWhileTheyAreRevealed() throws {
        UITestSupport.launch(app)
        let work = app.descendants(matching: .any)["work:Other"].firstMatch, hidden = NSPredicate(format: "label CONTAINS '非表示'")
        XCTAssertTrue(work.waitForExistence(timeout: 20))
        // Nothing tells of it.
        openMenu(of: work)
        XCTAssertFalse(app.buttons["棚から隠す"].waitForExistence(timeout: 2))
        app.terminate()

        UITestSupport.launch(app)
        XCTAssertTrue(work.waitForExistence(timeout: 20))
        pullName()
        openMenu(of: work)
        press("棚から隠す")
        press("隠す")
        XCTAssertTrue(app.buttons["この作品の操作"].firstMatch.waitForNonExistence(timeout: 10))
        let dimmed = app.descendants(matching: .any).matching(identifier: "work:Other").matching(hidden).firstMatch
        XCTAssertTrue(dimmed.waitForExistence(timeout: 10))
        pullName()
        XCTAssertTrue(work.waitForNonExistence(timeout: 10))
        press("設定")
        XCTAssertTrue(app.buttons["サインアウト"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS '隠'")).firstMatch.exists)
        press("完了")

        // The app starts without it.
        pullName()
        XCTAssertTrue(dimmed.waitForExistence(timeout: 10))
        app.terminate()
        UITestSupport.launch(app, reset: false)
        XCTAssertTrue(app.descendants(matching: .any)["search"].firstMatch.waitForExistence(timeout: 20))
        XCTAssertFalse(work.waitForExistence(timeout: 3))

        pullName()
        XCTAssertTrue(dimmed.waitForExistence(timeout: 10))
        openMenu(of: dimmed)
        press("棚に戻す")
        press("戻す")
        XCTAssertTrue(dimmed.waitForNonExistence(timeout: 10))
        pullName()
        XCTAssertTrue(work.waitForExistence(timeout: 10))
    }
}
