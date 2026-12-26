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

    /// A server-origin scope cannot attribute the pre-scope key: it may
    /// have been written for another port or scheme on the same host. The
    /// app opts out of adopting it rather than letting an unprovable
    /// position become launch-resume state.
    func testOriginScopeDoesNotClaimUnscopedLegacy() throws {
        let legacy: [String: ReadingProgressStore.Entry] = [
            "W": .init(page: 4, total: 10, ts: 7, title: nil)]
        let data = try JSONEncoder().encode(legacy)
        UserDefaults.standard.set(data, forKey: "bookq_progress_v1")

        let store = ReadingProgressStore(
            scopeProvider: { "https://h.example:443|carol@example.com" },
            adoptsUnscopedLegacy: false)
        XCTAssertTrue(store.entries.isEmpty)
        XCTAssertNotNil(UserDefaults.standard.data(forKey: "bookq_progress_v1"))
    }

    /// Host-only v2 keys are quarantined too. They remain on disk for a
    /// future deliberate migration, but a position whose port/scheme is
    /// unknown must not appear in the origin scope (and therefore never
    /// become launch-resume input).
    func testOriginScopeDoesNotReadHostOnlyLegacyKey() {
        let legacy = ReadingProgressStore(scopeProvider: { "h.example|carol@example.com" })
        legacy.record(path: "W", page: 4, total: 10)
        let legacyKey = ReadingProgressStore.storageKey(scope: "h.example|carol@example.com")
        XCTAssertNotNil(UserDefaults.standard.data(forKey: legacyKey))

        let store = ReadingProgressStore(
            scopeProvider: { "https://h.example:443|carol@example.com" },
            adoptsUnscopedLegacy: false)
        XCTAssertTrue(store.entries.isEmpty)
        XCTAssertNotNil(UserDefaults.standard.data(forKey: legacyKey),
                        "not reading the ambiguous key must not delete it")
    }
}
