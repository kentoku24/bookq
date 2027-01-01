import BookqCore
import XCTest
@testable import Bookq

/// ProgressSync + ReadingProgressStore — test_reading_position.py parity:
/// dedup key, stale-ts merge, backoff on transient, drop on definitive
/// 4xx, pull-fail never clobbers, boot merge (remote-newer adopts /
/// local-newer pushes), remove clears everything.
@MainActor
final class ProgressSyncTests: XCTestCase {
    private var api: BookqAPI!
    private var sync: ProgressSync!

    override func setUp() async throws {
        StubURLProtocol.reset()
        // Scoped keys survive across runs inside the simulator's
        // UserDefaults db — sweep the whole prefix or stale
        // `bookq_progress_v1:h|*` entries leak into scope tests.
        for key in UserDefaults.standard.dictionaryRepresentation().keys
            where key.hasPrefix(ReadingProgressStore.storagePrefix) {
            UserDefaults.standard.removeObject(forKey: key)
        }
        api = StubURLProtocol.api()
        sync = ProgressSync(api: api)
        sync.sleep = { _ in }            // timers fire immediately
    }

    override func tearDown() async throws {
        // Drain before the next test's StubURLProtocol.reset(): armed
        // retry timers / in-flight sendTasks outlive the test and their
        // late requests would land in the NEXT test's `requests` —
        // e.g. testSyncPushesNewerLocal's trailing PUT broke
        // testTransientRetriesWithSameTs's last-record assertion on CI.
        sync?.reset()
        sync = nil
    }

    private func waitPuts(_ n: Int,
                          file: StaticString = #filePath,
                          line: UInt = #line) async {
        for _ in 0..<200 {
            if StubURLProtocol.hits(path: "api/v1/reading-positions") >= n { return }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("expected \(n) reading-position requests", file: file, line: line)
    }

    private func getJSON(_ rec: StubURLProtocol.Rec?) -> [String: Any]? {
        StubURLProtocol.decodedBody(rec)
    }

    // MARK: - Dedup / coalescing

    /// Burst of turns coalesces — same-folder pushes keep the ORIGINAL ts
    /// (web: position.ts is the oldest unflushed record for that key).
    func testSameKeyCoalescesKeepsOriginalTs() async {
        StubURLProtocol.handler = { _ in StubURLProtocol.json([:]) }
        sync.push(.init(folder: "A", page: 1, total: 10, ts: 1000))
        sync.push(.init(folder: "A", page: 1, total: 10, ts: 1500))
        sync.flush()
        await waitPuts(1)
        let body = getJSON(StubURLProtocol.last(path: "api/v1/reading-positions"))
        XCTAssertEqual(body?["ts"] as? Int, 1000)
    }

    /// Different position = newest record wins; older is dropped.
    func testNewestRecordWins() async {
        StubURLProtocol.handler = { _ in StubURLProtocol.json([:]) }
        sync.push(.init(folder: "A", page: 1, total: 10, ts: 1000))
        sync.push(.init(folder: "A", page: 5, total: 10, ts: 2000))
        sync.flush()
        await waitPuts(1)
        let body = getJSON(StubURLProtocol.last(path: "api/v1/reading-positions"))
        XCTAssertEqual(body?["page"] as? Int, 5)
        XCTAssertEqual(body?["ts"] as? Int, 2000)
    }

    /// After a successful send, re-pushing the identical position is a
    /// no-op (lastSentKey dedup) — mirrors web sending dedupe.
    func testIdenticalResendSkipped() async {
        StubURLProtocol.handler = { _ in StubURLProtocol.json([:]) }
        let r = ProgressSync.Record(folder: "A", page: 3, total: 10, ts: 1)
        sync.push(r); sync.flush()
        await waitPuts(1)
        sync.push(r); sync.flush()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/reading-positions"), 1)
    }

    /// v1 wire shape — `folder` travels as `?folder=` query param, the
    /// body is exactly {page,total,ts} (folder must NOT be in the body).
    func testPutSendsFolderInQueryNotBody() async {
        StubURLProtocol.handler = { _ in StubURLProtocol.json(["status": "ok"]) }
        sync.push(.init(folder: "Works/vol 1", page: 3, total: 10, ts: 42))
        sync.flush()
        await waitPuts(1)
        let rec = StubURLProtocol.last(path: "api/v1/reading-positions")
        XCTAssertTrue(rec?.request.url?.query?.contains("folder=") == true)
        XCTAssertTrue(rec?.request.url?.query?.contains("vol%201") == true
                      || rec?.request.url?.query?.contains("vol+1") == true)
        let body = getJSON(rec)
        XCTAssertNil(body?["folder"])
        XCTAssertEqual(body?["page"] as? Int, 3)
        XCTAssertEqual(body?["ts"] as? Int, 42)
    }

    // MARK: - Failure handling

    /// 408/429/5xx/network → requeue + retry (transient); definitive 4xx
    /// (400/403/404) → drop silently.
    func testDroppableMatrix() {
        for s in [400, 401, 403, 404, 422] {
            XCTAssertTrue(ProgressSync.droppable(s), "\(s) should drop")
        }
        for s in [408, 429, 500, 502, 503] {
            XCTAssertFalse(ProgressSync.droppable(s), "\(s) should retry")
        }
    }

    /// A definitive 4xx drops the record — no retry ever reaches the wire.
    func test4xxDropsWithoutRetry() async {
        StubURLProtocol.handler = { _ in StubURLProtocol.json([:], status: 404) }
        sync.push(.init(folder: "A", page: 1, total: 10, ts: 1))
        sync.flush()
        await waitPuts(1)
        // Drop (not retry) proof needs a window where a retry could have fired.
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/reading-positions"), 1)
    }

    /// 401/403 surface as `APIError.unauthorized` (after BookqAPI's one
    /// refresh attempt) — they must drop like any definitive 4xx, not be
    /// retried on backoff forever.
    func testUnauthorizedDropsWithoutRetry() async {
        for status in [401, 403] {
            StubURLProtocol.reset()
            sync.reset()
            StubURLProtocol.handler = { _ in StubURLProtocol.json([:], status: status) }
            sync.push(.init(folder: "A", page: status, total: 1000, ts: status))
            sync.flush()
            await waitPuts(1)
            try? await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/reading-positions"), 1,
                           "HTTP \(status) must drop, not retry")
        }
    }

    /// Transient 503 → same record retried until success; ts preserved.
    func testTransientRetriesWithSameTs() async {
        var calls = 0
        StubURLProtocol.handler = { _ in
            calls += 1
            return calls < 3
                ? StubURLProtocol.json([:], status: 503)
                : StubURLProtocol.json([:])
        }
        sync.push(.init(folder: "A", page: 2, total: 10, ts: 777))
        sync.flush()
        await waitPuts(3)
        let body = getJSON(StubURLProtocol.last(path: "api/v1/reading-positions"))
        XCTAssertEqual(body?["ts"] as? Int, 777)
    }

    // MARK: - pull / remove

    /// pull distinguishes empty-from-fetch-failure via `ok`.
    func testPullOkVsFail() async {
        StubURLProtocol.handler = { _ in
            StubURLProtocol.json(["positions": [["folder": "B", "page": 4,
                                                 "total": 9, "ts": 55]]])
        }
        var res = await sync.pull()
        XCTAssertTrue(res.ok)
        XCTAssertEqual(res.positions.map(\.folder), ["B"])
        XCTAssertEqual(res.positions.map(\.page), [4])

        StubURLProtocol.handler = { _ in StubURLProtocol.json([:], status: 500) }
        res = await sync.pull()
        XCTAssertFalse(res.ok)
        XCTAssertTrue(res.positions.isEmpty)
    }

    /// remove() clears the pending queue so a later flush sends nothing.
    func testRemoveClearsPending() async {
        var sawDelete = false
        StubURLProtocol.handler = { req in
            if req.httpMethod == "DELETE" { sawDelete = true }
            return StubURLProtocol.json([:])
        }
        sync.push(.init(folder: "A", page: 1, total: 10, ts: 1))
        let removed = await sync.remove()
        XCTAssertTrue(removed)
        XCTAssertTrue(sawDelete)
        sync.flush()
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/reading-positions"), 1)
    }

    // MARK: - ReadingProgressStore (local + boot merge)

    /// record() persists locally AND pushes remotely.
    func testRecordWritesLocalAndPushes() async {
        StubURLProtocol.handler = { _ in StubURLProtocol.json([:]) }
        let store = ReadingProgressStore()
        store.attach(sync)
        store.record(path: "A", page: 3, total: 10)
        XCTAssertEqual(store.entries["A"]?.page, 3)
        await waitPuts(1)
    }

    /// Review fix — recording the SAME position is a no-op: a fresh ts
    /// on an unchanged page would clobber a newer remote position from
    /// another device (reader close/inactive flush without a page move).
    func testRecordSamePositionIsNoOp() async {
        StubURLProtocol.handler = { _ in StubURLProtocol.json([:]) }
        let store = ReadingProgressStore()
        store.attach(sync)
        store.record(path: "A", page: 3, total: 10)
        let ts1 = store.entries["A"]?.ts
        try? await Task.sleep(nanoseconds: 20_000_000)
        // Close-flush without moving: no ts bump, no second PUT.
        store.record(path: "A", page: 3, total: 10)
        XCTAssertEqual(store.entries["A"]?.ts, ts1)
        await waitPuts(1)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/reading-positions"), 1)
    }

    /// attach() resets the outgoing sync — a queued PUT must not survive
    /// the transport swap and land under the next account's token.
    func testAttachResetsOutgoingSync() async {
        StubURLProtocol.handler = { _ in StubURLProtocol.json([:]) }
        let oldSync = ProgressSync(api: api)
        oldSync.sleep = { _ in }
        let store = ReadingProgressStore()
        store.attach(oldSync)
        store.record(path: "A", page: 1, total: 10)   // queues a PUT on oldSync
        // Swap transports before the 2s debounce can fire — same-actor
        // ordering makes this deterministic.
        let newSync = ProgressSync(api: api)
        newSync.sleep = { _ in }
        store.attach(newSync)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/reading-positions"), 0)
    }

    /// mergeRemote writes the position WITHOUT re-pushing (no echo loop).
    func testMergeRemoteDoesNotEcho() async {
        StubURLProtocol.handler = { _ in StubURLProtocol.json([:]) }
        let store = ReadingProgressStore()
        store.attach(sync)
        store.mergeRemote(path: "A", page: 7, total: 10, ts: 999)
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(store.entries["A"]?.page, 7)
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/reading-positions"), 0)
    }

    /// Boot merge: remote newer → adopt; pull-fail → local untouched.
    func testSyncAdoptsNewerRemote() async {
        StubURLProtocol.handler = { req in
            req.httpMethod == "GET"
                ? StubURLProtocol.json(["positions": [["folder": "A", "page": 8,
                                                       "total": 10, "ts": 9999]]])
                : StubURLProtocol.json([:])
        }
        let store = ReadingProgressStore()
        store.attach(sync)
        _ = store.entries // silence
        store.mergeRemote(path: "A", page: 1, total: 10, ts: 100)
        await store.syncWithServer()
        XCTAssertEqual(store.entries["A"]?.page, 8)
    }

    /// The server lists one position per folder. All of them count, each
    /// against this device's own for that folder: taking only the newest
    /// left volumes finished on another device unread here.
    func testSyncAdoptsEveryNewerPosition() async {
        StubURLProtocol.handler = { req in
            req.httpMethod == "GET"
                ? StubURLProtocol.json(["positions": [
                    ["folder": "S/vol3", "page": 2, "total": 10, "ts": 9000],
                    ["folder": "S/vol2", "page": 9, "total": 10, "ts": 8000],
                    ["folder": "S/vol1", "page": 9, "total": 10, "ts": 50],
                ]])
                : StubURLProtocol.json([:])
        }
        let store = ReadingProgressStore()
        store.attach(sync)
        store.mergeRemote(path: "S/vol1", page: 4, total: 10, ts: 100)
        await store.syncWithServer()
        XCTAssertEqual(store.entries["S/vol3"]?.page, 2)
        XCTAssertEqual(store.entries["S/vol2"]?.page, 9)
        XCTAssertEqual(store.entries["S/vol2"]?.ts, 8000)
        XCTAssertEqual(store.entries["S/vol1"]?.page, 4, "newer here")
        XCTAssertEqual(store.lastRead?.path, "S/vol3")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/reading-positions"), 1, "no echo")
    }

    /// One page short of the end can be a last spread read to the end — the
    /// wire does not say. Volumes left behind like that must not come back
    /// as three books in progress; the newest of the series, one this
    /// device already has, and a book of its own are adopted.
    func testSyncAddsNoOlderVolumeThatMayBeFinished() async {
        StubURLProtocol.handler = { req in
            req.httpMethod == "GET"
                ? StubURLProtocol.json(["positions": [
                    ["folder": "S/vol4", "page": 8, "total": 10, "ts": 9000],
                    ["folder": "S/vol3", "page": 8, "total": 10, "ts": 8000],
                    ["folder": "S/vol2", "page": 8, "total": 10, "ts": 7000],
                    ["folder": "S/vol1", "page": 7, "total": 10, "ts": 6000],
                    ["folder": "Book", "page": 8, "total": 10, "ts": 5000],
                ]])
                : StubURLProtocol.json([:])
        }
        let store = ReadingProgressStore()
        store.attach(sync)
        store.mergeRemote(path: "S/vol2", page: 4, total: 10, ts: 100)
        await store.syncWithServer()
        XCTAssertEqual(store.entries["S/vol4"]?.page, 8, "the newest of the series")
        XCTAssertNil(store.entries["S/vol3"])
        XCTAssertEqual(store.entries["S/vol2"]?.page, 8, "already on this device")
        XCTAssertEqual(store.entries["S/vol1"]?.page, 7, "two pages left: in progress")
        XCTAssertEqual(store.entries["Book"]?.page, 8, "nothing newer beside it")
    }

    /// Boot merge: local newer → pushed to server.
    func testSyncPushesNewerLocal() async {
        StubURLProtocol.handler = { req in
            req.httpMethod == "GET"
                ? StubURLProtocol.json(["positions": []])
                : StubURLProtocol.json([:])
        }
        let store = ReadingProgressStore()
        store.attach(sync)
        store.record(path: "A", page: 4, total: 10)
        await store.syncWithServer()
        await waitPuts(1)   // record()'s push already; sync's may dedup
    }

    /// Pull-fail on boot does nothing — local never clobbered, no push.
    func testSyncPullFailNoClobber() async {
        StubURLProtocol.handler = { _ in StubURLProtocol.json([:], status: 500) }
        let store = ReadingProgressStore()
        store.attach(sync)
        store.mergeRemote(path: "A", page: 2, total: 10, ts: 50)
        await store.syncWithServer()
        XCTAssertEqual(store.entries["A"]?.page, 2)
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/reading-positions"), 1)
    }

    /// lastRead = max ts across all folders.
    func testLastReadPicksNewest() {
        let store = ReadingProgressStore()
        store.mergeRemote(path: "A", page: 1, total: 10, ts: 100)
        store.mergeRemote(path: "B", page: 5, total: 10, ts: 300)
        store.mergeRemote(path: "C", page: 9, total: 10, ts: 200)
        XCTAssertEqual(store.lastRead?.path, "B")
    }

    /// progress(for:leaves:) — max (page+1)/total across leaf descendants.
    func testProgressRatioAcrossLeaves() {
        let store = ReadingProgressStore()
        store.mergeRemote(path: "W/ch1", page: 4, total: 10, ts: 1)
        store.mergeRemote(path: "W/ch2", page: 9, total: 10, ts: 2)
        let p = store.progress(for: "W", leaves: ["W/ch1", "W/ch2"])
        XCTAssertEqual(p, 1.0, accuracy: 0.001)
    }

    /// Cap 50 newest by ts — oldest evicted (web bookq_progress parity).
    func testCap50EvictsOldest() {
        let store = ReadingProgressStore()
        for i in 0..<60 {
            store.mergeRemote(path: "F\(i)", page: 0, total: 10, ts: i)
        }
        XCTAssertEqual(store.entries.count, 50)
        XCTAssertNil(store.entries["F0"])
        XCTAssertNotNil(store.entries["F59"])
    }

    // MARK: - Unsent positions

    /// The server lists `positions` and answers a PUT with 200, or with
    /// what `refusing` has for its folder.
    private func serve(_ positions: [[String: Any]] = [], refusing: [String: Int] = [:]) {
        let list = StubURLProtocol.json(["positions": positions])
        let ok = StubURLProtocol.json(["status": "ok"])
        let refusals = refusing.mapValues { StubURLProtocol.json([:], status: $0) }
        StubURLProtocol.reset()
        StubURLProtocol.handler = { req in
            if req.httpMethod == "GET" { return list }
            return refusals[Self.folder(of: req)] ?? ok
        }
    }

    nonisolated private static func folder(of req: URLRequest) -> String {
        URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems?.first?.value ?? ""
    }

    /// The PUTs since the last `serve` or `reset`, as "folder p<page> @<ts>".
    private var puts: [String] {
        StubURLProtocol.requests.filter { $0.request.httpMethod == "PUT" }.map { rec in
            let body = StubURLProtocol.decodedBody(rec)
            return "\(Self.folder(of: rec.request)) p\(body?["page"] as? Int ?? -1)"
                + " @\(body?["ts"] as? Int ?? -1)"
        }
    }

    /// Exactly these PUTs arrive, and none after them.
    private func expectPuts(_ expected: [String], _ message: String = "",
                            file: StaticString = #filePath, line: UInt = #line) async {
        _ = await eventually { puts.count >= expected.count }
        await settle()
        XCTAssertEqual(puts, expected, message, file: file, line: line)
    }

    /// Records `books` (folder, ts) with the network down; the retries then
    /// wait for a clock that stands still. Page 1 of 10 each.
    private func readOffline(_ books: [(folder: String, ts: Int)], in store: ReadingProgressStore,
                             file: StaticString = #filePath, line: UInt = #line) async {
        let clock = ManualClock()
        sync.sleep = { try? await clock.sleep($0) }
        StubURLProtocol.reset()
        StubURLProtocol.failWith = .notConnectedToInternet
        for book in books {
            store.nowMs = { book.ts }
            store.record(path: book.folder, page: 1, total: 10)
        }
        sync.flush()
        let failed = await eventually { clock.asked.contains(4) }
        XCTAssertTrue(failed, "the send never failed", file: file, line: line)
    }

    /// Three books read without a network: every one of them arrives, with
    /// the time it was read at, and none is sent twice.
    func testEveryUnsentPositionIsSent() async {
        let store = ReadingProgressStore()
        store.attach(sync)
        await readOffline([("A", 100), ("B", 200), ("C", 300)], in: store)
        serve()
        await store.syncWithServer()
        await expectPuts(["A p1 @100", "B p1 @200", "C p1 @300"])
        await store.syncWithServer()
        await expectPuts(["A p1 @100", "B p1 @200", "C p1 @300"], "all of them have arrived")
        XCTAssertEqual(store.entries.values.map(\.unsent), [false, false, false])
    }

    func testUnsentPositionsSurviveARestart() async {
        let before = ReadingProgressStore()
        before.attach(sync)
        await readOffline([("A", 100), ("B", 200)], in: before)

        serve()
        let store = ReadingProgressStore()
        let next = ProgressSync(api: api)
        defer { next.reset() }
        store.attach(next)
        await store.syncWithServer()
        await expectPuts(["A p1 @100", "B p1 @200"])
    }

    /// The answer to page 3 must not count for page 4, turned to while it
    /// was on its way.
    func testATurnDuringASendIsSentToo() async {
        for (n, status) in [200, 503].enumerated() {
            let folder = "Book\(n)"
            let gate = AsyncGate()
            let ok = StubURLProtocol.json(["status": "ok"])
            let second = StubURLProtocol.json([:], status: status)
            StubURLProtocol.reset()
            StubURLProtocol.asyncHandler = { _ in
                guard StubURLProtocol.requests.count == 1 else { return second }
                await gate.wait()
                return ok
            }
            let clock = ManualClock()
            let sync = ProgressSync(api: api)
            defer { sync.reset() }
            sync.sleep = { try? await clock.sleep($0) }
            let store = ReadingProgressStore()
            store.attach(sync)
            store.nowMs = { 100 }
            store.record(path: folder, page: 3, total: 10)
            sync.flush()
            await waitPuts(1)
            store.nowMs = { 200 }
            store.record(path: folder, page: 4, total: 10)
            gate.resume()
            await expectPuts(["\(folder) p3 @100", "\(folder) p4 @200"])
            XCTAssertEqual(store.entries[folder]?.unsent, status == 503)

            guard status == 503 else { continue }
            let reloaded = ReadingProgressStore()
            XCTAssertEqual(reloaded.entries[folder]?.page, 4)
            XCTAssertEqual(reloaded.entries[folder]?.unsent, true)
        }
    }

    /// The server turns down a time too far ahead of its own clock. The
    /// record stays, waits for the next sync, and holds nothing else up.
    func testAPositionFromTheFutureIsKeptAndRetried() async {
        let now = 1_000_000_000, ahead = now + 3_600_000
        serve(refusing: ["A": 400])
        let store = ReadingProgressStore()
        store.attach(sync)
        store.nowMs = { ahead }
        store.record(path: "A", page: 1, total: 10)
        store.nowMs = { now }
        store.record(path: "B", page: 1, total: 10)
        await expectPuts(["B p1 @\(now)", "A p1 @\(ahead)"], "once each")
        XCTAssertEqual(store.entries["A"]?.unsent, true)
        XCTAssertEqual(store.entries["B"]?.unsent, false)
        // Not with the next book either.
        store.record(path: "C", page: 1, total: 10)
        await expectPuts(["B p1 @\(now)", "A p1 @\(ahead)", "C p1 @\(now)"])

        serve()
        await store.syncWithServer()
        await expectPuts(["A p1 @\(ahead)"], "the same record, and only that one")
        XCTAssertEqual(store.entries["A"]?.unsent, false)

        // A page turned after the refusal does not wait for a sync.
        serve(refusing: ["D": 400])
        store.nowMs = { ahead }
        store.record(path: "D", page: 1, total: 10)
        await expectPuts(["D p1 @\(ahead)"])
        serve()
        store.nowMs = { now }
        store.record(path: "D", page: 2, total: 10)
        await expectPuts(["D p2 @\(now)"])
        XCTAssertEqual(store.entries["D"]?.unsent, false)

        for status in [404, 422] {
            let folder = "E\(status)"
            serve(refusing: [folder: status])
            store.record(path: folder, page: 1, total: 10)
            await expectPuts(["\(folder) p1 @\(now)"])
            XCTAssertEqual(store.entries[folder]?.unsent, true, "HTTP \(status)")
        }
    }

    /// 401/403 is about who sends: nothing more goes out until the next
    /// sign-in, and then everything does.
    func testUnauthorizedIsKeptUntilTheNextSignIn() async {
        for status in [401, 403] {
            let a = "A\(status)", b = "B\(status)"
            serve(refusing: [a: status, b: status])
            let sync = ProgressSync(api: api)
            defer { sync.reset() }
            sync.sleep = { _ in }
            let store = ReadingProgressStore()
            store.attach(sync)
            store.nowMs = { status * 10 }
            store.record(path: a, page: 1, total: 10)
            await expectPuts(["\(a) p1 @\(status * 10)"])
            store.nowMs = { status * 10 + 1 }
            store.record(path: b, page: 1, total: 10)
            await store.syncWithServer()
            await expectPuts(["\(a) p1 @\(status * 10)"], "HTTP \(status)")
            XCTAssertEqual(store.entries[a]?.unsent, true)
            XCTAssertEqual(store.entries[b]?.unsent, true)

            serve()
            let next = ProgressSync(api: api)
            defer { next.reset() }
            store.attach(next)
            await store.syncWithServer()
            await expectPuts(["\(a) p1 @\(status * 10)", "\(b) p1 @\(status * 10 + 1)"])
        }
    }

    /// The access token has run out. No answer to the renewal is a bad line
    /// like any other: the position goes out once the line is back, without
    /// another sign-in. Refused, the renewal ends the sign-in, and then
    /// nothing more is sent.
    func testOnlyARefusedRenewalStopsTheSending() async throws {
        let auth = AuthManager(session: StubURLProtocol.session())
        defer { auth.logout() }
        let base = try XCTUnwrap(URL(string: "http://unit.test"))
        auth.baseURLProvider = { base }
        let ok = StubURLProtocol.json(["status": "ok"])
        let list = StubURLProtocol.json(["positions": [Any]()])
        let expired = StubURLProtocol.json([:], status: 401)
        /// Only the token "new" is good; the renewal is answered with `renewal`,
        /// nil: not at all.
        func serve(renewal: StubURLProtocol.Response?) {
            StubURLProtocol.reset()
            StubURLProtocol.isUnanswered = {
                renewal == nil && $0.url?.path == "/api/v1/auth/token"
            }
            StubURLProtocol.handler = { req in
                if req.url?.path == "/api/v1/auth/token" { return renewal ?? expired }
                guard req.value(forHTTPHeaderField: "Authorization") == "Bearer new" else {
                    return expired
                }
                return req.httpMethod == "GET" ? list : ok
            }
        }
        let renewed = StubURLProtocol.json(["access_token": "new", "token_type": "Bearer",
                                            "expires_in": 3600, "refresh_token": "r2"])
        let failures: [(String, StubURLProtocol.Response?)] = [
            ("no answer", nil), ("503", StubURLProtocol.json([:], status: 503)),
        ]
        for (n, (name, failure)) in failures.enumerated() {
            let folder = "Book\(n)"
            auth.testSeed(TokenPair(.init(access_token: "old", token_type: "Bearer",
                                          expires_in: 3600, refresh_token: "r1")))
            let api = BookqAPI(baseURL: base, session: StubURLProtocol.session(),
                               tokenProvider: { [box = auth.tokenBox] in box.token },
                               tokenRefresher: { await auth.refreshAccessToken() },
                               lease: auth.credentialScope.current)
            let clock = ManualClock()
            let sync = ProgressSync(api: api)
            defer { sync.reset() }
            sync.sleep = { try? await clock.sleep($0) }
            let store = ReadingProgressStore(scopeProvider: { "h|\(folder)" })
            store.attach(sync)

            serve(renewal: failure)
            store.nowMs = { 100 }
            store.record(path: folder, page: 1, total: 10)
            sync.flush()
            let isWaiting = await eventually { clock.asked.contains(4) }
            XCTAssertTrue(isWaiting, "\(name): not tried again")
            XCTAssertEqual(store.entries[folder]?.unsent, true, name)

            serve(renewal: renewed)
            clock.advance(by: 4)
            let isSent = await eventually { store.entries[folder]?.unsent == false }
            XCTAssertTrue(isSent, "\(name): never sent")
            XCTAssertEqual(puts, ["\(folder) p1 @100", "\(folder) p1 @100"],
                           "\(name): with the old token, then with the new one")

            // The token runs out again, and this renewal is refused.
            auth.tokenBox.token = "old"
            serve(renewal: expired)
            store.nowMs = { 200 }
            store.record(path: folder, page: 2, total: 10)
            sync.flush()
            let isOver = await eventually { auth.token == nil }
            XCTAssertTrue(isOver, "\(name): still signed in")
            await expectPuts(["\(folder) p2 @200"], name)
            clock.advance(by: 3600)
            sync.sendAll()
            await expectPuts(["\(folder) p2 @200"], "\(name): nobody is signed in")
            XCTAssertEqual(store.entries[folder]?.unsent, true, name)
        }
    }

    /// 403 is the server's word on the account, whatever the token is worth.
    func testAnAccountTurnedDownIsNotTriedAgain() async throws {
        serve(refusing: ["A": 403])
        let api = BookqAPI(baseURL: try XCTUnwrap(URL(string: "http://unit.test")),
                           session: StubURLProtocol.session(), tokenProvider: { "good" })
        XCTAssertTrue(api.isSignedIn)
        let sync = ProgressSync(api: api)
        defer { sync.reset() }
        sync.sleep = { _ in }
        let store = ReadingProgressStore()
        store.attach(sync)
        store.nowMs = { 100 }
        store.record(path: "A", page: 1, total: 10)
        await expectPuts(["A p1 @100"])
        XCTAssertEqual(store.entries["A"]?.unsent, true)
    }

    func testAnotherAccountNeverSendsThem() async {
        var account = "alice@example.com"
        let store = ReadingProgressStore(scopeProvider: { "h|\(account)" })
        store.attach(sync)
        await readOffline([("A", 100)], in: store)

        serve()
        account = "bob@example.com"
        // Before anyone has told the store.
        sync.flush()
        await expectPuts([])
        await store.syncWithServer()
        await expectPuts([])
        XCTAssertNil(store.entries["A"])

        account = "alice@example.com"
        store.scopeChanged()
        await store.syncWithServer()
        await expectPuts(["A p1 @100"])
    }

    /// A save that comes after the account has changed belongs to the
    /// account it was read in.
    func testALateSaveStaysWithItsAccount() {
        var account = "alice@example.com"
        let store = ReadingProgressStore(scopeProvider: { "h|\(account)" })
        store.record(path: "A", page: 1, total: 10)
        account = "bob@example.com"
        store.record(path: "A", page: 2, total: 10)
        store.scopeChanged()
        XCTAssertNil(store.entries["A"], "not bob's")
        account = "alice@example.com"
        store.scopeChanged()
        XCTAssertEqual(store.entries["A"]?.page, 2)
    }

    /// The newest time wins everywhere, so the page just read must bear a
    /// later one than the last — unless that one is so far ahead that the
    /// server would refuse what follows it.
    func testTimeNeverGoesBack() {
        let store = ReadingProgressStore()
        store.nowMs = { 1000 }
        store.record(path: "A", page: 1, total: 10)
        store.nowMs = { 900 }
        store.record(path: "A", page: 2, total: 10)
        XCTAssertEqual(store.entries["A"]?.ts, 1001)

        store.mergeRemote(path: "B", page: 1, total: 10, ts: 5000)
        store.nowMs = { 4000 }
        store.record(path: "B", page: 2, total: 10)
        XCTAssertEqual(store.entries["B"]?.ts, 5001)

        store.mergeRemote(path: "C", page: 1, total: 10, ts: 304_000)
        store.record(path: "C", page: 2, total: 10)
        XCTAssertEqual(store.entries["C"]?.ts, 4000)
    }

    /// Entries of the build before this one do not say what the server has.
    /// They are read as they are, and only what it lacks is sent.
    func testEntriesWithoutTheMarkAreSentOnce() async throws {
        let scope = "h|dave@example.com"
        let json = "{\"version\":2,\"entries\":{"
            + "\"\(ServerPath.key("A"))\":{\"page\":1,\"total\":10,\"ts\":100},"
            + "\"\(ServerPath.key("B"))\":{\"page\":2,\"total\":20,\"ts\":300,"
            + "\"title\":\"Bの題\",\"lastVisible\":3},"
            + "\"\(ServerPath.key("C"))\":{\"page\":3,\"total\":30,\"ts\":50}}}"
        UserDefaults.standard.set(Data(json.utf8), forKey: ReadingProgressStore.storageKey(scope: scope))
        let store = ReadingProgressStore(scopeProvider: { scope })
        store.attach(sync)
        XCTAssertEqual(store.entries.count, 3)
        XCTAssertEqual(store.entries["A"], .init(page: 1, total: 10, ts: 100, title: nil))
        XCTAssertEqual(store.entries["B"],
                       .init(page: 2, total: 20, ts: 300, title: "Bの題", lastVisible: 3))
        XCTAssertEqual(store.entries["C"], .init(page: 3, total: 30, ts: 50, title: nil))

        serve([["folder": "A", "page": 1, "total": 10, "ts": 100],
               ["folder": "B", "page": 0, "total": 20, "ts": 200]])
        await store.syncWithServer()
        await expectPuts(["C p3 @50", "B p2 @300"])
        await store.syncWithServer()
        await expectPuts(["C p3 @50", "B p2 @300"], "once")
        XCTAssertEqual(store.entries["B"]?.title, "Bの題")
        XCTAssertEqual(store.entries["B"]?.lastVisible, 3)
    }

    /// Past the cap an unsent position is the only copy there is.
    func testUnsentPositionsAreNotEvicted() async {
        let store = ReadingProgressStore()
        store.attach(sync)
        let books = (1...60).map { (folder: "F\($0)", ts: $0) }
        await readOffline(books, in: store)
        XCTAssertEqual(store.entries.count, 60)
        XCTAssertEqual(ReadingProgressStore().entries.count, 60, "saved, too")

        serve()
        await store.syncWithServer()
        await expectPuts(books.map { "\($0.folder) p1 @\($0.ts)" })
        XCTAssertEqual(ServerPathSet(store.entries.keys),
                       ServerPathSet(books.suffix(50).map(\.folder)))
    }

    // MARK: - Account scoping (#375 / #265)

    /// Different account scopes never see each other's entries, even for
    /// the same folder path — the pre-#265 fixed key leaked across users.
    func testScopesAreIsolated() {
        var account = "alice@example.com"
        let store = ReadingProgressStore(scopeProvider: { "h|\(account)" })
        store.mergeRemote(path: "A", page: 3, total: 10, ts: 1)

        account = "bob@example.com"
        store.scopeChanged()
        XCTAssertTrue(store.entries.isEmpty)

        store.mergeRemote(path: "A", page: 9, total: 10, ts: 2)
        account = "alice@example.com"
        store.scopeChanged()
        XCTAssertEqual(store.entries["A"]?.page, 3)   // alice's, not bob's
    }

    /// Legacy `bookq_progress_v1` migrates once into a concrete account
    /// scope, then the old key is gone.
    func testLegacyKeyMigratesToAccountScope() throws {
        let legacy: [String: ReadingProgressStore.Entry] = [
            "W": .init(page: 4, total: 10, ts: 7, title: nil)]
        let data = try JSONEncoder().encode(legacy)
        UserDefaults.standard.set(data, forKey: "bookq_progress_v1")

        let store = ReadingProgressStore(
            scopeProvider: { "h|carol@example.com" })
        XCTAssertEqual(store.entries["W"]?.page, 4)
        XCTAssertNil(UserDefaults.standard.data(forKey: "bookq_progress_v1"))
    }

    /// The anonymous scope must not claim the legacy key — a signed-out
    /// session would strand a signed-in user's progress (OfflineStore
    /// parity).
    func testAnonScopeDoesNotClaimLegacy() throws {
        let legacy: [String: ReadingProgressStore.Entry] = [
            "W": .init(page: 4, total: 10, ts: 7, title: nil)]
        let data = try JSONEncoder().encode(legacy)
        UserDefaults.standard.set(data, forKey: "bookq_progress_v1")

        _ = ReadingProgressStore(scopeProvider: { "h|anon" })
        XCTAssertNotNil(UserDefaults.standard.data(forKey: "bookq_progress_v1"))
    }
}
