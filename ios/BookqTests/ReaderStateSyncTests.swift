import BookqCore
import Combine
import os
import XCTest
@testable import Bookq

/// `ReaderStateSync` against a stubbed `/api/v1/reader-state`: what it asks,
/// what it sends, and what the device believes afterwards.
@MainActor
final class ReaderStateSyncTests: XCTestCase {
    private typealias Response = StubURLProtocol.Response

    private var account = "alice"
    private var now = 0
    private var clock: ManualClock!

    override func setUp() async throws {
        account = "alice"
        now = 1_000
        clock = ManualClock()
        startAfresh()
    }

    override func tearDown() async throws { startAfresh() }

    private func startAfresh() {
        StubURLProtocol.reset()
        for key in UserDefaults.standard.dictionaryRepresentation().keys
        where key.hasPrefix(ReaderNotesStore.storagePrefix) {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    /// As at launch: what the device keeps, and a sync that has done nothing.
    private func launch() -> ReaderNotesStore {
        let store = ReaderNotesStore(scopeProvider: { "unit.test|\(self.account)" })
        store.nowMs = { self.now }
        let sync = ReaderStateSync(api: StubURLProtocol.api())
        let clock = clock!
        sync.sleep = { try await clock.sleep($0) }
        store.attach(sync)
        return store
    }

    // MARK: - The server

    nonisolated private static func answer(rev: Int = 1, _ items: [[String: Any]] = []) -> Response {
        StubURLProtocol.json(["rev": rev, "items": items])
    }

    nonisolated private static func refusal(_ status: Int) -> Response {
        StubURLProtocol.json(["detail": "no"], status: status)
    }

    /// `put` gets the keys of the request.
    private func serve(get: Response = ReaderStateSyncTests.answer(),
                       put: @escaping @Sendable ([String]) -> Response = { _ in ReaderStateSyncTests.answer() }) {
        // Runs on the URL loading thread, like the closures inside it.
        StubURLProtocol.handler = { @Sendable request in
            request.httpMethod == "PUT"
                ? put(Self.items(StubURLProtocol.requests.last).map { $0["key"] as! String })
                : get
        }
    }

    nonisolated private static func items(_ rec: StubURLProtocol.Rec?) -> [[String: Any]] {
        StubURLProtocol.decodedBody(rec)?["items"] as? [[String: Any]] ?? []
    }

    private func requests(_ method: String) -> [StubURLProtocol.Rec] {
        StubURLProtocol.requests.filter {
            $0.request.url?.path == "/api/v1/reader-state" && $0.request.httpMethod == method
        }
    }

    private var asked: [String?] { requests("GET").map { $0.request.url?.query } }
    /// The items of each PUT.
    private var sent: [[[String: Any]]] { requests("PUT").map(Self.items) }
    private var sentKeys: [[String]] { sent.map { $0.map { $0["key"] as! String } } }

    // MARK: - Notes

    private static let page = "mark/Other/p00.jpg"

    /// Each a millisecond after the one before.
    private func mark(_ keys: [String], in store: ReaderNotesStore) {
        for key in keys {
            now += 1
            store.set([(key, .object([:]))])
        }
    }

    private func keys(_ count: Int) -> [String] {
        (1...count).map { "mark/Book/p\($0).jpg" }
    }

    private func unsentKeys(_ store: ReaderNotesStore) -> [String] { store.unsent.map(\.key) }

    // MARK: - Fetching

    func testAsksOnlyForWhatChanged() async {
        let store = launch()
        serve(get: Self.answer(rev: 41), put: { _ in Self.answer(rev: 99) })
        mark([Self.page], in: store)
        await store.syncWithServer()
        XCTAssertEqual(sent.count, 1)
        // The number of a PUT says nothing about what other devices wrote.
        serve(get: Self.answer(rev: 12))
        await store.syncWithServer()
        await store.syncWithServer()
        XCTAssertEqual(asked, ["since=0", "since=41", "since=12"])

        await launch().syncWithServer()
        XCTAssertEqual(asked.last, "since=12")
    }

    func testNothingIsSentWhenTheFetchFails() async {
        for failure in [URLError.Code?.none, .notConnectedToInternet] {
            startAfresh()
            let store = launch()
            mark([Self.page], in: store)
            StubURLProtocol.failWith = failure
            serve(get: Self.refusal(500))
            await store.syncWithServer()
            XCTAssertEqual(asked.count, 1)
            XCTAssertEqual(sent.count, 0)
            XCTAssertEqual(unsentKeys(store), [Self.page])

            StubURLProtocol.failWith = nil
            serve()
            await store.syncWithServer()
            XCTAssertEqual(sentKeys, [[Self.page]])
            XCTAssertEqual(unsentKeys(store), [])
        }
    }

    /// The spec's own example: one bookmark, and one that was removed.
    func testReadsTheAnswerOfTheSpec() async {
        StubURLProtocol.handler = { _ in StubURLProtocol.specExample("getReaderState") }
        let store = launch()
        await store.syncWithServer()
        XCTAssertEqual(store.notes.count, 2)
        XCTAssertEqual(store.pages(with: .bookmark), ["潮風の町 第1巻/012.jpg"])
        XCTAssertEqual(store.rev, 1_716_000_100_250)
    }

    // MARK: - Sending

    func testSendsUnsentNotesInBatches() async {
        serve()
        let store = launch()
        mark([Self.page], in: store)
        await store.syncWithServer()
        XCTAssertEqual(sentKeys, [[Self.page]])
        StubURLProtocol.requests = []

        let first = now + 1
        let all = keys(230)
        mark(all, in: store)
        now += 1
        let removed = [all[3], all[229]]
        store.set(removed.map { ($0, nil) })
        await store.syncWithServer()
        XCTAssertEqual(sent.map(\.count), [200, 30])
        let items = sent.flatMap { $0 }
        XCTAssertEqual(Set(items.map { $0["key"] as! String }), Set(all))
        for item in items {
            XCTAssertEqual(Set(item.keys), ["key", "value", "ts"])
            let key = item["key"] as! String
            if removed.contains(key) {
                XCTAssertTrue(item["value"] is NSNull, key)
                XCTAssertEqual(item["ts"] as? Int, now, key)
            } else {
                XCTAssertEqual((item["value"] as? [String: Any])?.count, 0, key)
                XCTAssertEqual(item["ts"] as? Int, all.firstIndex(of: key).map { first + $0 }, key)
            }
        }

        await store.syncWithServer()
        XCTAssertEqual(sent.count, 2)
    }

    func testARefusedRequestIsHalved() async {
        let store = launch()
        let all = keys(8), bad = all[2]
        mark(all, in: store)
        serve(put: { $0.contains(bad) ? Self.refusal(400) : Self.answer() })
        await store.syncWithServer()
        XCTAssertEqual(sent.map(\.count), [8, 4, 2, 2, 1, 1, 4])
        XCTAssertEqual(unsentKeys(store), [bad])

        // The next change does not bring the refused one along; it would be
        // refused each time.
        mark([Self.page], in: store)
        await waitForTimer(ofChange: 9)
        clock.advance(by: ReaderStateSync.changeDelay)
        let arrived = await eventually { self.unsentKeys(store) == [bad] }
        XCTAssertTrue(arrived)
        XCTAssertEqual(sentKeys.dropFirst(7), [[Self.page]])

        serve()
        await store.syncWithServer()
        XCTAssertEqual(sentKeys.dropFirst(8), [[bad]])
        XCTAssertEqual(unsentKeys(store), [])
    }

    func testUnauthorizedKeepsEverythingUnsent() async {
        for status in [401, 403] {
            startAfresh()
            let store = launch()
            mark(keys(5), in: store)
            serve(put: { _ in Self.refusal(status) })
            await store.syncWithServer()
            XCTAssertEqual(sent.map(\.count), [5], "\(status)")
            XCTAssertEqual(unsentKeys(store), keys(5), "\(status)")
        }
    }

    func testOtherFailuresAreRetriedAtTheNextSync() async {
        for status in [404, 500, 503, nil] {
            let what = status.map(String.init) ?? "connection lost"
            startAfresh()
            let store = launch()
            mark(keys(5), in: store)
            let times = store.unsent.map(\.ts)
            StubURLProtocol.handler = { @Sendable request in
                if request.httpMethod == "PUT", let status { return Self.refusal(status) }
                // Lost between the answer to this GET and the PUT after it.
                if status == nil { StubURLProtocol.failWith = .networkConnectionLost }
                return Self.answer()
            }
            await store.syncWithServer()
            XCTAssertEqual(sent.map(\.count), [5], what)
            XCTAssertEqual(unsentKeys(store), keys(5), what)

            now += 60_000
            StubURLProtocol.failWith = nil
            serve()
            await store.syncWithServer()
            XCTAssertEqual(sent.map(\.count), [5, 5], what)
            XCTAssertEqual(sent.last?.compactMap { $0["ts"] as? Int }, times, what)
            XCTAssertEqual(unsentKeys(store), [], what)
        }
    }

    // MARK: - Which note wins

    func testTheNewerNoteWins() async {
        let store = launch()
        let other = "mark/Other/p01.jpg"
        now = 200
        store.set([(Self.page, .object([:])), (other, nil)])
        var changed: [[String]] = []
        let watch = store.changes.sink { changed.append($0) }

        for ts in [100, 200] {
            serve(get: Self.answer([["key": Self.page, "value": NSNull(), "ts": ts]]))
            await store.syncWithServer()
            XCTAssertEqual(store.notes[Self.page]?.value, .object([:]), "removed at \(ts)")
        }
        XCTAssertEqual(changed, [])
        serve(get: Self.answer([["key": Self.page, "value": NSNull(), "ts": 300]]))
        await store.syncWithServer()
        XCTAssertEqual(store.notes[Self.page], .init(value: nil, ts: 300, isSent: true))

        // The other one was changed again here, and before that elsewhere.
        now = 350
        store.set([(other, nil)])
        serve(put: { _ in Self.answer([["key": other, "value": [String: Any](), "ts": 400]]) })
        await store.syncWithServer()
        XCTAssertEqual(store.notes[other], .init(value: .object([:]), ts: 400, isSent: true))
        XCTAssertEqual(changed, [[Self.page], [other], [other]])
        watch.cancel()
    }

    /// Two changes within a millisecond, a clock set back a little, and one
    /// that had been far ahead.
    func testTheLastChangeOnThisDeviceIsTheNewest() {
        let store = launch()
        func ts(at time: Int) -> Int? {
            now = time
            store.set([(Self.page, .object([:]))])
            return store.notes[Self.page]?.ts
        }
        XCTAssertEqual(ts(at: 1_000_000), 1_000_000)
        XCTAssertEqual(ts(at: 1_000_000), 1_000_001)
        XCTAssertEqual(ts(at: 700_002), 1_000_002)
        XCTAssertEqual(ts(at: 700_002), 700_002, "300000 ms ahead")
    }

    func testAnEditDuringASendStaysUnsent() async {
        let store = launch()
        mark([Self.page], in: store)
        let gate = AsyncGate()
        defer { gate.resume() }
        StubURLProtocol.asyncHandler = { request in
            if request.httpMethod == "PUT" { await gate.wait() }
            return Self.answer()
        }
        let sync = Task { await store.syncWithServer() }
        let underWay = await eventually { self.sent.count == 1 }
        XCTAssertTrue(underWay)
        // In the same millisecond, too.
        store.set([(Self.page, nil)])
        gate.resume()
        await sync.value
        XCTAssertEqual(store.unsent.map(\.ts), [now + 1])
        XCTAssertEqual(store.notes[Self.page]?.value, nil)

        await store.syncWithServer()
        XCTAssertEqual(sent.count, 2)
        XCTAssertTrue(sent.last?.first?["value"] is NSNull)
        XCTAssertEqual(unsentKeys(store), [])
    }

    /// A sync asked for while one is under way looks at the server again: that
    /// one may have asked before the other device wrote.
    func testASyncDuringAnotherAsksAgain() async {
        let store = launch()
        let gate = AsyncGate()
        defer { gate.resume() }
        StubURLProtocol.asyncHandler = { _ in
            await gate.wait()
            return Self.answer()
        }
        let first = Task { await store.syncWithServer() }
        let underWay = await eventually { self.asked.count == 1 }
        XCTAssertTrue(underWay)
        let second = Task { await store.syncWithServer() }
        await settle()
        XCTAssertEqual(asked.count, 1, "never two at a time")
        gate.resume()
        await first.value
        await second.value
        XCTAssertEqual(asked.count, 2)
    }

    // MARK: - After a change

    func testAChangeIsSentTwoSecondsLater() async {
        serve()
        let store = launch()
        mark([Self.page], in: store)
        await waitForTimer(ofChange: 1)
        clock.advance(by: 1.5)
        mark(["mark/Other/p01.jpg"], in: store)
        await waitForTimer(ofChange: 2)
        clock.advance(by: 1.5)
        await settle()
        XCTAssertEqual(asked.count, 0, "too early")
        clock.advance(by: 0.5)
        let arrived = await eventually { store.unsent.isEmpty }
        XCTAssertTrue(arrived)
        XCTAssertEqual(sentKeys, [[Self.page, "mark/Other/p01.jpg"]])
        XCTAssertEqual(asked.count, 1)
    }

    /// The timers of the changes before it are off by then.
    private func waitForTimer(ofChange number: Int) async {
        let asleep = await eventually { self.clock.asked.count == number && self.clock.sleeping == 1 }
        XCTAssertTrue(asleep)
    }

    // MARK: - Accounts

    func testAnotherAccountNeitherSeesNorSendsThem() async {
        serve()
        let store = launch()
        mark([Self.page], in: store)
        await waitForTimer(ofChange: 1)

        account = "bob"
        store.scopeChanged()
        XCTAssertEqual(store.pages(with: .bookmark), [])
        // Alice's change was still waiting for its two seconds.
        clock.advance(by: ReaderStateSync.changeDelay)
        let askedForBob = await eventually { self.asked.count == 1 }
        XCTAssertTrue(askedForBob)
        await store.syncWithServer()
        XCTAssertEqual(store.pages(with: .bookmark), [])
        XCTAssertEqual(sent.count, 0)

        // Nobody has told the store yet.
        account = "alice"
        await store.syncWithServer()
        XCTAssertEqual(store.pages(with: .bookmark), ["Other/p00.jpg"])
        XCTAssertEqual(sentKeys, [[Self.page]])
    }

    /// The account changes while an answer is out: it is not the next one's.
    func testALateAnswerStaysWithItsAccount() async {
        let store = launch()
        mark([Self.page], in: store)
        let gate = AsyncGate()
        defer { gate.resume() }
        let answer = Self.answer(rev: 7, [["key": "mark/Hidden/p00.jpg", "value": [String: Any](), "ts": 5]])
        StubURLProtocol.asyncHandler = { _ in
            await gate.wait()
            return answer
        }
        let sync = Task { await store.syncWithServer() }
        let underWay = await eventually { self.asked.count == 1 }
        XCTAssertTrue(underWay)
        account = "bob"
        gate.resume()
        await sync.value
        XCTAssertEqual(store.scope, "unit.test|bob")
        XCTAssertEqual(store.notes.count, 0)
        XCTAssertEqual(store.rev, 0)
        XCTAssertEqual(sent.count, 0)
    }

    // MARK: - The connection

    /// 503 is the notes store being down, not the server.
    func testNotesThatCannotBeReadDoNotTurnTheAppOffline() async {
        let failures = OSAllocatedUnfairLock(initialState: 0)
        let api = BookqAPI(baseURL: URL(string: "http://unit.test")!,
                           session: StubURLProtocol.session(), tokenProvider: { nil },
                           reporter: ConnectivityReporter(
                               success: {}, unreachable: { failures.withLock { $0 += 1 } }))
        serve(get: Self.refusal(503), put: { _ in Self.refusal(503) })
        _ = try? await api.readerState(since: 0)
        _ = try? await api.putReaderState([ReaderStateItem(key: Self.page, value: .object([:]), ts: 1)])
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(sentKeys, [[Self.page]])
        XCTAssertEqual(failures.withLock { $0 }, 0)
        _ = try? await api.version()
        XCTAssertEqual(failures.withLock { $0 }, 1)
    }

    // MARK: - Other kinds of notes

    func testOtherKindsOfNotesAreCarried() async {
        let pin = "pin/Other/p01.jpg"
        serve(get: Self.answer([["key": pin, "value": "together", "ts": 5]]))
        await launch().syncWithServer()

        let store = launch()
        XCTAssertEqual(store.notes[pin]?.value, .string("together"))
        XCTAssertEqual(store.unsent.count, 0)
        store.set([(pin, .string("apart"))])
        await store.syncWithServer()
        XCTAssertEqual(sentKeys, [[pin]])
        XCTAssertEqual(sent.first?.first?["value"] as? String, "apart")
        XCTAssertEqual(store.pages(with: .bookmark).count, 0)
    }
}
