import XCTest

/// The walkable shelf, end to end, over the same fixture as
/// `LibraryUITests` (Series/vol1 + vol2, Other). The books are drawn by
/// Metal; what the tests touch are the accessibility elements over them,
/// at the frames a finger would hit.
@MainActor
final class ShelfUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
        app = XCUIApplication()
        UITestSupport.launch(app, shelf: true)
        app.assertExists(app.scrollViews["shelf"], within: 60, "the shelf never appeared")
    }

    private func book(_ path: String) -> XCUIElement { app.buttons["tile:\(path)"] }

    /// A tap takes the book out and opens the reader; closing puts it
    /// back, and the shelf takes the next tap.
    func testABookOpensAndGoesBack() throws {
        app.assertExists(book("Other"), within: 30)
        book("Other").tap()
        app.assertExists(app.buttons["readerClose"], within: 30, "the reader did not open")
        app.buttons["readerClose"].tap()
        app.assertGone(app.buttons["readerClose"], within: 10, "the reader did not close")
        // It was read: it stands under 続きを読む now, too.
        app.assertExists(app.buttons["resume:Other"], within: 15, "no 続きを読む row")
        app.assertExists(book("Other"), within: 15)
        book("Other").tap()
        app.assertExists(app.buttons["readerClose"], within: 30, "the shelf took no second tap")
    }

    /// A series opens the next room; its button opens the first volume;
    /// back leads to the room before.
    func testAFolderIsTheNextRoom() throws {
        app.assertExists(book("Series"), within: 30)
        book("Series").tap()
        app.assertExists(book("Series/vol1"), within: 30, "no next room")
        app.assertExists(book("Series/vol2"), within: 10)
        app.buttons["seriesPrimaryBtn"].tap()
        app.assertExists(app.buttons["readerClose"], within: 30, "the primary button opened nothing")
        app.buttons["readerClose"].tap()
        app.assertExists(book("Series/vol1"), within: 30, "closing left the room")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        app.assertExists(book("Series"), within: 30, "back did not lead to the first room")
        book("Series").tap()
        app.assertExists(book("Series/vol1"), within: 30, "the first room took no second tap")
    }

    func testLongPressMenu() throws {
        app.assertExists(book("Series"), within: 30)
        book("Series").press(forDuration: 1.2)
        let fromStart = app.buttons["最初から読む"]
        app.assertExists(fromStart, within: 10, "long-press menu did not open")
        fromStart.tap()
        app.assertExists(app.buttons["readerClose"], within: 30, "the menu opened nothing")
    }

    /// Filtering a level keeps the shelf; what is left can be opened.
    func testFilteringALevel() throws {
        book("Series").tap()
        app.assertExists(book("Series/vol1"), within: 30)
        let field = app.searchFields.firstMatch
        app.assertExists(field, within: 10)
        app.typeTextReliably("vol2", into: field)
        app.assertGone(book("Series/vol1"), within: 10, "vol1 still stands there")
        app.assertExists(book("Series/vol2"), within: 10)
    }
}
