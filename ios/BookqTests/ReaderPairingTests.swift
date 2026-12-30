import BookqCore
import SwiftUI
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

    /// An engine that is under way for as long as the test says: zoomed in,
    /// or, which no reset ends, sliding.
    private final class Engine: ReaderEngine {
        var isMoving: Bool {
            get { isZoomed || isSliding }
            set { isZoomed = newValue }
        }
        private var isZoomed = false
        var isSliding = false
        var reloads: [Int] = []
        var geometryChanges = 0
        func reloadLayout(scrollTo spread: Int) { reloads.append(spread) }
        func scroll(to spread: Int, animated: Bool) {}
        func resetZoom(animated: Bool) { isZoomed = false }
        func pageGeometryChanged() { geometryChanges += 1 }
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

    /// `isThere`: which chapters the shelf has by now, to read on into.
    private func open(_ path: String, in app: PreviewHarness, engine: Engine? = nil,
                      external: ExternalDisplayStore? = nil, depths: StripDepthStore? = nil,
                      isFromStart: Bool = false,
                      isThere: ((String) -> Bool)? = nil,
                      on screen: CGSize = landscape) async -> ReaderSession {
        let tree = app.tree()
        let session = ReaderSession(
            path: path,
            deps: .init(api: app.api, tree: tree, progress: app.progress,
                        offline: app.offline, originalImages: false, external: external,
                        pipeline: app.pipeline,
                        bookFacts: app.facts, stripDepths: depths, notes: notes,
                        readingOrder: { path in
                            isThere.map { ReadingOrder(for: path, in: tree, isVisible: $0) }
                        }),
            prefs: prefs, startFromBeginning: isFromStart)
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

    /// The server knows no volumes: there are no facts.
    private func withoutFacts() {
        intercept { request in
            request.url?.path == "/api/v1/works" ? StubURLProtocol.json([:], status: 404) : nil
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

    /// A scan of two pages at once stands alone, whoever tells its shape.
    func testADoublePageFillsAFaceOfItsOwn() async throws {
        let wide = CGSize(width: 2000, height: 1422)
        var volume = PreviewServer.Volume("Book", pages: 6)
        volume.sizes = [3: wide]
        var late = PreviewServer.Volume("Late", pages: 6)
        late.sizes = volume.sizes
        let server = PreviewServer([volume, late, .init("Plain", pages: 6)])
        server.start()
        let gate = AsyncGate()
        intercept { request in
            if let url = request.url, url.path == "/api/v1/book",
               url.query?.contains("Late") == true { await gate.wait() }
            return nil
        }
        let app = launch(server)
        await app.keepFacts("Book", "Plain")
        let alone = [[0], [1, 2], [3], [4, 5]]

        // The server.
        let measured = await open("Book", in: app)
        XCTAssertEqual(pairs(measured), alone)
        measured.goTo(page: 2, animated: false)
        XCTAssertEqual(measured.pairChoices.map(\.numbers), [[2, 3], [1, 2], [2], [3]])

        // The server, once the book is open.
        let waiting = await open("Late", in: app)
        waiting.goTo(page: 4, animated: false)
        XCTAssertEqual(pairs(waiting), [[0, 1], [2, 3], [4, 5]])
        gate.resume()
        let hasArrived = await eventually { self.pairs(waiting) == alone }
        XCTAssertTrue(hasArrived, "\(pairs(waiting))")
        XCTAssertEqual(current(waiting), [4, 5])

        // The picture itself, later; the server took it for a plain page.
        let engine = Engine()
        let decoded = await open("Plain", in: app, engine: engine)
        decoded.goTo(page: 4, animated: false)
        XCTAssertEqual(pairs(decoded), [[0], [1, 2], [3, 4], [5]])
        engine.reloads = []
        decoded.pageDidLoad(3, aspectRatio: wide.width / wide.height)
        let isRegrouped = await eventually { self.pairs(decoded) == alone }
        XCTAssertTrue(isRegrouped, "\(pairs(decoded))")
        XCTAssertEqual(current(decoded), [4, 5])
        XCTAssertEqual(decoded.currentIdx, 4)
        // The next one of its shape is no news.
        decoded.pageDidLoad(3, aspectRatio: wide.width / wide.height)
        await settle(0.1)
        XCTAssertEqual(engine.reloads, [decoded.currentSpread])

        // What was decoded in an earlier reading.
        app.pipeline.recordPixelSize(
            wide, for: app.api.pageURL(folder: "Plain", name: "p03.jpg", original: false),
            generation: app.pipeline.aspectRatioGeneration)
        let again = await open("Plain", in: app)
        XCTAssertEqual(pairs(again), alone)
    }

    /// How `twoHanded` pairs up, read from left to right and from right to
    /// left.
    private let leftFirst = [[0], [1, 2], [3, 4], [5, 6], [7, 8]]
    private let rightFirst = [[0], [1], [2, 3], [4, 5], [6, 7], [8]]
    private static var twoHanded: PreviewServer.Volume {
        var volume = PreviewServer.Volume("Book", pages: 9)
        for page in 1..<9 { volume.leans[page] = page.isMultiple(of: 2) ? 1.5 : -1.5 }
        return volume
    }

    /// Read from left to right a left-hand page comes first. Switching the
    /// direction is no turn: the page stays, and nothing is saved.
    func testTheDirectionDecidesWhichHandComesFirst() async throws {
        let server = PreviewServer([Self.twoHanded])
        server.start()
        let app = launch(server)
        await app.keepFacts("Book")
        let external = ExternalDisplayStore(), engine = Engine()
        func projected() throws -> [[Int]] {
            try XCTUnwrap(external.presentation).work(in: CGSize(width: 1920, height: 1080)).spreads
        }

        let session = await open("Book", in: app, engine: engine, external: external)
        XCTAssertEqual(pairs(session), rightFirst)
        session.goTo(page: 3, animated: false)
        session.flush()
        // Another device has read on: a save would take its place.
        let elsewhere = try XCTUnwrap(app.progress.entries["Book"]?.ts) + 1
        app.progress.mergeRemote(path: "Book", page: 7, total: 9, ts: elsewhere)
        for (direction, expected, face) in [(ReadingDirection.leftToRight, leftFirst, [3, 4]),
                                            (.rightToLeft, rightFirst, [2, 3]),
                                            (.leftToRight, leftFirst, [3, 4])] {
            let reloads = engine.reloads.count
            session.setDirection(direction)
            XCTAssertEqual(pairs(session), expected)
            XCTAssertEqual(try projected(), expected)
            XCTAssertEqual(current(session), face)
            XCTAssertEqual(session.currentIdx, 3)
            XCTAssertEqual(engine.reloads.count, reloads + 1)
            XCTAssertEqual(engine.reloads.last, session.currentSpread)
        }
        await settle(0.7)
        XCTAssertEqual(app.progress.entries["Book"]?.page, 7)
        XCTAssertEqual(app.progress.entries["Book"]?.ts, elsewhere)
        session.close()
        XCTAssertEqual(app.progress.entries["Book"]?.ts, elsewhere)

        let again = await open("Book", in: app)
        XCTAssertEqual(prefs.direction, .leftToRight)
        XCTAssertEqual(pairs(again), leftFirst)
    }

    /// Switched in another window, the direction waits for the end of a turn
    /// or a zoom in this one. The pages lie and pair up in one and the same
    /// direction at any time, and nothing is saved.
    func testTheDirectionSetInAnotherWindowWaits() async throws {
        let server = PreviewServer([Self.twoHanded])
        server.start()
        let app = launch(server)
        await app.keepFacts("Book")
        let external = ExternalDisplayStore(), engine = Engine()
        let session = await open("Book", in: app, engine: engine, external: external)
        session.goTo(page: 3, animated: false)
        session.flush()
        let elsewhere = try XCTUnwrap(app.progress.entries["Book"]?.ts) + 1
        app.progress.mergeRemote(path: "Book", page: 7, total: 9, ts: elsewhere)

        func setElsewhere(_ direction: ReadingDirection) {
            prefs.applyDirection(direction)
            session.followDirection()
        }
        func expect(_ direction: ReadingDirection, _ face: [Int], reloads: Int, _ what: String,
                    line: UInt = #line) throws {
            XCTAssertEqual(session.direction, direction, what, line: line)
            XCTAssertEqual(pairs(session), direction == .leftToRight ? leftFirst : rightFirst,
                           what, line: line)
            XCTAssertEqual(current(session), face, what, line: line)
            XCTAssertEqual(session.currentIdx, 3, what, line: line)
            XCTAssertEqual(engine.reloads.count, reloads, what, line: line)
            // On the side that comes first in it, here and there.
            let placed = try XCTUnwrap(session.placement(ofSpread: session.currentSpread,
                                                         in: Self.landscape), line: line)
            XCTAssertEqual(placed.pages[0].frame.minX < placed.pages[1].frame.minX,
                           direction == .leftToRight, what, line: line)
            XCTAssertEqual(external.presentation?.direction, direction, what, line: line)
        }
        engine.reloads = []
        engine.isMoving = true
        setElsewhere(.leftToRight)
        try expect(.rightToLeft, [2, 3], reloads: 0, "magnified")
        // Called back before it was seen: nothing changes.
        setElsewhere(.rightToLeft)
        XCTAssertFalse(session.isLayoutWaiting)
        setElsewhere(.leftToRight)
        engine.isMoving = false
        session.regroup()
        try expect(.leftToRight, [3, 4], reloads: 1, "let go of")
        setElsewhere(.rightToLeft)
        try expect(.rightToLeft, [2, 3], reloads: 2, "at rest")

        // The switch in this window tells it a second time.
        session.setDirection(.leftToRight)
        try expect(.leftToRight, [3, 4], reloads: 3, "the own switch")
        session.followDirection()
        try expect(.leftToRight, [3, 4], reloads: 3, "told again")

        // Upright the groups are the same either way, but not their order:
        // another setting that applies at once brings it along.
        session.viewportChanged(Self.portrait)
        engine.reloads = []
        engine.isMoving = true
        setElsewhere(.rightToLeft)
        XCTAssertEqual(session.direction, .leftToRight)
        XCTAssertEqual(engine.reloads, [])
        session.setLandscapeSpread(false)
        XCTAssertEqual(session.direction, .rightToLeft)
        XCTAssertEqual(engine.reloads, [session.currentSpread])

        await settle(0.7)
        XCTAssertEqual(app.progress.entries["Book"]?.ts, elsewhere)
        session.close()
        XCTAssertEqual(app.progress.entries["Book"]?.ts, elsewhere)
    }

    /// A regrouping waits for the end of a zoom or a slide. A turn that ends
    /// the zoom goes no further than what the regrouping has just brought up.
    func testNoPageIsPassedOverWhenTheRegroupingHadToWait() async throws {
        let server = PreviewServer([.init("Book", pages: 8)])
        server.start()
        withoutFacts()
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

    /// To the reader a turn that only a regrouping carried out was one: news
    /// from another device takes nobody away any more, and the way back goes
    /// with a turn forward. Where nothing new came up, nobody has read on.
    func testATurnThatTheRegroupingMadeIsReadingOn() async throws {
        let server = PreviewServer([.init("Book", pages: 8)])
        server.start()
        withoutFacts()
        let app = launch(server)
        func hear(_ page: Int) throws {
            app.progress.mergeRemote(path: "Book", page: page, total: 8,
                                     ts: try XCTUnwrap(app.progress.entries["Book"]?.ts) + 1)
        }
        /// Opens at `page`, or is led there from the first one, magnifies it,
        /// and turns while `change` waits.
        func turned(_ intent: TapIntent, from page: Int, isLed: Bool = false,
                    _ change: (ReaderSession) -> Void) async throws -> ReaderSession {
            notes.set(notes.notes.map { ($0.key, nil) })
            app.progress.record(path: "Book", page: isLed ? 0 : page, total: 8)
            let engine = Engine()
            let session = await open("Book", in: app, engine: engine)
            if isLed { try hear(page) }
            XCTAssertEqual(session.currentIdx, page)
            XCTAssertEqual(session.wayBack != nil, isLed)
            engine.isMoving = true
            change(session)
            XCTAssertTrue(session.isLayoutWaiting)
            session.turn(intent)
            return session
        }
        func pinning(_ page: String) -> (ReaderSession) -> Void {
            { _ in self.pin(["Book/\(page)": .together]) }
        }

        let strip: (ReaderSession) -> Void = { $0.pageDidLoad(3, aspectRatio: 0.07) }
        for (intent, page, change, face) in [(TapIntent.next, 3, pinning("p03"), [3, 4]),
                                             (.previous, 2, pinning("p01"), [1, 2]),
                                             (.next, 3, strip, [3])] {
            let session = try await turned(intent, from: page, change)
            XCTAssertEqual(current(session), face)
            try hear(6)
            XCTAssertEqual(current(session), face, "taken away")
            XCTAssertEqual(session.elsewhere?.place.page, 6, "\(face)")
            session.close()
        }
        // There is nothing before the first page.
        let still = try await turned(.previous, from: 0, pinning("p03"))
        XCTAssertEqual(current(still), [0])
        try hear(6)
        XCTAssertEqual(still.currentIdx, 6)
        XCTAssertNil(still.elsewhere)
        still.close()

        for (intent, page, change, face, isLeft) in [
            (TapIntent.next, 3, pinning("p03"), [3, 4], false),
            (.previous, 2, pinning("p01"), [1, 2], true), (.next, 3, strip, [3], true),
        ] {
            let session = try await turned(intent, from: page, isLed: true, change)
            XCTAssertEqual(current(session), face)
            XCTAssertEqual(session.wayBack != nil, isLeft, "\(face)")
            session.close()
        }
    }

    /// How deep a long page was read is kept while other pages pair up anew,
    /// also one that was left in a turn that has not landed yet. Once the new
    /// pairs are on screen, that turn is over.
    func testOtherPairsKeepTheDepthOfALongPage() async throws {
        let server = PreviewServer([.init("S/V", chapters: [("S/V/1", 3), ("S/V/2", 5)])])
        server.start()
        withoutFacts()
        let app = launch(server)
        let depths = StripDepthStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suiteName)),
                                     scope: app.scope)
        func note() -> Double? { depths.depth(leaf: "S/V/1", page: "p02.jpg") }
        let engine = Engine()
        let session = await open("S/V/1", in: app, engine: engine, depths: depths)
        func turn(_ intent: TapIntent, pastStrip: Bool = false, lands: Bool = true) {
            session.turn(intent, pastStrip: pastStrip)
            if lands { session.engineDidSettle(on: session.currentSpread) }
        }
        session.pageDidLoad(2, aspectRatio: 0.07)
        let isFound = await eventually { session.work?.longStrips == [2] }
        XCTAssertTrue(isFound)
        turn(.next)
        turn(.next)
        turn(.next)
        XCTAssertEqual(session.currentIdx, 2)
        session.flush()
        let depth = try XCTUnwrap(note())
        XCTAssertGreaterThan(depth, 0)

        // Two fingers, one after the other; the corrections come in between.
        XCTAssertEqual(pairs(session), [[0, 1], [2], [3, 4], [5, 6], [7]])
        engine.isMoving = true
        session.engineWillBeginDragging()
        session.engineDidChangeSpread(2, userInitiated: true)
        pin(["S/V/1/p00": .apart, "S/V/2/p01": .together])
        session.engineWillBeginDragging()
        XCTAssertEqual(note(), depth)
        session.engineDidChangeSpread(3, userInitiated: true)
        XCTAssertEqual(pairs(session), [[0, 1], [2], [3, 4], [5, 6], [7]])
        session.engineDidSettle(on: 3)
        XCTAssertEqual(pairs(session), [[0], [1], [2], [3], [4, 5], [6, 7]])
        XCTAssertEqual(current(session), [4, 5])
        XCTAssertEqual(note(), depth)
        XCTAssertTrue(try entry("S/V/1", in: app).isFinished)

        // The new pairs cut the slide short. From there the way back leads to
        // the end of the long page, as from any page after it.
        engine.isMoving = false
        turn(.previous)
        turn(.previous)
        XCTAssertEqual(session.currentIdx, 2)
        let end = try XCTUnwrap(session.strips.depth)
        XCTAssertGreaterThan(end, depth)
        let regroupings: [(String, () throws -> Void)] = [
            ("a pair", { try self.choose("1ページと2ページを組む", in: session) }),
            ("the direction", { session.setDirection(.leftToRight) }),
        ]
        for (what, regroup) in regroupings {
            turn(.previous)
            // Read by now, not only looked into.
            session.flush()
            let left = try XCTUnwrap(session.strips.depth)
            XCTAssertLessThan(left, end, what)
            turn(.next, pastStrip: true, lands: false)
            XCTAssertEqual(note(), left, what)
            engine.isSliding = true
            let reloads = engine.reloads.count
            try regroup()
            XCTAssertEqual(engine.reloads.count, reloads + 1, "\(what) has waited")
            engine.isSliding = false
            XCTAssertEqual(note(), left, what)
            turn(.previous)
            XCTAssertEqual(session.currentIdx, 2, what)
            XCTAssertEqual(session.strips.depth, end, what)
        }
    }

    /// Pairs and margins change together: once, and not while the reader has
    /// zoomed in — unless they choose a pair themselves.
    func testPairsAndMarginsChangeAtOnce() async throws {
        var volumes = [PreviewServer.Volume("A", pages: 8), .init("B", pages: 8)]
        for i in volumes.indices { volumes[i].trim = [0.05, 0.05, 0.05, 0.05] }
        let server = PreviewServer(volumes)
        server.start()
        let app = launch(server)
        for (path, choosing) in [("A", false), ("B", true)] {
            let gate = AsyncGate(), what = "choosing: \(choosing)"
            intercept { request in
                if request.url?.path == "/api/v1/book" { await gate.wait() }
                return nil
            }
            let engine = Engine()
            let session = await open(path, in: app, engine: engine)
            session.goTo(page: 2, animated: false)
            session.flush()
            let saved = try entry(path, in: app)
            func crop() -> PageCrop? {
                session.placement(ofSpread: session.currentSpread, in: Self.landscape)?.pages.first?.crop
            }
            XCTAssertEqual(current(session), [2, 3], what)
            XCTAssertEqual(crop(), .whole, what)

            engine.isMoving = true
            engine.reloads = []
            gate.resume()
            let isKnown = await eventually { app.facts.facts(for: path)?.book.complete == true }
            XCTAssertTrue(isKnown, what)
            let isWaiting = await eventually { session.isLayoutWaiting }
            XCTAssertTrue(isWaiting, what)
            await settle(0.1)
            XCTAssertEqual(current(session), [2, 3], what)
            XCTAssertEqual(crop(), .whole, what)
            XCTAssertEqual(engine.reloads, [], what)
            engine.geometryChanges = 0

            if choosing {
                try choose("4ページと5ページを組む", in: session)
                XCTAssertEqual(current(session), [3, 4], what)
            } else {
                engine.isMoving = false
                XCTAssertTrue(session.regroup())
                XCTAssertEqual(current(session), [1, 2], what)
                XCTAssertEqual(session.currentIdx, 2, what)
            }
            XCTAssertFalse(session.isLayoutWaiting, what)
            XCTAssertEqual(try XCTUnwrap(crop()).y, 0.038, accuracy: 1e-9, what)
            XCTAssertEqual(engine.reloads, [session.currentSpread], what)
            XCTAssertEqual(engine.geometryChanges, 0, what)

            // The same again tells nothing new.
            let work = try XCTUnwrap(session.work)
            for _ in 1...3 { session.learnFromFacts(in: work, around: session.currentIdx) }
            XCTAssertFalse(session.regroup(), what)
            XCTAssertEqual(session.work, work, what)
            XCTAssertEqual(engine.reloads.count, 1, what)
            await settle(0.7)
            XCTAssertEqual(try entry(path, in: app), saved, what)
            session.close()
            XCTAssertEqual(try entry(path, in: app), saved, what)
        }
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

        // One drawer at a time, straight from the one to the other.
        session.toggleDrawer(.light)
        session.toggleDrawer(.pairs)
        XCTAssertEqual(session.openDrawer, .pairs)
        session.toggleDrawer(.light)
        XCTAssertEqual(session.openDrawer, .light)
        session.viewportChanged(Self.portrait)
        XCTAssertEqual(session.openDrawer, .light, "it has a place upright, too")
        session.viewportChanged(Self.landscape)
        session.toggleDrawer(.light)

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
        let server = PreviewServer([.init("S/V", chapters: [("S/V/1", 3), ("S/V/2", 4)]),
                                    .init("V", chapters: [("V/1", 3), ("V/2", 4)])])
        server.start()
        let app = launch(server)
        await app.keepFacts("S/V", "V")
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

        // The one before is not on the shelf. Only the facts say that this one
        // is not the first.
        let alone = await open("V/2", in: app, isThere: { $0 == "V/2" })
        XCTAssertEqual(alone.work?.chapters.map(\.fullPath), ["V/2"])
        XCTAssertEqual(pairs(alone), [[0, 1], [2, 3]])
        try choose("1ページだけ", in: alone)
        XCTAssertEqual(pairs(alone), [[0], [1, 2], [3]])
        XCTAssertEqual(pins("V/2/p00"), .string("apart"))
        let both = await open("V/1", in: app)
        XCTAssertEqual(pairs(both), [[0], [1, 2], [3], [4, 5], [6]])
    }

    // MARK: - What is saved

    private func entry(_ path: String, in app: PreviewHarness) throws -> ReadingProgressStore.Entry {
        try XCTUnwrap(app.progress.entries[path])
    }

    /// On [2, 3] of [0, 1][2, 3][4], saved, by somebody who has read on: news
    /// from another device moves nothing any more.
    private func inTheMiddle(of path: String = "Book", in app: PreviewHarness) async throws
        -> (ReaderSession, ReadingProgressStore.Entry) {
        closeAll()
        notes.set(notes.notes.map { ($0.key, nil) })
        let session = await open(path, in: app)
        for page in [0, 2] { session.goTo(page: page, animated: false) }
        session.flush()
        XCTAssertEqual(current(session), [2, 3])
        let saved = try entry(path, in: app)
        XCTAssertEqual(saved.page, 2)
        XCTAssertFalse(saved.isFinished)
        return (session, saved)
    }

    /// Up to the last page by way of a chosen pair: the book is read once the
    /// reader goes on or leaves. Choosing by itself saves nothing.
    func testAChosenPairWithTheLastPageFinishesTheBook() async throws {
        let server = PreviewServer([.init("Book", pages: 5)])
        server.start()
        withoutFacts()
        let app = launch(server)

        for goesOn in [true, false] {
            let (session, saved) = try await inTheMiddle(in: app)
            try choose("4ページと5ページを組む", in: session)
            XCTAssertEqual(current(session), [3, 4])
            await settle(0.7)
            XCTAssertEqual(try entry("Book", in: app), saved, "saved by the choice alone")
            if goesOn {
                session.turn(.next)
                XCTAssertTrue(session.endReached)
                let isSaved = await eventually { app.progress.entries["Book"] != saved }
                XCTAssertTrue(isSaved)
            } else {
                session.close()
            }
            XCTAssertTrue(try entry("Book", in: app).isFinished, "goes on: \(goesOn)")
            XCTAssertEqual(try entry("Book", in: app).page, 3)
        }

        // The choice was taken back: the last page is not on screen.
        let (undone, before) = try await inTheMiddle(in: app)
        try choose("4ページと5ページを組む", in: undone)
        undone.undoPairCorrections()
        XCTAssertEqual(current(undone), [2, 3])
        undone.close()
        XCTAssertEqual(try entry("Book", in: app), before)

        // Another device has read on. Whoever chooses knows of the page it
        // was at then, and not of what comes later.
        for isLater in [false, true] {
            let (session, mine) = try await inTheMiddle(in: app)
            func news() {
                app.progress.mergeRemote(path: "Book", page: 1, total: 5, ts: mine.ts + 1)
            }
            if !isLater { news() }
            XCTAssertEqual(current(session), [2, 3])
            try choose("4ページと5ページを組む", in: session)
            if isLater { news() }
            XCTAssertEqual(current(session), [3, 4])
            session.close()
            XCTAssertEqual(try entry("Book", in: app).page, isLater ? 1 : 3, "later: \(isLater)")
            XCTAssertEqual(try entry("Book", in: app).isFinished, !isLater, "later: \(isLater)")
        }

        // Also where the choice only adds the last page beside the one read.
        let (adding, alone) = try await inTheMiddle(in: app)
        try choose("4ページと5ページを組む", in: adding)
        try choose("4ページだけ", in: adding)
        app.progress.mergeRemote(path: "Book", page: 1, total: 5, ts: alone.ts + 1)
        XCTAssertEqual(current(adding), [3])
        try choose("4ページと5ページを組む", in: adding)
        XCTAssertEqual(try entry("Book", in: app).page, 1)
        adding.close()
        XCTAssertEqual(try entry("Book", in: app).page, 3)
        XCTAssertTrue(try entry("Book", in: app).isFinished)

        // It was read before: nothing is new, on any device.
        for goesOn in [true, false] {
            let (session, _) = try await inTheMiddle(in: app)
            session.turn(.next)
            session.flush()
            let read = try entry("Book", in: app)
            XCTAssertEqual(read.page, 4)
            try choose("4ページと5ページを組む", in: session)
            XCTAssertEqual(current(session), [3, 4])
            if goesOn {
                session.turn(.next)
                await settle(0.7)
            }
            session.close()
            XCTAssertEqual(try entry("Book", in: app), read, "goes on: \(goesOn)")
        }
    }

    /// The pair is not why a chapter is saved, nor why it is not. Left or
    /// closed, it is saved as it would be without.
    func testAnyOtherPairIsNoReasonToSave() async throws {
        let server = PreviewServer([.init("Book", pages: 5), .init("New", pages: 5),
                                    .init("Paired", pages: 5), .init("Again", pages: 5),
                                    .init("S/V", chapters: [("S/V/1", 5), ("S/V/2", 2)]),
                                    .init("S/W", chapters: [("S/W/1", 5), ("S/W/2", 2)])])
        server.start()
        withoutFacts()
        let app = launch(server)

        // With a record: it stays.
        app.progress.mergeRemote(path: "Book", page: 0, total: 5, ts: 1_000)
        let known = await open("Book", in: app)
        let before = try entry("Book", in: app)
        try choose("2ページと3ページを組む", in: known)
        XCTAssertEqual(known.currentIdx, 1)
        await settle(0.7)
        XCTAssertEqual(try entry("Book", in: app), before)
        known.close()
        XCTAssertEqual(try entry("Book", in: app), before)

        // Without one: none for the pair, but one for the chapter left or the
        // book closed, as without a pair (`isPaired`).
        for (path, isPaired) in [("S/V", true), ("S/W", false)] {
            let session = await open("\(path)/1", in: app)
            if isPaired {
                try choose("2ページと3ページを組む", in: session)
                await settle(0.7)
            }
            XCTAssertNil(app.progress.entries["\(path)/1"], path)
            session.goToNextChapter()
            XCTAssertEqual(try entry("\(path)/1", in: app).page, isPaired ? 1 : 0)
            XCTAssertFalse(try entry("\(path)/1", in: app).isFinished)
        }
        let new = await open("New", in: app)
        try choose("2ページと3ページを組む", in: new)
        await settle(0.7)
        XCTAssertNil(app.progress.entries["New"])
        new.close()
        XCTAssertEqual(try entry("New", in: app).page, 1)

        // From the start: the old position goes, as without a pair.
        for (path, isPaired) in [("Paired", true), ("Again", false)] {
            app.progress.mergeRemote(path: path, page: 3, total: 5, ts: 1_000)
            let again = await open(path, in: app, isFromStart: true)
            XCTAssertEqual(again.currentIdx, 0)
            if isPaired { try choose("2ページと3ページを組む", in: again) }
            await settle(0.7)
            XCTAssertEqual(try entry(path, in: app).page, 3, path)
            again.close()
            XCTAssertEqual(try entry(path, in: app).page, isPaired ? 1 : 0, path)
        }
    }

    /// What another device wrote since stays as it is, also where it names the
    /// very page on screen: that device has not seen the one beside it.
    func testNewsOfThePageOnScreenStays() async throws {
        let server = PreviewServer([.init("Book", pages: 4)])
        server.start()
        withoutFacts()
        let app = launch(server)
        let session = await open("Book", in: app)
        for page in [0, 2] { session.goTo(page: page, animated: false) }
        session.flush()
        let mine = try entry("Book", in: app)
        XCTAssertTrue(mine.isFinished)
        for page in [1, 2] {
            app.progress.mergeRemote(path: "Book", page: page, total: 4, ts: mine.ts + page)
        }
        XCTAssertEqual(current(session), [2, 3])
        let theirs = try entry("Book", in: app)
        XCTAssertFalse(theirs.isFinished)
        session.close()
        XCTAssertEqual(try entry("Book", in: app), theirs)
    }

    /// Where the reader followed another device to, a pair can be chosen, too:
    /// that is no turn. The other device's record stays, and so does the way
    /// back.
    func testAChosenPairLeavesTheWayBack() async throws {
        let server = PreviewServer([.init("Book", pages: 9)])
        server.start()
        withoutFacts()
        let app = launch(server)
        let session = await open("Book", in: app)
        app.progress.mergeRemote(path: "Book", page: 4, total: 9, ts: 1_000)
        XCTAssertEqual(current(session), [4, 5])
        XCTAssertEqual(session.wayBack?.text, "Book 1ページへ戻る")
        await settle(0.7)
        let theirs = try entry("Book", in: app)
        try choose("6ページと7ページを組む", in: session)
        XCTAssertEqual(current(session), [5, 6])
        XCTAssertEqual(session.wayBack?.text, "Book 1ページへ戻る")
        session.flush()
        XCTAssertEqual(try entry("Book", in: app), theirs)

        session.goBack()
        XCTAssertNil(session.wayBack)
        XCTAssertEqual(session.currentIdx, 0)
        session.close()
        XCTAssertEqual(try entry("Book", in: app).page, 0)
    }

    /// The last page came up beside the one being read, without any choice:
    /// on into the next chapter, the one before is read.
    func testLateFactsWithTheLastPageFinishTheChapter() async throws {
        let server = PreviewServer([.init("S/V", chapters: [("S/V/1", 5), ("S/V/2", 2)])])
        server.start()
        let gate = AsyncGate()
        intercept { request in
            if request.url?.path == "/api/v1/book" { await gate.wait() }
            return nil
        }
        let app = launch(server)
        app.progress.mergeRemote(path: "S/V/1", page: 3, total: 5, ts: 1_000)
        let session = await open("S/V/1", in: app)
        XCTAssertEqual(session.currentIdx, 3)
        XCTAssertEqual(current(session), [2, 3])
        gate.resume()
        let isRegrouped = await eventually { self.current(session) == [3, 4] }
        XCTAssertTrue(isRegrouped, "\(pairs(session))")
        await settle(0.7)
        XCTAssertFalse(try entry("S/V/1", in: app).isFinished, "saved by the facts alone")
        session.turn(.next)
        XCTAssertEqual(current(session), [5, 6])
        XCTAssertTrue(try entry("S/V/1", in: app).isFinished)
        XCTAssertEqual(try entry("S/V/1", in: app).page, 3)
    }

    /// Read on into chapters that came to the shelf meanwhile: their pages
    /// pair up by what is known, as those of the chapter before do.
    func testChaptersThatCameMeanwhilePairUp() async throws {
        var volume = PreviewServer.Volume("S/V", chapters: [("S/V/1", 3), ("S/V/2", 5)])
        volume.sizes = [3: CGSize(width: 2000, height: 1422)]
        let server = PreviewServer([volume])
        server.start()
        let app = launch(server)
        await app.keepFacts("S/V")
        pin(["S/V/1/p00": .together, "S/V/2/p00": .together])
        var hasCome = false
        let engine = Engine()
        let session = await open("S/V/1", in: app, engine: engine,
                                 isThere: { $0 != "S/V/2" || hasCome })
        XCTAssertEqual(pairs(session), [[0, 1], [2]])
        session.turn(.next)
        hasCome = true
        session.turn(.next)
        // Nothing has landed yet: this is how the pages slide in.
        XCTAssertEqual(pairs(session), [[0, 1], [2], [3, 4], [5], [6], [7]])
        XCTAssertEqual(current(session), [3, 4])
        XCTAssertEqual(engine.reloads.last, 1)
        session.undoPairCorrections()
        XCTAssertEqual(pairs(session), [[0], [1, 2], [3], [4, 5], [6], [7]])
        XCTAssertEqual(current(session), [3])
    }

    /// The end face covers the pages: there is nothing to choose. Pages that
    /// pair up anew under it do not take it away.
    func testTheEndFaceHasNoPairs() async throws {
        let server = PreviewServer([.init("Book", pages: 5)])
        server.start()
        withoutFacts()
        let app = launch(server)
        let session = await open("Book", in: app)
        session.goTo(page: 4, animated: false)
        if !session.chromeVisible { session.toggleChrome() }
        session.toggleDrawer(.pairs)
        XCTAssertGreaterThan(session.pairChoices.count, 1)
        session.turn(.next)
        XCTAssertTrue(session.endReached)
        XCTAssertEqual(session.pairChoices, [])
        session.turn(.toggleChrome)
        XCTAssertTrue(session.chromeVisible)
        XCTAssertNil(session.openDrawer)

        let spoken = try SpokenControls()
        defer { spoken.end() }
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = UIWindow(windowScene: try XCTUnwrap(scene))
        window.frame = CGRect(origin: .zero, size: Self.landscape)
        window.rootViewController = UIHostingController(
            rootView: ReaderChrome(session: session, onClose: {})
                .environmentObject(ExternalDisplayStore()))
        window.isHidden = false
        defer { window.isHidden = true }
        /// The controls of the panel that can be used, by whether the pairs
        /// are among them.
        func offersPairs(_ expected: Bool) async -> Bool {
            await eventually {
                let names = spoken.controls(in: window).compactMap(\.label)
                return names.contains("明るさ") && names.contains("見開きの組み") == expected
            }
        }
        let isOff = await offersPairs(false)
        XCTAssertTrue(isOff, "the end face covers the pages")

        pin(["Book/p03": .together])
        XCTAssertTrue(session.endReached)
        XCTAssertEqual(current(session), [3, 4])
        session.turn(.previous)
        XCTAssertFalse(session.endReached)
        XCTAssertEqual(current(session), [3, 4])
        XCTAssertEqual(session.currentIdx, 4)
        XCTAssertGreaterThan(session.pairChoices.count, 1)
        if !session.chromeVisible { session.toggleChrome() }
        let isOn = await offersPairs(true)
        XCTAssertTrue(isOn)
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
        // Another device paired pages 4 and 5 long ago. This one hears of it
        // only after its own choice, which pairs 4 with 3.
        intercept { request in
            guard request.url?.path == "/api/v1/reader-state" else { return nil }
            let old = ["key": "pin/Book/p03.jpg", "value": "together", "ts": 1_000] as [String: Any]
            return StubURLProtocol.json([
                "rev": 1, "items": request.httpMethod == "GET" ? [old] : []] as [String: Any])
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
        var items: [String: String] = [:]
        for item in sent() {
            items[try XCTUnwrap(item["key"] as? String)]
                = item["value"] is NSNull ? "null" : item["value"] as? String
        }
        XCTAssertEqual(items, ["pin/Book/p01.jpg": "null", "pin/Book/p02.jpg": "together",
                               "pin/Book/p03.jpg": "null"])
        XCTAssertNil(pins("Book/p03"))
        XCTAssertEqual(current(session), [2, 3])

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
                                    .init("S/W", chapters: [("S/W/1", 3), ("S/W/2", 3)]),
                                    .init("V", chapters: [("V/1", 3), ("V/2", 4)])])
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

        // Corrected in a chapter that this reader does not go through.
        await app.keepFacts("V")
        pin(["V/2/p00": .apart])
        let alone = await open("V/1", in: app, isThere: { $0 == "V/1" })
        XCTAssertEqual(alone.work?.chapters.count, 1)
        XCTAssertTrue(alone.hasPairCorrections)
        alone.undoPairCorrections()
        XCTAssertNil(pins("V/2/p00"))
        XCTAssertFalse(alone.hasPairCorrections)
        XCTAssertEqual(pins("S/W/1/p00"), .string("together"))
    }
}
