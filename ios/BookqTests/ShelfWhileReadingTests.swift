import BookqCore
import Combine
import os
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
        progress.settle()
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

    // MARK: - The disk

    /// Whoever turns twice a second has the page before stored just as the next
    /// one sets out. Encoding and writing all positions took up to 14 ms there.
    func testPagesReadAreWrittenAsideWhileTheBookIsUp() {
        progress.isShelfCovered = true
        XCTAssertEqual(writers { progress.record(path: "A", page: 1, total: 9) }, ["aside"])
        XCTAssertEqual(stored("A"), 1)
        progress.isShelfCovered = false
        XCTAssertEqual(writers { progress.record(path: "A", page: 2, total: 9) }, ["main"])
        XCTAssertEqual(stored("A"), 2)
    }

    /// One after the other, whether the book is still up or not.
    func testTheLastPageIsTheOneThatStays() {
        progress.isShelfCovered = true
        holdUpTheDisk()
        for page in 1...5 { progress.record(path: "A", page: page, total: 9) }
        progress.isShelfCovered = false
        XCTAssertEqual(stored("A"), 5, "the book is closed, and its last page not written")
        progress.record(path: "A", page: 6, total: 9)
        progress.settle()
        XCTAssertEqual(stored("A"), 6)
    }

    /// The app may be gone for good a moment later.
    func testNothingIsLeftToWriteWhenTheAppIsLeft() async throws {
        let engine = Engine()
        let session = await opened(engine)
        defer { session.close() }
        progress.isShelfCovered = true
        session.turn(.next)
        session.engineDidSettle(on: 1)
        holdUpTheDisk()
        session.flush()
        XCTAssertEqual(stored("Other"), 1)
    }

    /// What is read back is what was stored last, and it is stored for the
    /// account it was read by.
    func testAnotherAccountTakesOverAfterTheLastPageIsWritten() {
        let other = "shelf-while-reading.other|anon"
        defer { UserDefaults.standard.removeObject(forKey: ReadingProgressStore.storageKey(scope: other)) }
        var scope = Self.scope
        let progress = ReadingProgressStore(scopeProvider: { scope })
        progress.isShelfCovered = true
        holdUpTheDisk()
        progress.record(path: "A", page: 3, total: 9)
        XCTAssertEqual(ReadingProgressStore(scopeProvider: { Self.scope }).entries["A"]?.page, 3)

        holdUpTheDisk()
        progress.record(path: "A", page: 4, total: 9)
        scope = other
        progress.scopeChanged()
        XCTAssertNil(progress.entries["A"])
        XCTAssertNil(stored("A", scope: other))
        XCTAssertEqual(stored("A"), 4)
    }

    /// The page on the disk, as the next launch will find it.
    private func stored(_ path: String, scope: String = scope) -> Int? {
        struct Stored: Decodable {
            struct Entry: Decodable { var page: Int }
            var entries: [String: Entry]
        }
        return UserDefaults.standard.data(forKey: ReadingProgressStore.storageKey(scope: scope))
            .flatMap { try? JSONDecoder().decode(Stored.self, from: $0) }?
            .entries[ServerPath.key(path)]?.page
    }

    private func holdUpTheDisk() {
        ReadingProgressStore.aside.async { Thread.sleep(forTimeInterval: 0.2) }
    }

    /// The threads the positions were written on.
    private func writers(during work: () -> Void) -> [String] {
        let key = ReadingProgressStore.storageKey(scope: Self.scope)
        let seen = OSAllocatedUnfairLock(initialState: (last: UserDefaults.standard.data(forKey: key),
                                                        threads: [String]()))
        let watch = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: nil) { _ in
                let data = UserDefaults.standard.data(forKey: key)
                let thread = Thread.isMainThread ? "main" : "aside"
                seen.withLock { seen in
                    guard data != seen.last else { return }
                    seen.last = data
                    seen.threads.append(thread)
                }
            }
        defer { NotificationCenter.default.removeObserver(watch) }
        work()
        progress.settle()
        return seen.withLock(\.threads)
    }

    // MARK: - The system's bars

    /// The status bar's height is the shelf's, too: as it goes, everything
    /// under the book is laid out anew. In the second frame of the first
    /// turn, that took most of the frame.
    func testTheBarsOutliveTheChromeUntilThePageLiesStill() async throws {
        let engine = Engine()
        let session = await opened(engine)
        defer { session.close() }
        XCTAssertTrue(session.barsVisible)

        session.turn(.next)
        engine.isSliding = true
        XCTAssertFalse(session.chromeVisible)
        XCTAssertTrue(session.barsVisible, "gone as the page sets out")
        try await Task.sleep(for: ReaderSession.barsDelay * 3)
        XCTAssertTrue(session.barsVisible, "gone under a moving page")

        engine.isSliding = false
        session.engineDidSettle(on: 1)
        XCTAssertTrue(session.barsVisible, "gone in the frame the page lands in")
        let gone = await eventually { !session.barsVisible }
        XCTAssertTrue(gone)
    }

    /// The next turn sets out before the bars' time has come, again and again.
    func testTheBarsWaitForTheLastOfManyTurns() async throws {
        let engine = Engine()
        let session = await opened(engine)
        defer { session.close() }
        for spread in 1...6 {
            session.turn(.next)
            engine.isSliding = true
            try await Task.sleep(for: ReaderSession.barsDelay * 0.8)
            engine.isSliding = false
            let landing = ContinuousClock.now
            session.engineDidSettle(on: spread)
            try await Task.sleep(for: ReaderSession.barsDelay * 0.4)
            // On a machine that was held up for that long they may be gone.
            guard ContinuousClock.now - landing < ReaderSession.barsDelay else { break }
            XCTAssertTrue(session.barsVisible, "gone between turns \(spread) and \(spread + 1)")
        }
        let gone = await eventually { !session.barsVisible }
        XCTAssertTrue(gone)
    }

    /// A page is enlarged as soon as it has landed, and moved about: nobody
    /// tells of the end of that.
    func testTheBarsWaitForWhateverMovesNext() async throws {
        let engine = Engine()
        let session = await opened(engine)
        defer { session.close() }
        session.turn(.next)
        session.engineDidSettle(on: 1)
        engine.isSliding = true
        try await Task.sleep(for: ReaderSession.barsDelay * 3)
        XCTAssertTrue(session.barsVisible)
        engine.isSliding = false
        let gone = await eventually { !session.barsVisible }
        XCTAssertTrue(gone)
    }

    /// A step down a long page lands nowhere: it ends where the page rests.
    func testTheBarsWaitForTheEndOfAStep() async throws {
        let engine = Engine()
        let session = await opened(engine)
        defer { session.close() }
        session.turn(.next)
        engine.isSliding = true
        try await Task.sleep(for: ReaderSession.barsDelay * 0.8)
        engine.isSliding = false
        let rest = ContinuousClock.now
        session.stripRested()
        try await Task.sleep(for: ReaderSession.barsDelay * 0.4)
        if ContinuousClock.now - rest < ReaderSession.barsDelay {
            XCTAssertTrue(session.barsVisible, "counted from the step's start")
        }
        let gone = await eventually { !session.barsVisible }
        XCTAssertTrue(gone)
    }

    /// A finger can take its time on a long page: the bars do not stay over
    /// it for that long.
    func testAFingerOnALongPageTakesTheBarsWithTheChrome() async throws {
        let engine = Engine()
        let session = await opened(engine)
        defer { session.close() }
        engine.isSliding = true
        session.stripMoved(to: 40)
        XCTAssertFalse(session.chromeVisible)
        XCTAssertFalse(session.barsVisible)

        // The page was turned to a moment ago: the chrome is gone already.
        session.toggleChrome()
        XCTAssertTrue(session.barsVisible)
        session.turn(.next)
        XCTAssertFalse(session.chromeVisible)
        XCTAssertTrue(session.barsVisible)
        session.stripMoved(to: 80, hidesChrome: false)
        XCTAssertTrue(session.barsVisible, "it may still turn out to be a tap")
        session.stripMoved(to: 80)
        XCTAssertFalse(session.barsVisible)
    }

    /// The end face comes and goes in place: no page sets out.
    func testTheBarsGoWithTheChromeAtTheEnd() async throws {
        let engine = Engine()
        let session = await opened(engine, at: Self.pages.count - 1)
        defer { session.close() }
        session.turn(.next)
        XCTAssertTrue(session.endReached)
        XCTAssertFalse(session.chromeVisible)
        XCTAssertFalse(session.barsVisible)
        session.toggleChrome()
        XCTAssertTrue(session.barsVisible)
        session.turn(.previous)
        XCTAssertFalse(session.endReached)
        XCTAssertFalse(session.chromeVisible)
        XCTAssertFalse(session.barsVisible)
    }

    /// Closed while the page is under way, it ends nothing later.
    func testNothingBecomesOfTheBarsOfAClosedBook() async throws {
        let engine = Engine()
        let session = await opened(engine)
        session.turn(.next)
        session.close()
        session.stripRested()
        try await Task.sleep(for: ReaderSession.barsDelay * 3)
        XCTAssertTrue(session.barsVisible)
    }

    /// Nothing moves: the bars come and go with the chrome.
    func testTheBarsGoWithTheChromeOverAPageThatLiesStill() async throws {
        let engine = Engine()
        let session = await opened(engine)
        defer { session.close() }
        // After a turn as before the first one.
        session.turn(.next)
        session.engineDidSettle(on: 1)
        session.toggleChrome()
        for visible in [false, true, false] {
            session.toggleChrome()
            XCTAssertEqual(session.chromeVisible, visible)
            XCTAssertEqual(session.barsVisible, visible)
        }
    }

    /// Asked for again before the bars were gone, the chrome keeps them.
    func testTheChromeShownAgainKeepsTheBars() async throws {
        let engine = Engine()
        let session = await opened(engine)
        defer { session.close() }
        session.turn(.next)
        session.engineDidSettle(on: 1)
        session.toggleChrome()
        XCTAssertTrue(session.chromeVisible)
        try await Task.sleep(for: ReaderSession.barsDelay * 3)
        XCTAssertTrue(session.barsVisible)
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
