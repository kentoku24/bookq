import BookqCore
import UIKit
import XCTest
@testable import Bookq

/// Which pages face each other in the reader: by what the server measured,
/// and by what the reader says. Server and stores are `PreviewHarness`'s;
/// page images never arrive.
@MainActor
final class ReaderPairingTests: XCTestCase {
    private static let landscape = CGSize(width: 844, height: 390)
    private static let portrait = CGSize(width: 390, height: 844)

    private var device: URL!
    private var suiteName = ""
    private var prefs: ReaderPreferences!
    private var launched: [PreviewHarness] = []
    private var sessions: [ReaderSession] = []
    private var notes: ReaderNotesStore!

    override func setUp() async throws {
        StubURLProtocol.reset()
        device = PreviewHarness.makeDevice()
        suiteName = "ReaderPairingTests-\(UUID().uuidString)"
        prefs = ReaderPreferences(defaults: try XCTUnwrap(UserDefaults(suiteName: suiteName)))
    }

    override func tearDown() async throws {
        closeAll()
        notes?.attach(nil)
        for app in launched {
            app.end()
            UserDefaults.standard.removeObject(
                forKey: ReaderNotesStore.storageKey(scope: app.scope))
        }
        launched = []
        notes = nil
        UserDefaults().removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: device)
        StubURLProtocol.reset()
    }

    // MARK: - Fixtures

    /// An engine that is under way for as long as the test says.
    private final class Engine: ReaderEngine {
        var isMoving = false
        var reloads: [Int] = []
        func reloadLayout(scrollTo spread: Int) { reloads.append(spread) }
        func scroll(to spread: Int, animated: Bool) {}
        func resetZoom(animated: Bool) { isMoving = false }
        func pageGeometryChanged() {}
    }

    /// The next launch of the app on the same device.
    private func launch(_ server: PreviewServer) -> PreviewHarness {
        closeAll()
        let app = PreviewHarness(server, device: device)
        launched.append(app)
        notes = ReaderNotesStore(scopeProvider: { app.scope })
        return app
    }

    private func closeAll() {
        sessions.forEach { $0.close() }
        sessions = []
    }

    private func open(_ path: String, in app: PreviewHarness, engine: Engine? = nil,
                      on screen: CGSize = landscape) async -> ReaderSession {
        let session = ReaderSession(
            path: path,
            deps: .init(api: app.api, tree: app.tree(), progress: app.progress,
                        offline: app.offline, originalImages: false, pipeline: app.pipeline,
                        bookFacts: app.facts, notes: notes),
            prefs: prefs)
        session.engine = engine
        sessions.append(session)
        await session.load(viewport: screen)
        XCTAssertEqual(session.loadState, .ready)
        return session
    }

    /// Lets `answer` go before the server; nil: not its business.
    private func intercept(
        _ answer: @escaping @Sendable (URLRequest) async -> StubURLProtocol.Response?) {
        let server = StubURLProtocol.asyncHandler
        StubURLProtocol.asyncHandler = { request in
            if let response = await answer(request) { return response }
            return await server?(request) ?? StubURLProtocol.json([:], status: 404)
        }
    }

    /// The pages of each face, counted through the work without its spacers.
    private func pairs(_ session: ReaderSession) -> [[Int]] {
        guard let work = session.work else { return [] }
        return work.spreads.map { $0.map(work.realIndex(at:)) }
    }

    private func current(_ session: ReaderSession) -> [Int]? {
        pairs(session)[safe: session.currentSpread]
    }

    private func pins(_ page: String) -> JSONValue? { notes.notes["pin/\(page).jpg"]?.value }

    private func pin(_ pages: [String: PagePin]) {
        notes.set(pages.map { ("pin/\($0).jpg", .string($1.rawValue)) })
    }

    private func choose(_ label: String, in session: ReaderSession,
                        file: StaticString = #filePath, line: UInt = #line) throws {
        let choice = session.pairChoices.first { $0.label == label }
        session.choosePair(try XCTUnwrap(
            choice, "\(label) is not among \(session.pairChoices.map(\.label))", file: file, line: line))
    }

    // MARK: - What the server measured

    func testOnlyLandscapeSpreadsUseTheFacts() async throws {
        let server = PreviewServer([.init("Book", pages: 4)])
        server.start()
        let app = launch(server)
        await app.keepFacts("Book")
        let single = [[0], [1], [2], [3]]
        for isCorrected in [false, true] {
            if isCorrected { pin(["Book/p00": .together]) }
            let spread = isCorrected ? [[0, 1], [2, 3]] : [[0], [1, 2], [3]]

            let onItsSide = await open("Book", in: app)
            XCTAssertEqual(pairs(onItsSide), spread)
            onItsSide.setLandscapeSpread(false)
            XCTAssertEqual(pairs(onItsSide), single)
            onItsSide.setLandscapeSpread(true)
            XCTAssertEqual(pairs(onItsSide), spread)

            let upright = await open("Book", in: app, on: Self.portrait)
            XCTAssertEqual(pairs(upright), single)
            upright.viewportChanged(Self.landscape)
            XCTAssertEqual(pairs(upright), spread)
            upright.viewportChanged(Self.portrait)
            XCTAssertEqual(pairs(upright), single)
        }
    }

    func testLateFactsKeepThePageAndSaveNothing() async throws {
        let server = PreviewServer([.init("Book", pages: 10)])
        server.start()
        let gate = AsyncGate()
        intercept { request in
            switch request.url?.path {
            case "/api/v1/book": await gate.wait()
            case "/api/v1/reading-positions": return StubURLProtocol.json([:])
            default: break
            }
            return nil
        }
        let app = launch(server)
        let sync = ProgressSync(api: app.api)
        sync.sleep = { _ in }
        app.progress.attach(sync)
        defer { sync.reset() }
        func sent() -> Int {
            StubURLProtocol.requests.filter {
                $0.request.url?.path == "/api/v1/reading-positions" && $0.request.httpMethod == "PUT"
            }.count
        }

        let session = await open("Book", in: app)
        session.goTo(page: 5, animated: false)
        XCTAssertEqual(current(session), [4, 5])
        let isSaved = await eventually { app.progress.entries["Book"]?.page == 5 && sent() == 1 }
        XCTAssertTrue(isSaved)
        await settle(0.7)
        let savedAt = app.progress.entries["Book"]?.ts, before = sent()

        gate.resume()
        let isRegrouped = await eventually { self.current(session) == [5, 6] }
        XCTAssertTrue(isRegrouped, "\(String(describing: current(session)))")
        XCTAssertEqual(pairs(session), [[0], [1, 2], [3, 4], [5, 6], [7, 8], [9]])
        XCTAssertEqual(session.currentIdx, 5)
        XCTAssertEqual(session.counterText, "6 / 10")
        await settle(1)
        XCTAssertEqual(app.progress.entries["Book"]?.ts, savedAt)
        XCTAssertEqual(sent(), before)

        // Another device has read on meanwhile: its place stays the newest.
        let elsewhere = try XCTUnwrap(savedAt) + 1
        app.progress.mergeRemote(path: "Book", page: 8, total: 10, ts: elsewhere)
        pin(["Book/p04": .together])
        XCTAssertEqual(current(session), [4, 5])
        XCTAssertEqual(session.currentIdx, 5)
        await settle(1)
        XCTAssertEqual(app.progress.entries["Book"]?.page, 8)
        XCTAssertEqual(app.progress.entries["Book"]?.ts, elsewhere)
        XCTAssertEqual(sent(), before)
    }

    /// A regrouping waits for the end of a zoom or a slide. A turn that ends
    /// the zoom goes no further than what the regrouping has just brought up.
    func testNoPageIsPassedOverWhenTheRegroupingHadToWait() async throws {
        let server = PreviewServer([.init("Book", pages: 8)])
        server.start()
        intercept { request in
            request.url?.path == "/api/v1/works" ? StubURLProtocol.json([:], status: 404) : nil
        }
        let app = launch(server)
        func reading(_ page: Int, then pin: String, turning intent: TapIntent?) async -> [Int]? {
            notes.set(notes.notes.map { ($0.key, nil) })
            let engine = Engine()
            let session = await open("Book", in: app, engine: engine)
            session.goTo(page: page, animated: false)
            let shown = current(session), reloads = engine.reloads
            engine.isMoving = true
            self.pin(["Book/\(pin)": .together])
            XCTAssertEqual(current(session), shown)
            XCTAssertEqual(engine.reloads, reloads)
            if let intent {
                session.turn(intent)
            } else {
                session.engineDidSettle(on: session.currentSpread)
            }
            defer { session.close() }
            return current(session)
        }
        let settled = await reading(3, then: "p03", turning: nil)
        XCTAssertEqual(settled, [3, 4])
        // Of [2, 3] page 3 is being read; 4 comes up beside it.
        let next = await reading(3, then: "p03", turning: .next)
        XCTAssertEqual(next, [3, 4])
        // Of [2, 3] page 2 is being read; 1 comes up beside it.
        let previous = await reading(2, then: "p01", turning: .previous)
        XCTAssertEqual(previous, [1, 2])
        // Nothing new came up: the turn goes on.
        let further = await reading(2, then: "p01", turning: .next)
        XCTAssertEqual(further, [3, 4])
    }

    // MARK: - The reader's word

    func testTheChoicesAreOfferedOnlyWhereTheyApply() async throws {
        let server = PreviewServer([.init("Book", pages: 9)])
        server.start()
        let app = launch(server)
        let session = await open("Book", in: app, on: Self.portrait)
        func hasButton() -> Bool {
            ReaderPanel.controls(for: session, hasExternalDisplay: false).contains(.pairs)
        }
        XCTAssertFalse(hasButton())
        XCTAssertEqual(session.pairChoices, [])

        session.viewportChanged(Self.landscape)
        XCTAssertTrue(hasButton())
        XCTAssertFalse(session.hasPairCorrections)
        XCTAssertNil(session.openDrawer)

        session.toggleDrawer(.pairs)
        XCTAssertEqual(session.openDrawer, .pairs)
        XCTAssertGreaterThan(session.pairChoices.count, 1)
        session.choosePair(session.pairChoices[1])
        XCTAssertEqual(session.openDrawer, .pairs)
        XCTAssertTrue(session.hasPairCorrections)
        session.toggleDrawer(.pairs)
        XCTAssertNil(session.openDrawer)

        // Shown again, the panel starts closed.
        session.toggleDrawer(.pairs)
        session.toggleChrome()
        session.toggleChrome()
        XCTAssertTrue(session.chromeVisible)
        XCTAssertNil(session.openDrawer)

        // On single pages there is nothing to choose, nor on the way back.
        session.toggleDrawer(.pairs)
        session.viewportChanged(Self.portrait)
        XCTAssertFalse(hasButton())
        XCTAssertNil(session.openDrawer)
        session.viewportChanged(Self.landscape)
        XCTAssertNil(session.openDrawer)
        session.setLandscapeSpread(false)
        XCTAssertFalse(hasButton())
    }

    func testChoosingAPairMakesItCurrentAndStoresIt() async throws {
        let server = PreviewServer([.init("Book", pages: 9)])
        server.start()
        let app = launch(server)
        await app.keepFacts("Book")
        pin(["Book/p01": .together, "Book/p03": .together])
        let engine = Engine()
        let session = await open("Book", in: app, engine: engine)
        XCTAssertEqual(pairs(session).prefix(3), [[0], [1, 2], [3, 4]])
        session.goTo(page: 1, animated: false)
        XCTAssertEqual(session.pairChoices.map(\.label),
                       ["2ページと3ページを組む", "3ページと4ページを組む", "1ページと2ページを組む", "2ページだけ"])
        XCTAssertEqual(session.pairChoices.map(\.isCurrent), [true, false, false, false])

        try choose("3ページと4ページを組む", in: session)
        XCTAssertEqual(current(session), [2, 3])
        XCTAssertEqual(session.pairChoices.first?.label, "3ページと4ページを組む")
        XCTAssertEqual(session.pairChoices.first?.isCurrent, true)
        XCTAssertEqual(engine.reloads.last, session.currentSpread)
        XCTAssertEqual(pins("Book/p02"), .string("together"))
        XCTAssertNil(pins("Book/p01"))
        XCTAssertNil(pins("Book/p03"))

        try choose("3ページだけ", in: session)
        XCTAssertEqual(current(session), [2])
        XCTAssertEqual(pins("Book/p01"), .string("apart"))
        XCTAssertEqual(pins("Book/p02"), .string("apart"))
        XCTAssertNil(pins("Book/p03"))

        // The one on screen already says nothing new.
        let written = notes.notes
        try choose("3ページだけ", in: session)
        XCTAssertEqual(notes.notes, written)
    }

    func testChoicesAndCorrectionsBelongToTheirChapter() async throws {
        let server = PreviewServer([.init("S/V", chapters: [("S/V/1", 3), ("S/V/2", 4)])])
        server.start()
        let app = launch(server)
        await app.keepFacts("S/V")
        let session = await open("S/V/2", in: app)
        XCTAssertEqual(pairs(session), [[0], [1, 2], [3, 4], [5, 6]])
        XCTAssertEqual(current(session), [3, 4])
        XCTAssertEqual(session.pairChoices.first?.label, "1ページと2ページを組む")
        XCTAssertEqual(session.pairChoices.first?.isCurrent, true)

        try choose("1ページだけ", in: session)
        XCTAssertEqual(current(session), [3])
        XCTAssertEqual(pairs(session), [[0], [1, 2], [3], [4, 5], [6]])
        XCTAssertEqual(pins("S/V/2/p00"), .string("apart"))
        XCTAssertEqual(notes.notes.map(\.key).filter { $0.hasPrefix("pin/S/V/1/") }, [])
    }

    func testReopeningWithoutTheNetworkKeepsThePairs() async throws {
        let server = PreviewServer([.init("Book", pages: 9)])
        server.start()
        let first = launch(server)
        await first.keepFacts("Book")
        let session = await open("Book", in: first)
        session.goTo(page: 1, animated: false)
        try choose("3ページと4ページを組む", in: session)
        let corrected = [[0], [1], [2, 3], [4, 5], [6, 7], [8]]
        XCTAssertEqual(pairs(session), corrected)

        let second = launch(server)
        StubURLProtocol.failWith = .notConnectedToInternet
        let again = await open("Book", in: second)
        XCTAssertEqual(pairs(again), corrected)
        XCTAssertTrue(again.hasPairCorrections)
    }

    func testCorrectionsTravelThroughReaderState() async throws {
        let server = PreviewServer([.init("Book", pages: 9)])
        server.start()
        intercept { request in
            request.url?.path == "/api/v1/reader-state"
                ? StubURLProtocol.json(["rev": 1, "items": []] as [String: Any]) : nil
        }
        let app = launch(server)
        await app.keepFacts("Book")
        let sync = ReaderStateSync(api: app.api), clock = app.clock
        sync.sleep = { try await clock.sleep($0) }
        notes.attach(sync)
        let session = await open("Book", in: app)
        session.goTo(page: 1, animated: false)
        try choose("3ページと4ページを組む", in: session)

        let isWaiting = await eventually { clock.sleeping == 1 }
        XCTAssertTrue(isWaiting)
        clock.advance(by: ReaderStateSync.changeDelay)
        func sent() -> [[String: Any]] {
            StubURLProtocol.requests.filter {
                $0.request.url?.path == "/api/v1/reader-state" && $0.request.httpMethod == "PUT"
            }.flatMap { StubURLProtocol.decodedBody($0)?["items"] as? [[String: Any]] ?? [] }
        }
        let isSent = await eventually { !sent().isEmpty && self.notes.unsent.isEmpty }
        XCTAssertTrue(isSent)
        XCTAssertEqual(sent().map { $0["key"] as? String }, ["pin/Book/p02.jpg"])
        XCTAssertEqual(sent().first?["value"] as? String, "together")

        // Another device pairs pages further on; this book is still open.
        intercept { request in
            request.url?.path == "/api/v1/reader-state"
                ? StubURLProtocol.json(["rev": 2, "items": [
                    ["key": "pin/Book/p05.jpg", "value": "together", "ts": 1_000] as [String: Any],
                ]] as [String: Any]) : nil
        }
        XCTAssertEqual(pairs(session), [[0], [1], [2, 3], [4, 5], [6, 7], [8]])
        await notes.syncWithServer()
        XCTAssertEqual(pairs(session), [[0], [1], [2, 3], [4], [5, 6], [7, 8]])
        XCTAssertEqual(current(session), [2, 3])
    }

    func testUndoClearsEveryChapterOfTheVolume() async throws {
        let server = PreviewServer([.init("S/V", chapters: [("S/V/1", 3), ("S/V/2", 4)]),
                                    .init("S/W", chapters: [("S/W/1", 3), ("S/W/2", 3)])])
        server.start()
        let app = launch(server)
        let all: [String: PagePin] = ["S/V/1/p00": .together, "S/V/2/p00": .apart,
                                      "S/W/1/p00": .together]

        // Nobody knows yet which chapters are one volume.
        pin(all)
        let unknown = await open("S/V/1", in: app)
        XCTAssertNil(app.facts.facts(for: "S/V/1"))
        unknown.undoPairCorrections()
        XCTAssertNil(pins("S/V/1/p00"))
        XCTAssertEqual(pins("S/V/2/p00"), .string("apart"))
        unknown.close()

        await app.keepFacts("S/V", "S/W")
        pin(all)
        let session = await open("S/V/1", in: app)
        XCTAssertEqual(pairs(session), [[0, 1], [2], [3], [4, 5], [6]])
        XCTAssertTrue(session.hasPairCorrections)
        session.undoPairCorrections()
        XCTAssertEqual(pairs(session), [[0], [1, 2], [3, 4], [5, 6]])
        XCTAssertFalse(session.hasPairCorrections)
        for page in ["S/V/1/p00", "S/V/2/p00"] {
            XCTAssertNotNil(notes.notes["pin/\(page).jpg"], "the other devices never hear of it")
            XCTAssertNil(pins(page))
        }
        XCTAssertEqual(pins("S/W/1/p00"), .string("together"))
        let other = await open("S/W/1", in: app)
        XCTAssertEqual(pairs(other).first, [0, 1])
        XCTAssertTrue(other.hasPairCorrections)
    }
}
