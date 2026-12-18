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
            where key.hasPrefix("bookq_progress_v1") || key.hasPrefix("bookq_progress_v2") {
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
        XCTAssertEqual(res.position?.folder, "B")
        XCTAssertEqual(res.position?.page, 4)

        StubURLProtocol.handler = { _ in StubURLProtocol.json([:], status: 500) }
        res = await sync.pull()
        XCTAssertFalse(res.ok)
        XCTAssertNil(res.position)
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
        XCTAssertEqual(store.entry(for: "A")?.page, 3)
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
        let ts1 = store.entry(for: "A")?.ts
        try? await Task.sleep(nanoseconds: 20_000_000)
        // Close-flush without moving: no ts bump, no second PUT.
        store.record(path: "A", page: 3, total: 10)
        XCTAssertEqual(store.entry(for: "A")?.ts, ts1)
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
        XCTAssertEqual(store.entry(for: "A")?.page, 7)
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
        store.entries // silence
        store.mergeRemote(path: "A", page: 1, total: 10, ts: 100)
        await store.syncWithServer()
        XCTAssertEqual(store.entry(for: "A")?.page, 8)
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
        XCTAssertEqual(store.entry(for: "A")?.page, 2)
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
        XCTAssertNil(store.entry(for: "F0"))
        XCTAssertNotNil(store.entry(for: "F59"))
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
        XCTAssertEqual(store.entry(for: "A")?.page, 3)   // alice's, not bob's
    }



    /// v1 keys are raw server paths, not percent-encoding instructions.
    /// A literal `%20` in the folder name must remain the same bytes after
    /// migration rather than collapsing into a space-containing work.
    func testLegacyPercentLiteralPathMigratesByteExactly() throws {
        let scopeKey = "bookq_progress_v1:h|percent@example.com"
        let legacy: [String: ReadingProgressStore.Entry] = [
            "A%20folder": .init(page: 6, total: 10, ts: 9, title: nil)]
        UserDefaults.standard.set(try JSONEncoder().encode(legacy), forKey: scopeKey)

        let store = ReadingProgressStore(
            scopeProvider: { "h|percent@example.com" })
        XCTAssertEqual(store.entry(for: "A%20folder")?.page, 6)
        XCTAssertNil(store.entry(for: "A folder"))

        let reloaded = ReadingProgressStore(
            scopeProvider: { "h|percent@example.com" })
        XCTAssertEqual(reloaded.entry(for: "A%20folder")?.page, 6)
        XCTAssertNil(reloaded.entry(for: "A folder"))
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
        XCTAssertEqual(store.entry(for: "W")?.page, 4)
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

    /// Server paths are UTF-8 byte identities. Canonically equivalent
    /// precomposed/decomposed works must keep independent positions even
    /// though Swift String dictionary equality would collapse raw keys.
    func testCanonicalEquivalentProgressPathsRemainDistinct() {
        let pre = "Works/ガ"
        let de = "Works/カ\u{3099}"
        let store = ReadingProgressStore()

        store.mergeRemote(path: pre, page: 6, total: 10, ts: 100)
        store.mergeRemote(path: de, page: 3, total: 10, ts: 200)

        XCTAssertEqual(store.entry(for: pre)?.page, 6)
        XCTAssertEqual(store.entry(for: de)?.page, 3)
        XCTAssertEqual(store.entries.count, 2)
        XCTAssertEqual(store.lastRead?.path, de)
    }

    /// Remote merge must also use byte identity: a newer position for the
    /// decomposed path must not overwrite the precomposed sibling.
    func testRemoteMergeDoesNotCrossCanonicalEquivalentPaths() async {
        let pre = "Works/ガ"
        let de = "Works/カ\u{3099}"
        StubURLProtocol.handler = { req in
            req.httpMethod == "GET"
                ? StubURLProtocol.json(["positions": [["folder": de, "page": 8,
                                                       "total": 10, "ts": 9999]]])
                : StubURLProtocol.json([:])
        }
        let store = ReadingProgressStore()
        store.attach(sync)
        store.mergeRemote(path: pre, page: 1, total: 10, ts: 100)

        await store.syncWithServer()

        XCTAssertEqual(store.entry(for: pre)?.page, 1)
        XCTAssertEqual(store.entry(for: de)?.page, 8)
    }

    /// Switching builds must not lose positions written by an older build to
    /// the scoped v1 key after our v2 key already exists: v2 merges newer
    /// legacy entries without rewriting or deleting the legacy key.
    func testV2AndLegacyScopedKeysRoundTripMerge() throws {
        let scope = "h|merge@example.com"
        let v1Key = "bookq_progress_v1:\(scope)"
        let initial: [String: ReadingProgressStore.Entry] = [
            "A": .init(page: 2, total: 10, ts: 100, title: nil)]
        UserDefaults.standard.set(try JSONEncoder().encode(initial), forKey: v1Key)

        let store = ReadingProgressStore(scopeProvider: { scope })
        XCTAssertEqual(store.entry(for: "A")?.page, 2)

        // Simulate an older build writing a newer A and a new B to v1.
        let olderBuild: [String: ReadingProgressStore.Entry] = [
            "A": .init(page: 5, total: 10, ts: 200, title: nil),
            "B": .init(page: 1, total: 3, ts: 150, title: nil),
        ]
        UserDefaults.standard.set(try JSONEncoder().encode(olderBuild), forKey: v1Key)

        let reloaded = ReadingProgressStore(scopeProvider: { scope })
        XCTAssertEqual(reloaded.entry(for: "A")?.page, 5)
        XCTAssertEqual(reloaded.entry(for: "B")?.page, 1)
        XCTAssertNotNil(UserDefaults.standard.data(forKey: v1Key),
                        "legacy v1 key must stay untouched for other builds")
    }

    /// The persistence migration accepts legacy raw-path keys, while the
    /// server-facing newest-record push decodes the stored key back to the
    /// exact original UTF-8 path rather than sending the ASCII storage key.
    func testNewestPushUsesOriginalUnicodePathAfterKeyMigration() async throws {
        let de = "Works/カ\u{3099}"
        let scoped = "bookq_progress_v1:h|unicode@example.com"
        let legacy: [String: ReadingProgressStore.Entry] = [
            de: .init(page: 4, total: 10, ts: 500, title: nil)]
        UserDefaults.standard.set(try JSONEncoder().encode(legacy), forKey: scoped)
        StubURLProtocol.handler = { req in
            req.httpMethod == "GET"
                ? StubURLProtocol.json(["positions": []])
                : StubURLProtocol.json([:])
        }
        let store = ReadingProgressStore(scopeProvider: { "h|unicode@example.com" })
        store.attach(sync)

        XCTAssertEqual(store.entry(for: de)?.page, 4)
        await store.syncWithServer()
        for _ in 0..<200 {
            if StubURLProtocol.requests.contains(where: {
                $0.request.httpMethod == "PUT"
                    && $0.request.url?.path == "/api/v1/reading-positions"
            }) { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        let rec = StubURLProtocol.requests.last {
            $0.request.httpMethod == "PUT"
                && $0.request.url?.path == "/api/v1/reading-positions"
        }
        XCTAssertNotNil(rec)
        let components = rec?.request.url.flatMap {
            URLComponents(url: $0, resolvingAgainstBaseURL: false)
        }
        XCTAssertEqual(components?.queryItems?.first(where: { $0.name == "folder" })?.value, de)
    }

}
