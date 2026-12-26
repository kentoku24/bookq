import XCTest

/// Volumes that come onto the device by themselves, and the room for them.
@MainActor
final class AutoKeepUITests: XCTestCase {
    private let app = XCUIApplication()

    override func setUp() async throws {
        continueAfterFailure = false
    }

    /// Nobody has read anything yet, neither here nor on another device.
    private func startOver() throws {
        try fromServer("the positions are gone") { try await Server.forget() }
        UITestSupport.launch(app)
    }

    private func tile(_ path: String) -> XCUIElement { app.buttons["tile:\(path)"] }

    /// The row of the downloads list once it says all of `words`.
    private func expectRow(_ work: String, says words: String..., within seconds: TimeInterval,
                           file: StaticString = #filePath, line: UInt = #line) {
        let row = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@", "downloadRow:\(work)"))
        let match = row.matching(NSCompoundPredicate(andPredicateWithSubpredicates: words.map {
            NSPredicate(format: "label CONTAINS %@", $0)
        })).firstMatch
        app.assertExists(match, within: seconds,
                         "the row of \(work) does not say \(words)"
                             + (row.firstMatch.exists ? " (it says: \(row.firstMatch.label))" : ""),
                         file: file, line: line)
    }

    func testReadingPutsTheVolumeAndTheNextOnTheDevice() throws {
        try startOver()
        app.assertExists(tile("Series"), within: 60)
        tile("Series").tap()
        app.assertExists(tile("Series/vol1"), within: 15)
        tile("Series/vol1").tap()
        let counter = app.staticTexts["readerCounter"]
        app.assertExists(counter, within: 60, "the reader never opened")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5)).tap()
        // The turn hides the controls; a tap in the middle shows them.
        app.assertGone(counter, within: 20, "the page did not turn")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        app.assertLabel("readerCounter", in: app.staticTexts, equals: "2 / 3", within: 20)
        let close = app.buttons["readerClose"]
        app.assertExists(close, within: 10)
        close.tap()
        app.assertGone(close, within: 10, "the reader did not close")

        app.tapTab("ダウンロード")
        expectRow("Series", says: "自動保存", "5 ページ", "2 冊", within: 60)
    }

    private var room: XCUIElement { app.buttons["keptRoom"].firstMatch }

    private func openRoomSetting() {
        let settings = app.buttons["settingsBtn"]
        app.assertExists(settings, within: 60)
        settings.tap()
        app.assertExists(app.buttons["settingsDone"], within: 10)
        for _ in 0..<8 where !(room.exists && room.isHittable) { app.swipeUp() }
        app.assertExists(room, within: 5, "the settings do not offer the room")
    }

    private func expectRoom(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        let match = app.buttons.matching(NSPredicate(
            format: "identifier == %@ AND (label CONTAINS %@ OR value CONTAINS %@)",
            "keptRoom", text, text)).firstMatch
        app.assertExists(match, within: 10, "the room is not \(text) (it is: \(room.label))",
                         file: file, line: line)
    }

    func testRoomAndDownloadsSurviveARelaunch() throws {
        try startOver()
        openRoomSetting()
        expectRoom("4 GB まで")
        room.tap()
        let least = app.buttons["1 GB まで"].firstMatch
        app.assertExists(least, within: 10, "no choice of 1 GB")
        least.tap()
        expectRoom("1 GB まで")
        app.buttons["settingsDone"].tap()

        let button = app.buttons["offlineBtn:Other"]
        app.assertExists(button, within: 30)
        button.tap()
        app.assertLabel("offlineBtn:Other", in: app.buttons, equals: "完了（タップで削除確認）",
                        within: 30, "the download never finished (label: \(button.label))")

        app.terminate()
        UITestSupport.launch(app, reset: false)
        openRoomSetting()
        expectRoom("1 GB まで")
        for text in ["ダウンロードした分", "自動で保存した分", "合計"] {
            let row = app.descendants(matching: .any).matching(NSPredicate(
                format: "label CONTAINS %@", text)).firstMatch
            app.assertExists(row, within: 5, "the settings do not tell \(text)")
        }
        app.buttons["settingsDone"].tap()
        app.tapTab("ダウンロード")
        expectRow("Other", says: "ダウンロード済み", "完了", within: 20)
    }
}
