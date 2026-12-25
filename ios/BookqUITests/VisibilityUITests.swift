import XCTest

/// Hiding a work on this device, and one that another device hides while it
/// is open here.
@MainActor
final class VisibilityUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
        app = XCUIApplication()
    }

    override func tearDownWithError() throws {
        // XCTest calls this on the main thread, but does not declare it so.
        nonisolated(unsafe) let test = self
        try MainActor.assumeIsolated { try test.putBack() }
    }

    /// What is hidden here is hidden for every test that follows, so that is
    /// undone first.
    private func putBack() throws {
        for folder in ["Other", "Series"] {
            try fromServer("show \(folder)") { try await Server.hide(folder, false) }
        }
        XCTAssertEqual(try fromServer("the hidden folders") { try await Server.hiddenFolders() }, [])
        try fromServer("forget the positions") { try await Server.forget() }
    }

    private func tile(_ path: String) -> XCUIElement { app.buttons["tile:\(path)"] }
    private var counter: XCUIElement { app.staticTexts["readerCounter"] }

    /// Drags the title to the right edge: into 全表示モード and out of it.
    private func dragTheTitle() {
        let title = app.navigationBars.staticTexts["bookq"].firstMatch
        app.assertExists(title, within: 15, "no title to drag")
        let middle = title.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let edge = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: app.frame.width * 0.97, dy: title.frame.midY))
        middle.press(forDuration: 0.1, thenDragTo: edge)
    }

    func testHidingAsksFirstAndTakesTheWorkOffTheShelf() throws {
        UITestSupport.launch(app)
        app.assertExists(tile("Other"), within: 60)
        XCTAssertFalse(app.buttons["visToggle:Other"].exists, "an eye in 通常モード")
        dragTheTitle()
        let eye = app.buttons["visToggle:Other"]
        app.assertExists(eye, within: 15, "全表示モード did not start")

        let question = app.alerts.staticTexts["「Other」を棚から隠しますか？"]
        eye.tap()
        app.assertExists(question, within: 10, "the eye did not ask")
        app.assertExists(app.alerts.staticTexts.matching(NSPredicate(
            format: "label CONTAINS %@", "このサーバーを使う全員の棚から消えます。")).firstMatch, within: 5)
        app.alerts.buttons["やめる"].tap()
        app.assertGone(question, within: 10)
        XCTAssertEqual(eye.label, "非表示にする")

        tile("Other").press(forDuration: 1.2)
        let hide = app.buttons["非表示"]
        app.assertExists(hide, within: 10, "the long-press menu lacks 非表示")
        hide.tap()
        app.assertExists(question, within: 10, "the menu did not ask")
        app.alerts.buttons["隠す"].tap()
        app.assertLabel("visToggle:Other", in: app.buttons, equals: "再表示する", within: 15,
                        "the change did not arrive")

        dragTheTitle()
        app.assertGone(tile("Other"), within: 15, "the hidden work is still on the shelf")
        app.assertExists(tile("Series"), within: 15)
    }

    func testAnOpenBookClosesWhenAnotherDeviceHidesIt() throws {
        UITestSupport.launch(app)
        app.assertExists(tile("Other"), within: 60)
        tile("Other").tap()
        app.assertExists(counter, within: 60, "the reader did not open")
        app.buttons["readerSettingsBtn"].tap()
        let sheet = app.descendants(matching: .any).matching(identifier: "readerSettings").firstMatch
        app.assertExists(sheet, within: 10)
        try fromServer("hide Other") { try await Server.hide("Other") }

        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10)
            || app.wait(for: .runningBackgroundSuspended, timeout: 5))
        app.activate()
        let until = Date().addingTimeInterval(15)
        app.assertGone(sheet, within: 15, "the settings are still up")
        app.assertGone(counter, within: max(1, until.timeIntervalSinceNow), "the hidden book is still open")
        app.assertExists(tile("Series"), within: 15, "the shelf did not come back")
        XCTAssertFalse(tile("Other").exists)
        let named = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Other'"))
        XCTAssertEqual(named.count, 0, "the hidden work is still named: \(named.firstMatch.debugDescription)")
    }

    /// The question before a download is deleted names the work. It goes
    /// with the work, from the downloads (whose last row this is) and from
    /// the shelf, and does not come back with it.
    func testTheDeleteQuestionGoesWithTheHiddenWork() throws {
        UITestSupport.launch(app)
        app.assertExists(tile("Other"), within: 60)
        app.buttons["offlineBtn:Other"].tap()
        app.assertLabel("offlineBtn:Other", in: app.buttons, equals: "完了（タップで削除確認）", within: 30)
        let question = app.staticTexts["「Other」を削除しますか？"]
        let named = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Other'"))
        let delete = app.buttons["削除"].firstMatch

        app.tapTab("ダウンロード")
        let row = app.descendants(matching: .any).matching(identifier: "downloadRow:Other").firstMatch
        app.assertExists(row, within: 15)
        row.swipeLeft()
        app.assertExists(delete, within: 10)
        delete.tap()
        app.assertExists(question, within: 10, "削除 did not ask first")
        try fromServer("hide Other") { try await Server.hide("Other") }
        app.assertGone(question, within: 15, "the question outlived the work")
        app.assertExists(app.descendants(matching: .any)["downloadsEmpty"].firstMatch, within: 10)
        XCTAssertEqual(named.count, 0, "the hidden work is still named: \(named.firstMatch.debugDescription)")
        try fromServer("show Other") { try await Server.hide("Other", false) }
        app.assertExists(row, within: 15, "the download did not come back")
        XCTAssertFalse(question.exists, "the question came back")

        app.tapTab("ライブラリ")
        app.assertExists(tile("Other"), within: 15)
        tile("Other").press(forDuration: 1.2)
        app.assertExists(delete, within: 10, "long-press menu lacks 削除")
        delete.tap()
        app.assertExists(question, within: 10, "削除 did not ask first")
        try fromServer("hide Other again") { try await Server.hide("Other") }
        app.assertGone(question, within: 15, "the question outlived the work")
        app.assertGone(tile("Other"), within: 10)
        XCTAssertEqual(named.count, 0, "the hidden work is still named: \(named.firstMatch.debugDescription)")
    }

    /// The app opens the book being read by the hidden list it kept; the
    /// server's newer one closes it.
    func testABookHiddenSinceTheLastLaunchDoesNotStayOpen() throws {
        try fromServer("forget the positions") { try await Server.forget() }
        UITestSupport.launch(app)
        app.assertExists(tile("Series"), within: 60)
        tile("Series").tap()
        app.assertExists(tile("Series/vol1"), within: 30)
        tile("Series/vol1").tap()
        app.assertExists(counter, within: 60, "the reader did not open")
        // The left edge turns the page; the position is saved 0.5 s later.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5)).tap()
        _ = try fromServer("the position", within: 60) { try await Server.waits("Series/vol1", for: 1) }
        app.terminate()
        try fromServer("hide Series") { try await Server.hide("Series") }

        UITestSupport.launch(app, reset: false)
        app.assertExists(tile("Other"), within: 60, "the shelf did not come up")
        app.assertGone(counter, within: 5, "the hidden book is still open")
        app.assertGone(tile("Series"), within: 5)
        XCTAssertFalse(app.buttons["resume:Series/vol1"].exists)
    }
}
