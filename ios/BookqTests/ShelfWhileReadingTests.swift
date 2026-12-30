import BookqCore
import Combine
import XCTest
@testable import Bookq

/// A book lies over the shelf, and every page read in it is stored. The shelf
/// is drawn from those positions: drawn again with every page, out of sight,
/// it held up the next page's slide (#766).
@MainActor
final class ShelfWhileReadingTests: XCTestCase {
    nonisolated private static let scope = "shelf-while-reading.test|anon"
    private var suiteName = ""
    private var defaults: UserDefaults!
    private var progress: ReadingProgressStore!
    private var root: URL!
    private var drawn = 0
    private var watch: AnyCancellable?

    override func setUp() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.handler = { request in
            request.url?.path.hasSuffix("api/v1/images") == true
                ? StubURLProtocol.json(["images": Self.pages])
                : StubURLProtocol.json([:])
        }
        suiteName = "ShelfWhileReadingTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent(suiteName, isDirectory: true)
        UserDefaults.standard.removeObject(forKey: ReadingProgressStore.storageKey(scope: Self.scope))
        progress = ReadingProgressStore(scopeProvider: { Self.scope })
        drawn = 0
        watch = progress.objectWillChange.sink { [weak self] in self?.drawn += 1 }
    }

    override func tearDown() async throws {
        watch = nil
        defaults.removePersistentDomain(forName: suiteName)
        UserDefaults.standard.removeObject(forKey: ReadingProgressStore.storageKey(scope: Self.scope))
        try? FileManager.default.removeItem(at: root)
        StubURLProtocol.reset()
    }

    func testTheShelfInSightFollowsEveryPosition() {
        progress.record(path: "A", page: 1, total: 9)
        progress.record(path: "A", page: 2, total: 9)
        XCTAssertEqual(drawn, 2)
        // The same place again is nothing new.
        progress.record(path: "A", page: 2, total: 9)
        XCTAssertEqual(drawn, 2)
    }

    /// The positions themselves are there at once, for everybody who asks.
    /// `AutoKeeper` hears of them with the shelf.
    func testACoveredShelfHearsNothingUntilItIsSeenAgain() {
        var heard: [Int?] = []
        let told = progress.$shelfEntries.dropFirst().sink { heard.append($0["A"]?.page) }
        defer { told.cancel() }
        progress.isShelfCovered = true
        for page in 1...3 { progress.record(path: "A", page: page, total: 9) }
        XCTAssertEqual(drawn, 0)
        XCTAssertEqual(progress.entries["A"]?.page, 3)
        XCTAssertEqual(heard, [])
        progress.isShelfCovered = false
        XCTAssertEqual(drawn, 1)
        XCTAssertEqual(heard, [3])
        progress.record(path: "A", page: 4, total: 9)
        XCTAssertEqual(drawn, 2)
    }

    func testAShelfThatMissedNothingIsLeftAlone() {
        progress.isShelfCovered = true
        progress.tellShelf()
        progress.isShelfCovered = false
        XCTAssertEqual(drawn, 0)
    }

    /// Whoever's positions these are now: the shelf must not go on showing
    /// the last account's.
    func testAnotherAccountsPositionsAreToldAtOnce() {
        progress.isShelfCovered = true
        progress.record(path: "A", page: 1, total: 9)
        XCTAssertEqual(drawn, 0)
        progress.load()
        XCTAssertEqual(drawn, 1)
    }

    /// The presentation host says when a reader is up (`MainTabView`).
    func testTheAppCoversTheShelfWhileAReaderIsUp() {
        let model = AppModel()
        model.setReaderPresented(true)
        XCTAssertTrue(model.progress.isShelfCovered)
        model.setReaderPresented(false)
        XCTAssertFalse(model.progress.isShelfCovered)
    }

    /// In order by the time the book is closed, but never while something
    /// moves: a turn, a finger, a long page gliding on.
    func testTheShelfCatchesUpOnceTheBookLiesStill() async throws {
        let engine = Engine()
        let session = await opened(engine)
        defer { session.close() }
        progress.isShelfCovered = true
        drawn = 0

        session.turn(.next)
        session.engineDidSettle(on: 1)
        engine.isSliding = true
        try await Task.sleep(for: ReaderSession.shelfDelay + .milliseconds(400))
        XCTAssertEqual(progress.entries["Other"]?.page, 1)
        XCTAssertEqual(drawn, 0, "drawn under a moving page")

        engine.isSliding = false
        try await Task.sleep(for: ReaderSession.shelfDelay + .milliseconds(400))
        XCTAssertEqual(drawn, 1)
    }

    /// The page is enlarged and read: it lies still all the same.
    func testAZoomedPageDoesNotKeepTheShelfWaiting() async throws {
        let engine = Engine()
        let session = await opened(engine)
        defer { session.close() }
        progress.isShelfCovered = true
        drawn = 0
        session.turn(.next)
        session.engineDidSettle(on: 1)
        engine.isMoving = true
        engine.isSliding = false
        try await Task.sleep(for: ReaderSession.shelfDelay + .milliseconds(400))
        XCTAssertEqual(drawn, 1)
    }

    /// Come back to by 「戻る」, a book is stored as it opens: nothing lands.
    func testTheShelfHearsOfABookThatWasOnlyOpened() async throws {
        progress.record(path: "Other", page: 2, total: 9)
        progress.record(path: "A", page: 1, total: 9)
        progress.isShelfCovered = true
        drawn = 0
        let engine = Engine()
        let session = await opened(engine, at: 2)
        defer { session.close() }
        XCTAssertEqual(session.currentIdx, 2)
        try await Task.sleep(for: ReaderSession.shelfDelay + .milliseconds(400))
        XCTAssertEqual(progress.lastRead?.path, "Other")
        XCTAssertEqual(drawn, 1)
    }

    /// Page after page, each before the shelf's time has come. Then the app is
    /// left, or the book closed: that does not wait.
    func testTheShelfWaitsForTheLastOfManyTurns() async throws {
        let engine = Engine()
        let session = await opened(engine)
        progress.isShelfCovered = true
        drawn = 0
        for spread in 1...4 {
            session.turn(.next)
            session.engineDidSettle(on: spread)
            try await Task.sleep(for: .milliseconds(700))
        }
        XCTAssertEqual(drawn, 0)
        XCTAssertGreaterThan(progress.entries["Other"]?.page ?? 0, 1, "nothing was stored on the way")
        session.flush()
        XCTAssertEqual(drawn, 1)

        session.turn(.next)
        session.engineDidSettle(on: 5)
        session.close()
        XCTAssertEqual(drawn, 2)
        XCTAssertEqual(progress.shelfEntries["Other"]?.page, 5)
        // Nothing comes after it.
        try await Task.sleep(for: ReaderSession.shelfDelay + .milliseconds(400))
        progress.isShelfCovered = false
        XCTAssertEqual(drawn, 2)
    }

    // MARK: - Fixtures

    nonisolated private static let pages = (0..<9).map { "p\($0).jpg" }

    /// At `page`, as 「戻る」 does it, or at the stored one. The session holds
    /// its engine weakly.
    private func opened(_ engine: Engine, at page: Int? = nil) async -> ReaderSession {
        let book = TreeNode(name: "Other", type: "folder",
                            children: Self.pages.map { TreeNode(name: $0, type: "image") })
        let session = ReaderSession(
            path: "Other",
            deps: .init(api: StubURLProtocol.api(), tree: [book], progress: progress,
                        offline: OfflineStore(apiProvider: { nil },
                                              root: root.appendingPathComponent("offline")),
                        originalImages: false,
                        pipeline: ImagePipeline(diskRoot: root.appendingPathComponent("images"),
                                                memoryLimitBytes: 8 * 1024 * 1024,
                                                aspectRatioFile: nil)),
            prefs: ReaderPreferences(defaults: defaults), startFromBeginning: false,
            hop: page.map { ReaderHop(path: "Other", page: $0) })
        session.engine = engine
        await session.load(viewport: CGSize(width: 390, height: 844))
        XCTAssertTrue(session.loadState == .ready)
        return session
    }

    private final class Engine: ReaderEngine {
        var isMoving = false
        var isSliding = false
        func reloadLayout(scrollTo spread: Int) {}
        func scroll(to spread: Int, animated: Bool) {}
        func resetZoom(animated: Bool) {}
        func pageGeometryChanged() {}
    }
}
