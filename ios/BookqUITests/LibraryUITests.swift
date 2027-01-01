import XCTest

/// Browse-side UX tests against the TEST_MODE fixture tree:
///
///   Series/vol1 (3 pages), Series/vol2 (2 pages), Other (1 page)
///
/// Top level therefore shows two tiles — "Series" (drills down) and
/// "Other" (image-only, opens the reader directly). Tile identity is the
/// `tile:<path>` / `selfTile:<path>` accessibility identifier, matching
/// the Android `tile:<path>` testTag convention.
@MainActor
final class LibraryUITests: XCTestCase {
    var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
        app = XCUIApplication()
        UITestSupport.launch(app)
    }

    /// Starts over with no reading positions on the server either: the app
    /// keeps by itself what was read last.
    private func launchWithNothingRead() throws {
        app.terminate()
        try fromServer("the positions are gone") { try await Server.forget() }
        UITestSupport.launch(app)
    }

    private func tile(_ path: String) -> XCUIElement {
        app.buttons["tile:\(path)"]
    }

    /// `.searchable` fields can sit collapsed behind the nav-bar search
    /// control on iPhone — expand first when the field is not hittable.
    private func openSearchField() -> XCUIElement {
        let field = app.searchFields.firstMatch
        if field.waitForExistence(timeout: 15), field.isHittable {
            return field
        }
        // Collapsed state: the magnifying-glass control lives in the nav
        // bar (label is the localized "検索"/"Search").
        for i in 0..<app.navigationBars.buttons.count {
            let b = app.navigationBars.buttons.element(boundBy: i)
            if b.label.localizedCaseInsensitiveContains("検索")
                || b.label.localizedCaseInsensitiveContains("search") {
                b.tap()
                break
            }
        }
        app.assertExists(field, within: 15)
        return field
    }

    func testTopLevelFoldersRender() throws {
        app.assertExists(tile("Series"), within: 60,
                         "top-level 'Series' tile never appeared")
        app.assertExists(tile("Other"), within: 15,
                         "top-level 'Other' tile never appeared")
        app.assertExists(app.staticTexts["2 件"], within: 15,
                         "folder count label '2 件' never appeared")
    }

    func testDrillDownShowsVolumeTiles() throws {
        app.assertExists(tile("Series"), within: 60)
        tile("Series").tap()
        app.assertExists(tile("Series/vol1"), within: 30,
                         "drilled level did not show Series/vol1")
        app.assertExists(tile("Series/vol2"), within: 15,
                         "drilled level did not show Series/vol2")
    }

    /// 第2巻 is a file of 0 bytes: its tile stays between its neighbours,
    /// says why, and cannot be pressed.
    func testADamagedVolumeStaysOnTheShelf() throws {
        try fromServer("positions forgotten") { try await Server.forget() }
        app.assertExists(tile("Series"), within: 60)
        tile("Series").tap()
        app.assertExists(tile("Series/y-damaged"), within: 30)
        tile("Series/y-damaged").tap()
        app.assertExists(tile("Series/y-damaged/第1巻.zip"), within: 30)
        let damaged = tile("Series/y-damaged/第2巻.zip")
        // The verdict comes after the tile.
        let marked = app.buttons.matching(NSPredicate(
            format: "identifier == %@ AND value == %@", "tile:Series/y-damaged/第2巻.zip",
            "ファイルが壊れていて開けません")).firstMatch
        app.assertExists(marked, within: 30, "the damaged volume does not say so")
        XCTAssertFalse(damaged.isEnabled)
        XCTAssertTrue(tile("Series/y-damaged/第1巻.zip").isEnabled)
    }

    func testSearchModeToggles() throws {
        app.assertExists(tile("Series"), within: 60)
        let field = openSearchField()
        // A word no fixture folder contains: folder names now match
        // locally (spec 7.4), so "Series" would no longer be empty. The
        // fixture carries no comic metadata, so the server index is
        // empty too — the browse grid must be REPLACED by the empty
        // search surface.
        app.typeTextReliably("zzqx", into: field)

        app.assertExists(
            app.staticTexts["一致する結果がありません"],
            within: 30,
            "search mode never engaged (empty-results text missing)")
        XCTAssertFalse(tile("Series").exists,
                       "browse tile still present while search is active")

        // Exit search mode by emptying the query — SearchModel's
        // empty-query path sets active=false and the browse grid returns.
        app.clearTextInput(field)
        app.assertExists(tile("Series"), within: 30,
                         "browse grid did not return after search exit")
    }

    func testLayoutModeSwitch() throws {
        app.assertExists(tile("Series"), within: 60)
        app.buttons["layoutMenuBtn"].tap()
        let listItem = app.buttons["リスト"]
        app.assertExists(listItem, within: 10,
                         "layout menu did not offer リスト")
        listItem.tap()
        // Row layout re-renders the same tiles — identifier must still
        // resolve (guards the LazyVStack re-layout path).
        app.assertExists(tile("Series"), within: 15)
        app.assertExists(tile("Other"), within: 10)
    }

    func testTrailingToolbarSurvivesDrillDown() throws {
        app.assertExists(tile("Series"), within: 60)
        tile("Series").tap()
        app.assertExists(tile("Series/vol1"), within: 30)
        // pair / settings / ⋯menu must stay on pushed levels too —
        // Android and the web client keep the same cluster visible at
        // every depth (pre-fix it was root-only).
        app.assertExists(app.buttons["pairBtn"], within: 10,
                         "pairBtn missing on drilled level")
        app.assertExists(app.buttons["settingsBtn"], within: 10,
                         "settingsBtn missing on drilled level")
        app.assertExists(app.buttons["layoutMenuBtn"], within: 10,
                         "layoutMenuBtn missing on drilled level")
        // And the menu still functions there — the 表示 picker opens.
        app.buttons["layoutMenuBtn"].tap()
        app.assertExists(app.buttons["リスト"], within: 10,
                         "layout menu did not open on drilled level")
    }

    func testOfflineButtonPresent() throws {
        app.assertExists(tile("Series"), within: 60)
        app.assertExists(
            app.buttons["offlineBtn:Series"], within: 15,
            "offline download button missing on folder tile")
        app.assertExists(
            app.buttons["offlineBtn:Other"], within: 10,
            "offline download button missing on image-only tile")
    }

    /// spec 7.4: a folder name matches locally even though the server's
    /// metadata index knows nothing about the fixture — "vol" finds both
    /// volumes under Series in the フォルダ名で一致 section.
    func testLocalFolderNameSearch() throws {
        app.assertExists(tile("Series"), within: 60)
        let field = openSearchField()
        app.typeTextReliably("vol", into: field)

        app.assertExists(app.staticTexts["フォルダ名で一致"], within: 30,
                         "local folder-name section missing")
        app.assertExists(tile("Series/vol1"), within: 10,
                         "Series/vol1 not offered as a folder-name match")
        app.assertExists(tile("Series/vol2"), within: 10)
        XCTAssertFalse(app.staticTexts["一致する結果がありません"].exists,
                       "empty state shown although folders matched")
        XCTAssertFalse(tile("Series").exists,
                       "browse grid still present while search is active")
    }

    /// spec 7.5: with nothing downloaded (-uitestReset wipes Documents)
    /// the ダウンロード tab shows its empty state.
    func testDownloadsTabShowsEmptyState() throws {
        try launchWithNothingRead()
        app.assertExists(tile("Series"), within: 60)
        app.tapTab("ダウンロード")
        app.assertExists(app.staticTexts["ダウンロード済みの作品はありません"],
                         within: 15, "downloads empty state missing")
    }

    /// A download's state reaches every view that shows it: the tile's
    /// button, the library menu's storage row and the ダウンロード tab.
    /// `OfflineStore` is observed per property, so a view re-renders only
    /// for what it read — one that stopped reading what it shows would
    /// keep showing the state before the download.
    func testDownloadReachesTheButtonTheMenuAndTheDownloadsTab() throws {
        try launchWithNothingRead()
        app.assertExists(tile("Other"), within: 60)
        let button = app.buttons["offlineBtn:Other"]
        app.assertExists(button, within: 15, "download button missing")
        XCTAssertEqual(button.label, "ダウンロード")
        button.tap()
        app.assertLabel("offlineBtn:Other", in: app.buttons, equals: "完了（タップで削除確認）",
                        within: 30, "the button never showed the finished download (label: \(button.label))")

        app.buttons["layoutMenuBtn"].tap()
        let storage = app.descendants(matching: .any).matching(NSPredicate(
            format: "label BEGINSWITH %@", "オフライン: 1 作品")).firstMatch
        app.assertExists(storage, within: 10, "the library menu does not count the download")
        // A tap outside closes the menu; it does not reach what is below.
        app.navigationBars.firstMatch
            .coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        app.assertGone(storage, within: 10, "the library menu did not close")

        app.tapTab("ダウンロード")
        let row = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@", "downloadRow:")).firstMatch
        app.assertExists(row, within: 15, "the downloads tab does not list the download")
        let complete = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "downloadRow:", "完了")).firstMatch
        app.assertExists(complete, within: 10,
                         "the downloads row does not show it finished (label: \(row.label))")
    }

    // MARK: - Browse grid (UICollectionView + hosted cells)

    private var counter: XCUIElement { app.staticTexts["readerCounter"] }

    /// Wait until the reader's page counter reads `text` (the chrome is
    /// shown on open, so no reveal tap is needed here).
    private func expectCounter(_ text: String, file: StaticString = #filePath,
                               line: UInt = #line) {
        let match = app.staticTexts.matching(NSPredicate(
            format: "identifier == %@ AND label == %@", "readerCounter", text)).firstMatch
        app.assertExists(match, within: 60,
                         "reader counter never read '\(text)'"
                             + (counter.exists ? " (was '\(counter.label)')" : ""),
                         file: file, line: line)
    }

    private func closeReader() {
        let close = app.buttons["readerClose"]
        app.assertExists(close, within: 15)
        close.tap()
        app.assertGone(close, within: 10, "reader cover did not dismiss")
    }

    /// The pushed level's own filter field (`この階層を検索`). It sits in
    /// the navigation bar's drawer, hidden until the content is pulled
    /// down a little — which only works while the grid is linked to the
    /// navigation item as its content scroll view.
    private func levelSearchField() -> XCUIElement {
        let field = app.searchFields.matching(NSPredicate(
            format: "placeholderValue == %@", "この階層を検索")).firstMatch
        if field.waitForExistence(timeout: 3), field.isHittable { return field }
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: end)
        app.assertExists(field, within: 10,
                         "pulling the level down did not reveal its filter field")
        return field
    }

    /// #390 regression: after the level's items change (one filtered away
    /// and brought back — vol1 is inserted in front of vol2, whose cell
    /// moves), a tap must open the tile drawn under the finger, not its
    /// neighbour. The old grid recreated itself on every such change to
    /// dodge stale hit regions; this one keeps its cells.
    func testTapsLandOnTheRightTileAfterItemsChange() throws {
        app.assertExists(tile("Series"), within: 60)
        tile("Series").tap()
        app.assertExists(tile("Series/vol1"), within: 30)
        app.assertExists(tile("Series/vol2"), within: 15)

        let field = levelSearchField()
        app.typeTextReliably("2", into: field)
        app.assertGone(tile("Series/vol1"), within: 15, "filter did not narrow the level")
        app.assertExists(tile("Series/vol2"), within: 10)
        app.clearTextInput(field)
        app.assertExists(tile("Series/vol1"), within: 15, "vol1 did not come back")
        app.assertExists(tile("Series/vol2"), within: 10)

        tile("Series/vol1").tap()
        expectCounter("1 / 3")          // vol1 has 3 pages, vol2 has 2
        closeReader()
        app.assertExists(tile("Series/vol2"), within: 30)
        tile("Series/vol2").tap()
        expectCounter("1 / 2")
    }

    /// spec 7.2 long-press menu, from a UIKit-hosted cell: 読む /
    /// 最初から読む / download; "最初から読む" on a series opens its
    /// first volume at page 1.
    func testLongPressMenuOnTile() throws {
        app.assertExists(tile("Series"), within: 60)
        tile("Series").press(forDuration: 1.2)
        let fromStart = app.buttons["最初から読む"]
        app.assertExists(fromStart, within: 10, "long-press menu did not open")
        XCTAssertTrue(app.buttons["読む"].exists, "menu lacks 読む")
        fromStart.tap()
        expectCounter("1 / 3")
    }

    /// 削除 in a tile's long-press menu asks first, like the Downloads tab
    /// (it removed the download at once): キャンセル keeps it, 削除 removes it.
    func testLongPressDeleteAsksFirst() throws {
        app.assertExists(tile("Other"), within: 60)
        let button = app.buttons["offlineBtn:Other"]
        app.assertExists(button, within: 15, "download button missing")
        button.tap()
        app.assertLabel("offlineBtn:Other", in: app.buttons, equals: "完了（タップで削除確認）",
                        within: 30, "the download did not finish (label: \(button.label))")

        let question = app.staticTexts["「Other」を削除しますか？"]
        tile("Other").press(forDuration: 1.2)
        let menuDelete = app.buttons["削除"]
        app.assertExists(menuDelete, within: 10, "long-press menu lacks 削除")
        menuDelete.tap()
        app.assertExists(question, within: 10, "削除 did not ask first")
        // On iPhone the dialog is a popover by the tile with no cancel
        // button: a tap outside it (the empty grid below) cancels.
        let cancel = app.buttons["キャンセル"].firstMatch
        if cancel.exists {
            cancel.tap()
        } else {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6)).tap()
        }
        app.assertGone(question, within: 10, "the confirmation did not close")
        XCTAssertEqual(button.label, "完了（タップで削除確認）", "キャンセル deleted the download")

        tile("Other").press(forDuration: 1.2)
        app.assertExists(menuDelete, within: 10, "long-press menu lacks 削除")
        menuDelete.tap()
        app.assertExists(question, within: 10, "削除 did not ask first")
        app.buttons["削除"].firstMatch.tap()
        app.assertLabel("offlineBtn:Other", in: app.buttons, equals: "ダウンロード",
                        within: 15, "confirmed 削除 did not remove the download (label: \(button.label))")
    }

    /// Pull to refresh on a level: the control runs (tree + visibility
    /// re-fetch) and the grid stays usable afterwards.
    func testPullToRefreshKeepsGridUsable() throws {
        app.assertExists(tile("Series"), within: 60)
        let grid = app.collectionViews.firstMatch
        app.assertExists(grid, within: 10, "browse grid is not a collection view")
        let start = grid.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15))
        let end = grid.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
        start.press(forDuration: 0.05, thenDragTo: end)
        app.assertExists(tile("Series"), within: 30)
        app.assertExists(tile("Other"), within: 10)
        tile("Series").tap()
        app.assertExists(tile("Series/vol1"), within: 30,
                         "grid did not drill down after a refresh")
    }

    /// spec 7.2: reading a volume puts it on the continue shelf at the
    /// top of the library root.
    func testContinueShelfAppearsAfterReading() throws {
        app.assertExists(tile("Series"), within: 60)
        XCTAssertFalse(app.buttons["resume:Series/vol1"].exists,
                       "fresh install must not show a resume card")
        tile("Series").tap()
        app.assertExists(tile("Series/vol1"), within: 30)
        tile("Series/vol1").tap()
        let counter = app.staticTexts["readerCounter"]
        app.assertExists(counter, within: 60, "reader never opened")

        // Left 30% zone = forward (tapForwardLeft default) → page 2.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5)).tap()

        // The first page turn hides the chrome (it may animate out, so
        // let it settle); a center tap brings readerClose back.
        let close = app.buttons["readerClose"]
        _ = close.waitForNonExistence(timeout: 3)
        if !close.exists {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        app.assertExists(close, within: 10, "readerClose never reappeared")
        close.tap()
        app.assertGone(close, within: 10, "reader cover did not dismiss")

        // Back to the root, where the shelf lives.
        app.assertExists(tile("Series/vol1"), within: 30)
        app.tapNavigationBack()
        app.assertExists(tile("Series"), within: 30, "root level never returned")

        let shelf = app.descendants(matching: .any)
            .matching(identifier: "continueShelf").firstMatch
        app.assertExists(shelf, within: 15, "continue shelf missing after reading")
        app.assertExists(app.buttons["resume:Series/vol1"], within: 10,
                         "resume card for Series/vol1 missing")
    }

    /// Two volumes read on another device are on the shelf once the app is
    /// back in front, and open where that device left them.
    func testPositionsFromAnotherDeviceReachTheShelf() throws {
        app.terminate()
        try fromServer("forget") { try await Server.forget() }
        UITestSupport.launch(app)
        app.assertExists(tile("Series"), within: 60)
        XCTAssertFalse(app.buttons["resume:Series/vol1"].exists)
        // vol1 last: an older volume that stopped one page short of its end
        // counts as finished and is not taken.
        try fromServer("put both volumes") {
            try await Server.put("Series/vol2", page: 0, of: 2)
            try await Server.put("Series/vol1", page: 1, of: 3)
        }
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 15)
                      || app.state == .runningBackgroundSuspended)
        app.activate()
        app.assertExists(app.buttons["resume:Series/vol1"], within: 30, "vol1 never arrived")
        app.assertExists(app.buttons["resume:Series/vol2"], within: 10, "vol2 never arrived")
        app.buttons["resume:Series/vol1"].tap()
        expectCounter("2 / 3")
        // The next test must not open vol1 where this one left it.
        app.terminate()
        try fromServer("forget") { try await Server.forget() }
    }

    // MARK: - Launch

    private func openVol1() {
        app.assertExists(tile("Series"), within: 60)
        tile("Series").tap()
        app.assertExists(tile("Series/vol1"), within: 30)
        tile("Series/vol1").tap()
        expectCounter("1 / 3")
    }

    /// Turns `pages` pages forward (left edge) and reads the counter there.
    /// The first turn hides the chrome; a centre tap brings it back, but
    /// not while it could still be one more tap of the turning.
    private func turnForward(_ pages: Int, to text: String) {
        for _ in 0..<pages {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5)).tap()
        }
        app.assertGone(counter, within: 10, "chrome did not hide on the first page turn")
        for _ in 0..<5 where !counter.exists {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            _ = counter.waitForExistence(timeout: 2)
        }
        expectCounter(text)
    }

    /// A pixel of the element's screenshot, `y` points below its top, halfway
    /// across; nil while there is none.
    private func pixel(of element: XCUIElement, y: CGFloat) -> (r: Int, g: Int, b: Int)? {
        guard element.exists, let shot = element.screenshot().image.cgImage,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: shot.width, height: shot.height,
                                      bitsPerComponent: 8, bytesPerRow: shot.width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.draw(shot, in: CGRect(x: 0, y: 0, width: shot.width, height: shot.height))
        guard let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let row = Int(y * CGFloat(shot.width) / element.frame.width)
        guard row < shot.height else { return nil }
        let at = (row * shot.width + shot.width / 2) * 4
        return (Int(bytes[at]), Int(bytes[at + 1]), Int(bytes[at + 2]))
    }

    /// The card shows the scene the reader stopped at, not the cover, and
    /// opens that page.
    func testContinueCardIsWideAndOpensWhereReadingStopped() throws {
        try fromServer("forget the positions") { try await Server.forget() }
        openVol1()
        turnForward(1, to: "2 / 3")
        closeReader()
        app.assertExists(tile("Series/vol1"), within: 30)
        app.tapNavigationBack()

        let card = app.buttons["resume:Series/vol1"]
        app.assertExists(card, within: 30, "resume card for Series/vol1 missing")
        XCTAssertEqual(card.frame.width, 260, accuracy: 1)
        XCTAssertTrue(card.label.contains("Series"), card.label)
        XCTAssertTrue(card.label.contains("vol1"), card.label)
        XCTAssertEqual(card.value as? String, "2 ページ目 / 3")

        // Page 2 is dark red. The cover, page 1, is black.
        var seen = pixel(of: card, y: 73)
        func isRed() -> Bool { seen.map { $0.r >= $0.g + 30 && $0.r >= $0.b + 30 } ?? false }
        let end = Date().addingTimeInterval(10)
        while !isRed(), Date() < end {
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
            seen = pixel(of: card, y: 73)
        }
        XCTAssertTrue(isRed(), "the card does not show page 2: \(String(describing: seen))")

        card.tap()
        expectCounter("2 / 3")
    }

    /// A book opened from its card at the top of the library closes into the
    /// folder it is in, with the way back up.
    func testABookFromTheContinueShelfClosesIntoItsFolder() throws {
        try fromServer("forget the positions") { try await Server.forget() }
        openVol1()
        turnForward(1, to: "2 / 3")
        closeReader()
        app.assertExists(tile("Series/vol1"), within: 30)
        app.tapNavigationBack()

        let card = app.buttons["resume:Series/vol1"]
        app.assertExists(card, within: 30, "resume card for Series/vol1 missing")
        card.tap()
        expectCounter("2 / 3")
        closeReader()
        app.assertExists(tile("Series/vol2"), within: 10, "closing did not lead to the folder")
        app.assertExists(tile("Series/vol1"), within: 5)
        XCTAssertFalse(card.exists, "the top of the library is still there")

        app.tapNavigationBack()
        app.assertExists(card, within: 10, "no way back to the top")
        app.assertExists(tile("Other"), within: 10)
    }

    /// The app comes back to the page being read without a tap, and to the
    /// folder of that book once it is closed.
    func testRelaunchOpensTheBookBeingRead() throws {
        try fromServer("forget the positions") { try await Server.forget() }
        openVol1()
        turnForward(1, to: "2 / 3")
        // The position is saved 0.5 s after the turn.
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        app.terminate()

        UITestSupport.launch(app, reset: false)
        expectCounter("2 / 3")
        closeReader()
        app.assertExists(tile("Series/vol1"), within: 30, "closing did not lead to the folder")
    }

    /// A book read to its last page is not opened again.
    func testRelaunchAfterTheLastPageShowsTheShelf() throws {
        try fromServer("forget the positions") { try await Server.forget() }
        openVol1()
        turnForward(2, to: "3 / 3")
        closeReader()
        app.terminate()

        UITestSupport.launch(app, reset: false)
        app.assertExists(tile("Series"), within: 60, "the shelf did not come up")
        XCTAssertFalse(app.buttons["readerClose"].waitForExistence(timeout: 2),
                       "a finished book was opened")
        XCTAssertFalse(counter.exists, "a finished book was opened")
    }

    // MARK: - Light

    /// 明るさ in the reader: the paper and 「さらに暗く」. The dark lies over
    /// the shelf as well, lets touches through, and both settings are still
    /// there after a new start.
    func testShadeCoversTheShelfAndSurvivesRelaunch() throws {
        app.terminate()
        try fromServer("the server forgot every position") { try await Server.forget() }
        addTeardownBlock {
            MainActor.assumeIsolated {
                self.app.terminate()
                _ = try? self.fromServer("the server forgot every position") {
                    try await Server.forget()
                }
            }
        }
        UITestSupport.launch(app)

        let light = app.buttons["readerLightBtn"]
        let paper = app.segmentedControls["readerPaper"]
        let shade = app.sliders["readerShade"]
        func openSeries() {
            app.assertExists(tile("Series"), within: 60)
            tile("Series").tap()
            app.assertExists(tile("Series/vol1"), within: 30)
            app.assertExists(tile("Series/vol2"), within: 15)
            // The push and the covers.
            RunLoop.current.run(until: Date().addingTimeInterval(2))
        }
        func openLight() {
            tile("Series/vol1").tap()
            app.assertExists(light, within: 60, "no button for the light")
            light.tap()
            app.assertExists(paper, within: 10, "the paper is missing")
            app.assertExists(shade, within: 10, "the slider is missing")
        }
        func choices() -> [(label: String, isSelected: Bool)] {
            paper.buttons.allElementsBoundByIndex.map { ($0.label, $0.isSelected) }
        }

        openSeries()
        let before = try Display.luminance()
        openLight()
        XCTAssertEqual(choices().map(\.label), ["自動", "白", "生成り", "夜"])
        XCTAssertEqual(choices().filter(\.isSelected).map(\.label), ["自動"])
        paper.buttons["夜"].tap()
        shade.adjust(toNormalizedSliderPosition: 1)
        light.tap()
        app.assertGone(shade, within: 10, "a second press did not close the light")
        closeReader()
        app.assertExists(tile("Series/vol1"), within: 30)
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        let dark = try Display.luminance()
        XCTAssertLessThanOrEqual(dark, before / 2, "the shelf is not covered")

        app.terminate()
        UITestSupport.launch(app, reset: false)
        // The app may open the book it was closed with.
        let close = app.buttons["readerClose"]
        let either = app.buttons.matching(NSPredicate(
            format: "identifier == 'readerClose' OR identifier == 'tile:Series'")).firstMatch
        app.assertExists(either, within: 60, "neither the shelf nor a book after the relaunch")
        if close.exists { closeReader() }
        if !tile("Series/vol1").exists { openSeries() }
        let again = try Display.luminance()
        XCTAssertLessThanOrEqual(again, before / 2, "the dark is gone after the relaunch")
        openLight()
        XCTAssertEqual(choices().filter(\.isSelected).map(\.label), ["夜"])
        let value = try XCTUnwrap(shade.value as? String)
        let percent = try XCTUnwrap(Double(value.filter { $0.isNumber || $0 == "." }), value)
        XCTAssertGreaterThanOrEqual(percent, 90, value)
    }

    // MARK: - 並べ替え

    /// Wait until the tile `a` stands before the tile `b`.
    private func expect(_ a: String, before b: String, file: StaticString = #filePath,
                        line: UInt = #line) {
        app.assertExists(tile(a), within: 60, file: file, line: line)
        app.assertExists(tile(b), within: 15, file: file, line: line)
        var frames = (CGRect.zero, CGRect.zero)
        for _ in 0..<30 {
            frames = (tile(a).frame, tile(b).frame)
            let sameRow = abs(frames.0.minY - frames.1.minY) < frames.0.height / 2
            if sameRow ? frames.0.minX < frames.1.minX : frames.0.minY < frames.1.minY { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }
        app.attachUIState()
        XCTFail("\(a) \(frames.0) does not stand before \(b) \(frames.1)", file: file, line: line)
    }

    /// Open ⋯ > 並べ替え.
    private func openSortMenu() {
        app.buttons["layoutMenuBtn"].tap()
        let sort = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "並べ替え")).firstMatch
        app.assertExists(sort, within: 10, "the ⋯ menu does not offer 並べ替え")
        sort.tap()
    }

    func testSortMenuReordersAndSurvivesRelaunch() throws {
        try fromServer("the positions are gone") { try await Server.forget() }
        UITestSupport.launch(app)
        // By reading: おてへる, せりえす.
        expect("Other", before: "Series")

        // The same menu on the level below; the order there stays.
        tile("Series").tap()
        app.assertExists(tile("Series/vol1"), within: 30)
        openSortMenu()
        let names = ["題名（読み順）", "届いた順", "読んだ順"]
        for name in names { app.assertExists(app.buttons[name], within: 10, "\(name) is not offered") }
        XCTAssertEqual(names.map { app.buttons[$0].frame.minY },
                       names.map { app.buttons[$0].frame.minY }.sorted(), "from top to bottom")
        app.buttons["題名（読み順）"].tap()

        // Read a page of the first volume.
        app.assertExists(tile("Series/vol1"), within: 15)
        tile("Series/vol1").tap()
        expectCounter("1 / 3")
        turnForward(1, to: "2 / 3")
        closeReader()

        app.assertExists(tile("Series/vol1"), within: 30)
        app.tapNavigationBack()
        expect("Other", before: "Series")
        openSortMenu()
        app.assertExists(app.buttons["読んだ順"], within: 10)
        app.buttons["読んだ順"].tap()
        expect("Series", before: "Other")

        app.terminate()
        UITestSupport.launch(app, reset: false)
        // The app may begin with the book that was being read, which closes
        // into its folder.
        let begun = app.buttons.matching(NSPredicate(
            format: "identifier IN %@", ["readerClose", "tile:Series"])).firstMatch
        app.assertExists(begun, within: 60, "neither the library nor the reader came up")
        if app.buttons["readerClose"].waitForExistence(timeout: 5) {
            closeReader()
            app.assertExists(tile("Series/vol1"), within: 30)
            app.tapNavigationBack()
        }
        expect("Series", before: "Other")
    }
}
