import BookqCore
import XCTest
@testable import Bookq

/// Closing a book leads to the level with its tile, whatever it was opened
/// from: a card of 続きを読む, a search result, a download, the last launch.
@MainActor
final class ReaderCloseTests: XCTestCase {
    private let host = "reader-close.test"
    private var dir: URL!

    override func setUp() async throws {
        UserDefaults.standard.removeObject(forKey: "serverURL")
        StubURLProtocol.reset()
        LibraryStore.removeSnapshot(host: host)
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    override func tearDown() async throws {
        LibraryStore.removeSnapshot(host: host)
        try? FileManager.default.removeItem(at: dir)
        StubURLProtocol.reset()
    }

    nonisolated private static func folder(_ name: String, _ children: [[String: Any]] = [page()])
        -> [String: Any] {
        ["name": name, "type": "folder", "children": children]
    }

    nonisolated private static func page() -> [String: Any] { ["name": "p1.jpg", "type": "image"] }

    /// `Flat/Only` is one node, as the server sends a chain of single folders.
    /// `Mixed` has pages of its own beside a volume.
    private func app() async -> AppModel {
        StubURLProtocol.handler = { _ in
            StubURLProtocol.json(["kind": "tree", "generation": 1, "nodes": [
                Self.folder("Author", [Self.folder("Series", [Self.folder("vol1"), Self.folder("vol2")]),
                                       Self.folder("Alone")]),
                Self.folder("Flat/Only", [Self.folder("a"), Self.folder("b")]),
                Self.folder("Mixed", [Self.page(), Self.folder("extra")]),
                Self.folder("Other"),
            ]])
        }
        let model = AppModel(visibilityCache: dir)
        let library = LibraryStore(api: StubURLProtocol.api(host: host))
        await library.load()
        model.library = library
        model.visibility.testApply(owner: "o1", revision: 1, roots: [])
        return model
    }

    private func levels(_ model: AppModel) -> [String] { model.navPath.map(\.path) }

    private func close(_ path: String, in model: AppModel) {
        model.openReader = .solo(path: path, fromStart: false)
        model.closeSoloReader()
        XCTAssertNil(model.openReader)
    }

    func testABookOpenedAtTheTopClosesIntoItsFolder() async {
        let model = await app()
        for (book, expected) in [
            ("Author/Series/vol1", ["Author", "Author/Series"]),
            ("Author/Alone", ["Author"]),
            ("Flat/Only/b", ["Flat/Only"]),
            ("Mixed", ["Mixed"]),
            ("Mixed/extra", ["Mixed"]),
            ("Other", []),
            ("", []),
        ] {
            model.navPath = []
            close(book, in: model)
            XCTAssertEqual(levels(model), expected, book)
        }
    }

    func testAnotherLevelGivesWayToTheOneOfTheBook() async {
        let model = await app()
        model.showLevel("Flat/Only", chain: [])
        close("Author/Series/vol1", in: model)
        XCTAssertEqual(levels(model), ["Author", "Author/Series"])
        close("Other", in: model)
        XCTAssertEqual(levels(model), [])
    }

    /// Reading on from volume to volume can lead out of the folder.
    func testTheVolumeReadLastCounts() async {
        let model = await app()
        model.openReader = .solo(path: "Author/Series/vol1", fromStart: false)
        model.readerReads("Flat/Only/a")
        model.closeSoloReader()
        XCTAssertEqual(levels(model), ["Flat/Only"])
    }

    /// A finger takes the reader down: the folder is behind it, and the book
    /// stays open until the finger says so.
    func testTheFolderIsBehindTheReaderBeforeItCloses() async {
        let model = await app()
        model.openReader = .solo(path: "Author/Series/vol1", fromStart: false)
        model.readerReads("Flat/Only/a")
        model.uncoverShelf()
        XCTAssertEqual(levels(model), ["Flat/Only"])
        XCTAssertNotNil(model.openReader)
        XCTAssertTrue(model.isShelfUncovered)
        model.coverShelf()
        XCTAssertFalse(model.isShelfUncovered)
        model.uncoverShelf()
        model.closeSoloReader()
        XCTAssertFalse(model.isShelfUncovered)
    }

    func testAFolderThatIsGoneLeadsToTheNearestOneLeft() async {
        let model = await app()
        close("Author/Gone/vol1", in: model)
        XCTAssertEqual(levels(model), ["Author"])
    }

    func testTheLibraryComesUpInPlaceOfTheDownloads() async {
        let model = await app()
        model.tab = .downloads
        close("Author/Series/vol1", in: model)
        XCTAssertEqual(model.tab, .library)
    }

    /// The results stand where the top of the library is.
    func testSearchResultsGoWhenTheBookIsAtTheTop() async {
        let model = await app()
        await model.search.search("Other")
        XCTAssertTrue(model.search.active)
        close("Other", in: model)
        XCTAssertFalse(model.search.active)
    }

    /// Where a hidden book is stays untold.
    func testAHiddenBookMovesNothing() async {
        let model = await app()
        model.openReader = .solo(path: "Author/Series/vol1", fromStart: false)
        model.visibility.testApply(owner: "o1", revision: 2, roots: ["Author"])
        XCTAssertNil(model.openReader)
        XCTAssertEqual(levels(model), [])
    }
}
