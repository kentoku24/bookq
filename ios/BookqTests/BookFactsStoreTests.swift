import BookqCore
import os
import XCTest
@testable import Bookq

/// `BookFactsStore`: what it asks the server, when it stops, and what the
/// device keeps.
@MainActor
final class BookFactsStoreTests: XCTestCase {
    private var root: URL!
    private var scope = "unit.test|a@b"
    private var showAll = false
    private var clock: ManualClock!

    override func setUp() async throws {
        StubURLProtocol.reset()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("facts-\(UUID().uuidString)", isDirectory: true)
        scope = "unit.test|a@b"
        showAll = false
        clock = ManualClock()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        StubURLProtocol.reset()
    }

    private func store() -> BookFactsStore {
        let api = StubURLProtocol.api()
        let clock = clock!
        return BookFactsStore(apiProvider: { api }, scopeProvider: { self.scope },
                              showAll: { self.showAll }, root: root,
                              sleep: { try await clock.sleep($0) })
    }

    // MARK: - A server

    /// Answers from lists of answers; the last one is repeated.
    private final class Server: Sendable {
        private struct Script {
            var works: [StubURLProtocol.Response]
            var hidden: [StubURLProtocol.Response]
            var book: [StubURLProtocol.Response]
        }
        private let script: OSAllocatedUnfairLock<Script>

        init(works: [StubURLProtocol.Response], hidden: [StubURLProtocol.Response] = [],
             book: [StubURLProtocol.Response]) {
            script = OSAllocatedUnfairLock(uncheckedState: Script(works: works, hidden: hidden, book: book))
            StubURLProtocol.handler = { [script] request in
                script.withLockUnchecked { s in
                    func next(_ list: inout [StubURLProtocol.Response]) -> StubURLProtocol.Response {
                        list.count > 1 ? list.removeFirst()
                            : list.first ?? .init(status: 404, body: Data("{}".utf8))
                    }
                    switch request.url?.path {
                    case "/api/v1/works":
                        return request.url?.query == "hidden=only" ? next(&s.hidden) : next(&s.works)
                    case "/api/v1/book": return next(&s.book)
                    default: return .init(status: 404, body: Data("{}".utf8))
                    }
                }
            }
        }
    }

    private func works(_ paths: String...) -> StubURLProtocol.Response {
        StubURLProtocol.json(["works": paths.map { path in
            ["id": path, "title": path, "books": [
                ["path": path, "label": path, "kind": "volume", "pages": 2,
                 "cover": "", "v": "", "added": 1]]]
        }])
    }

    private func book(_ path: String, complete: Bool, width: Int = 0) -> StubURLProtocol.Response {
        StubURLProtocol.json(["path": path, "complete": complete,
                              "parts": [["path": path, "title": path, "pages": 2]],
                              "pages": ["1.jpg", "2.jpg"].map {
                                  ["n": $0, "v": "1", "w": width, "h": width] as [String: Any]
                              }])
    }

    private func refused(_ status: Int) -> StubURLProtocol.Response {
        .init(status: status, body: Data("{}".utf8))
    }

    private var bookQueries: [String] {
        StubURLProtocol.requests.filter { $0.request.url?.path == "/api/v1/book" }
            .map { $0.request.url?.query ?? "" }
    }

    private var hiddenListings: Int {
        StubURLProtocol.requests.filter { $0.request.url?.query == "hidden=only" }.count
    }

    // MARK: - Kept facts

    func testKeptFactsAnswerWithoutANetwork() async {
        _ = Server(works: [works("S/1")], book: [book("S/1", complete: true, width: 80)])
        let first = store()
        first.open("S/1", onScreen: true)
        let arrived = await eventually { first.facts(for: "S/1") != nil }
        XCTAssertTrue(arrived)
        first.close("S/1")

        StubURLProtocol.reset()
        StubURLProtocol.failWith = .notConnectedToInternet
        let second = store()
        XCTAssertEqual(second.facts(for: "S/1")?.page(named: "2.jpg")?.width, 80)
        XCTAssertEqual(second.bookPath(ofLeaf: "S/1"), "S/1")
        XCTAssertNil(second.facts(for: "S/2"))
        await settle()
        XCTAssertEqual(bookQueries.count, 0, "the kept copy is read without a request")
    }

    func testFactsStayWithTheirAccount() async {
        _ = Server(works: [works("S/1")], book: [book("S/1", complete: true, width: 80)])
        let store = store()
        store.open("S/1", onScreen: true)
        let arrived = await eventually { store.facts(for: "S/1") != nil }
        XCTAssertTrue(arrived)
        store.close("S/1")

        StubURLProtocol.failWith = .notConnectedToInternet
        scope = "unit.test|b@b"
        store.scopeChanged()
        XCTAssertNil(store.facts(for: "S/1"))
        XCTAssertNil(store.bookPath(ofLeaf: "S/1"))
        scope = "unit.test|a@b"
        store.scopeChanged()
        XCTAssertEqual(store.facts(for: "S/1")?.page(named: "1.jpg")?.width, 80)
    }

    /// An answer on its way when the account changes must not be kept for
    /// the new one — also when nobody has told the store yet.
    func testAnAnswerForTheOldAccountIsDropped() async {
        let gate = AsyncGate()
        let answer = book("S/1", complete: true, width: 80), list = works("S/1")
        StubURLProtocol.asyncHandler = { request in
            guard request.url?.path == "/api/v1/book" else { return list }
            await gate.wait()
            return answer
        }
        let store = store()
        store.open("S/1", onScreen: true)
        let asked = await eventually { StubURLProtocol.hits(path: "api/v1/book") == 1 }
        XCTAssertTrue(asked)
        StubURLProtocol.asyncHandler = { _ in .init(status: 404, body: Data("{}".utf8)) }
        scope = "unit.test|b@b"
        gate.resume()
        await settle()
        XCTAssertNil(store.facts(for: "S/1"))
        XCTAssertNil(store.bookPath(ofLeaf: "S/1"))
        store.close("S/1")
    }

    // MARK: - How often it asks

    func testIncompleteFactsAreAskedForUntilComplete() async {
        let answers = [book("S/1", complete: false), book("S/1", complete: false),
                       book("S/1", complete: true, width: 80)]
        _ = Server(works: [works("S/1")], book: answers)
        let shown = store()
        shown.open("S/1", onScreen: true)
        // Its waiting question is answered at once here, so it pauses.
        let slept = await eventually { self.clock.sleeping == 1 }
        XCTAssertTrue(slept)
        clock.advance(by: 1)
        let complete = await eventually { shown.facts(for: "S/1")?.book.complete == true }
        XCTAssertTrue(complete)
        await settle()
        XCTAssertEqual(bookQueries, ["path=S%2F1", "path=S%2F1&wait=25000", "path=S%2F1&wait=25000"])
        XCTAssertEqual(clock.sleeping, 0)
        shown.close("S/1")

        StubURLProtocol.reset()
        try? FileManager.default.removeItem(at: root)
        clock = ManualClock()
        _ = Server(works: [works("S/1")], book: answers)
        let aside = store()
        aside.open("S/1", onScreen: false)
        for asked in 1...2 {
            let paused = await eventually { self.clock.sleeping == 1 }
            XCTAssertTrue(paused)
            XCTAssertEqual(bookQueries.count, asked)
            clock.advance(by: 1.9)
            await settle(0.1)
            XCTAssertEqual(bookQueries.count, asked, "not before two seconds")
            clock.advance(by: 0.1)
            let next = await eventually { self.bookQueries.count == asked + 1 }
            XCTAssertTrue(next)
        }
        let done = await eventually { aside.facts(for: "S/1")?.book.complete == true }
        XCTAssertTrue(done)
        await settle()
        XCTAssertEqual(bookQueries, Array(repeating: "path=S%2F1", count: 3))
        XCTAssertEqual(clock.asked, [2, 2])
        aside.close("S/1")
    }

    func testLessIsNeverKeptOverMore() async {
        _ = Server(works: [works("S/1")], book: [book("S/1", complete: true, width: 80)])
        let store = store()
        store.open("S/1", onScreen: true)
        let arrived = await eventually { store.facts(for: "S/1") != nil }
        XCTAssertTrue(arrived)
        store.close("S/1")

        StubURLProtocol.reset()
        _ = Server(works: [works("S/1")], book: [book("S/1", complete: false)])
        store.open("S/1", onScreen: true)
        let asked = await eventually { self.bookQueries.count == 1 }
        XCTAssertTrue(asked)
        await settle()
        XCTAssertEqual(store.facts(for: "S/1")?.page(named: "1.jpg")?.width, 80)
        XCTAssertEqual(store.facts(for: "S/1")?.book.complete, true)
        store.close("S/1")
        XCTAssertEqual(self.store().facts(for: "S/1")?.page(named: "1.jpg")?.width, 80)
    }

    func testAMissingBookIsNotAskedForAgain() async {
        _ = Server(works: [works("S/1")], book: [refused(404)])
        let gone = store()
        gone.open("S/1", onScreen: true)
        let asked = await eventually { self.bookQueries.count == 1 }
        XCTAssertTrue(asked)
        await settle()
        clock.advance(by: 60)
        await settle()
        XCTAssertEqual(bookQueries.count, 1)
        gone.close("S/1")
        gone.open("S/1", onScreen: true)
        let again = await eventually { self.bookQueries.count == 2 }
        XCTAssertTrue(again, "the next opening asks once more")
        gone.close("S/1")

        // 503: asked again after 1 s and after 2 s more, until it is closed.
        StubURLProtocol.reset()
        clock = ManualClock()
        _ = Server(works: [works("S/1")], book: [refused(503)])
        let later = store()
        later.open("S/1", onScreen: true)
        for (count, pause) in [(1, 1.0), (2, 2.0)] {
            let paused = await eventually { self.clock.sleeping == 1 }
            XCTAssertTrue(paused)
            XCTAssertEqual(bookQueries.count, count)
            clock.advance(by: pause)
            let next = await eventually { self.bookQueries.count == count + 1 }
            XCTAssertTrue(next)
        }
        XCTAssertEqual(clock.now, 3)
        let paused = await eventually { self.clock.sleeping == 1 }
        XCTAssertTrue(paused)
        later.close("S/1")
        let stopped = await eventually { self.clock.sleeping == 0 }
        XCTAssertTrue(stopped)
        clock.advance(by: 60)
        await settle()
        XCTAssertEqual(bookQueries.count, 3)

        // The list itself is not ready yet, and none is kept.
        StubURLProtocol.reset()
        try? FileManager.default.removeItem(at: root)
        clock = ManualClock()
        _ = Server(works: [refused(503), works("S/1")], book: [book("S/1", complete: true, width: 80)])
        let early = store()
        early.open("S/1", onScreen: true)
        let waits = await eventually { self.clock.sleeping == 1 }
        XCTAssertTrue(waits)
        XCTAssertEqual(clock.asked, [1])
        XCTAssertEqual(bookQueries.count, 0)
        clock.advance(by: 1)
        let found = await eventually { early.facts(for: "S/1") != nil }
        XCTAssertTrue(found)
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/works"), 2)
        XCTAssertEqual(bookQueries.count, 1)
        early.close("S/1")
    }

    /// The reader crosses into the next chapter: it is the same volume, so
    /// what was asked stands — also that there is no such volume.
    func testTheNextChapterDoesNotAskAnew() async {
        let parts = ["V/1", "V/2"].map { ["path": $0, "title": $0, "pages": 1] as [String: Any] }
        let listed = StubURLProtocol.json(["works": [["id": "V", "title": "V", "books": [
            ["path": "V", "label": "V", "kind": "volume", "pages": 2, "cover": "", "v": "",
             "added": 1, "parts": parts] as [String: Any]]] as [String: Any], ["id": "W", "title": "W", "books": [
            ["path": "W", "label": "W", "kind": "volume", "pages": 2, "cover": "", "v": "",
             "added": 1] as [String: Any]]] as [String: Any]]])
        let unfinished = StubURLProtocol.json([
            "path": "V", "complete": false, "parts": parts,
            "pages": ["1.jpg", "2.jpg"].map {
                ["n": $0, "v": "1", "w": 0, "h": 0] as [String: Any]
            }] as [String: Any])

        _ = Server(works: [listed], book: [refused(404)])
        let gone = store()
        gone.open("V/1", onScreen: true)
        let isRefused = await eventually { self.bookQueries.count == 1 }
        XCTAssertTrue(isRefused)
        await settle()
        for (new, old) in [("V/2", "V/1"), ("V/1", "V/2")] {
            gone.open(new, onScreen: true)
            gone.close(old)
            await settle()
            XCTAssertEqual(bookQueries.count, 1, new)
        }
        gone.close("V/1")
        gone.open("V/2", onScreen: true)
        let isAskedAgain = await eventually { self.bookQueries.count == 2 }
        XCTAssertTrue(isAskedAgain, "the next opening asks once more")
        gone.close("V/2")

        StubURLProtocol.reset()
        clock = ManualClock()
        _ = Server(works: [listed], book: [unfinished])
        let store = store()
        // As with books opened from one another: the next reader is up
        // before the last one closes.
        let readers = (0..<3).map { _ in ReaderVolumes(facts: store, previews: nil) }
        readers[0].read("V/1")
        let isWaiting = await eventually { self.bookQueries.count == 2 && self.clock.sleeping == 1 }
        XCTAssertTrue(isWaiting, "\(bookQueries)")
        readers[1].read("V/2")
        readers[0].close()
        await settle()
        XCTAssertEqual(bookQueries.count, 2, "the question was called off and asked anew")
        XCTAssertEqual(clock.sleeping, 1)

        // Into another volume: nothing holds on to the one that was left.
        readers[2].read("W")
        readers[1].close()
        let hasMovedOn = await eventually {
            self.bookQueries.last?.contains("path=W") == true && self.clock.sleeping == 1
        }
        XCTAssertTrue(hasMovedOn, "\(bookQueries)")
        await settle()
        XCTAssertEqual(clock.sleeping, 1, "somebody still waits to ask about V")
        let before = bookQueries.count
        clock.advance(by: 60)
        let goesOn = await eventually {
            self.bookQueries.count > before && self.clock.sleeping == 1
        }
        XCTAssertTrue(goesOn, "\(bookQueries)")
        await settle()
        for query in bookQueries.dropFirst(before) {
            XCTAssertTrue(query.contains("path=W"), query)
        }
        readers[2].close()
        let hasStopped = await eventually { self.clock.sleeping == 0 }
        XCTAssertTrue(hasStopped)
    }

    /// One reader goes on into another volume. The server is no longer asked
    /// to hold its answer about the one it left, only every two seconds; both
    /// stop when the book closes.
    func testTheVolumeThatWasLeftIsAskedAboutNowAndThen() async {
        _ = Server(works: [works("V", "W")], book: [book("V", complete: false, width: 0)])
        let store = store()
        let reader = ReaderVolumes(facts: store, previews: nil)
        func queries(_ book: String) -> [String] { bookQueries.filter { $0.contains("path=\(book)") } }
        func areAsked(_ v: Int, _ w: Int, asleep: Int) async -> Bool {
            let areThey = await eventually {
                queries("V").count == v && queries("W").count == w && self.clock.sleeping == asleep
            }
            await settle()
            return areThey && queries("V").count == v && queries("W").count == w
        }

        // The answers come at once, so there is a second between them.
        reader.read("V")
        let isRead = await areAsked(2, 0, asleep: 1)
        XCTAssertTrue(isRead, "\(bookQueries)")
        XCTAssertTrue(queries("V")[1].contains("wait="))
        reader.read("W")
        let isLeft = await areAsked(2, 2, asleep: 2)
        XCTAssertTrue(isLeft, "\(bookQueries)")

        clock.advance(by: 1)
        let first = await areAsked(3, 3, asleep: 2)
        XCTAssertTrue(first, "\(bookQueries)")
        clock.advance(by: 1)
        let onlyW = await areAsked(3, 4, asleep: 2)
        XCTAssertTrue(onlyW, "\(bookQueries)")
        clock.advance(by: 1)
        let both = await areAsked(4, 5, asleep: 2)
        XCTAssertTrue(both, "\(bookQueries)")
        XCTAssertFalse(queries("V")[2...].contains { $0.contains("wait=") }, "\(bookQueries)")
        XCTAssertTrue(queries("W")[1...].allSatisfy { $0.contains("wait=") }, "\(bookQueries)")

        reader.close()
        let haveStopped = await eventually { self.clock.sleeping == 0 }
        XCTAssertTrue(haveStopped)
        clock.advance(by: 60)
        let none = await areAsked(4, 5, asleep: 0)
        XCTAssertTrue(none, "\(bookQueries)")
    }

    // MARK: - Hidden volumes

    func testAHiddenVolumeIsFoundOnlyWhileAllAreShown() async {
        _ = Server(works: [works("S/1")], hidden: [works("Secret/1")],
                   book: [book("Secret/1", complete: true, width: 80)])
        let store = store()
        store.open("Secret/1", onScreen: true)
        let listed = await eventually { StubURLProtocol.hits(path: "api/v1/works") == 1 }
        XCTAssertTrue(listed)
        await settle()
        XCTAssertNil(store.facts(for: "Secret/1"))
        XCTAssertEqual(hiddenListings, 0)
        XCTAssertEqual(bookQueries.count, 0)
        store.close("Secret/1")

        showAll = true
        store.open("Secret/1", onScreen: true)
        let found = await eventually { store.facts(for: "Secret/1") != nil }
        XCTAssertTrue(found)
        await settle()
        XCTAssertEqual(hiddenListings, 1)
        XCTAssertEqual(bookQueries.count, 1)
        store.close("Secret/1")
    }

    // MARK: - The two endpoints

    /// An unchanged list is a 304, answered with the one before.
    func testAnUnchangedListIsNotSentAgain() async throws {
        var first = works("S/1")
        first.headers = ["ETag": "\"w1\""]
        let full = first
        StubURLProtocol.handler = { request in
            request.value(forHTTPHeaderField: "If-None-Match") == "\"w1\""
                ? .init(status: 304, body: Data()) : full
        }
        let api = StubURLProtocol.api()
        let one = try await api.works(), two = try await api.works()
        XCTAssertEqual(one.works.map(\.id), ["S/1"])
        XCTAssertEqual(two.works.map(\.id), ["S/1"])
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/works"), 2)
    }

    /// A 503 for one book is about that book: the app stays online.
    func testABookThatCannotBeReadDoesNotTurnTheAppOffline() async {
        let failures = OSAllocatedUnfairLock(initialState: 0)
        let api = BookqAPI(baseURL: URL(string: "http://unit.test")!,
                           session: StubURLProtocol.session(), tokenProvider: { nil },
                           reporter: ConnectivityReporter(
                               success: {}, unreachable: { failures.withLock { $0 += 1 } }))
        StubURLProtocol.handler = { _ in .init(status: 503, body: Data("{}".utf8)) }
        _ = try? await api.bookFacts(path: "S/1")
        _ = try? await api.works()
        XCTAssertEqual(failures.withLock { $0 }, 0)
        _ = try? await api.version()
        XCTAssertEqual(failures.withLock { $0 }, 1)
    }
}
