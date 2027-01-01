import Combine
import XCTest
@testable import Bookq

/// VisibilityStore state-machine and path-matching tests — mirrors
/// browse/visibility.js semantics (hiddenMatch / isVisible / guardPath /
/// blockedState / fail-closed / presentation gating).
@MainActor
final class VisibilityStoreTests: XCTestCase {
    private var dir: URL!
    private var store: VisibilityStore!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        store = VisibilityStore(apiProvider: { nil }, cacheDir: dir)
    }

    override func tearDown() async throws {
        StubURLProtocol.reset()
        try? FileManager.default.removeItem(at: dir)
    }

    /// Test hook — apply a server-style snapshot.
    private func apply(owner: String = "o1", rev: Int = 1, roots: [String]) {
        store.testApply(owner: owner, revision: rev, roots: roots)
    }

    // MARK: fail-closed (no snapshot → nothing visible, grid blocked)

    func testNoSnapshotBlocksGrid() {
        XCTAssertEqual(store.blockedState, .loading)  // idle → 読込中…
        XCTAssertFalse(store.isVisible("work"))
        XCTAssertEqual(store.guardPath("work"), .pending)
    }

    func testSnapshotUnblocksAndFilters() {
        apply(roots: ["secret"])
        XCTAssertEqual(store.blockedState, .none)
        XCTAssertTrue(store.isVisible("work"))
        XCTAssertFalse(store.isVisible("secret"))
        XCTAssertFalse(store.isVisible("secret/ch1"))
        XCTAssertEqual(store.guardPath("secret"), .hidden)
        XCTAssertEqual(store.guardPath("work"), .allow)
    }

    // MARK: hiddenMatch — covering longest / ancestor shortest, NFC+case

    func testHiddenMatchSelfDescendant() {
        apply(roots: ["A", "A/B"])
        let m1 = store.hiddenMatch("A")
        XCTAssertEqual(m1?.kind, .self_)
        let m2 = store.hiddenMatch("A/B/c")
        XCTAssertEqual(m2?.kind, .descendant)
        XCTAssertEqual(m2?.key, "A/B")        // longest covering key wins
    }

    func testHiddenMatchAncestor() {
        apply(roots: ["wrap/inner/work"])
        let m = store.hiddenMatch("wrap")
        XCTAssertEqual(m?.kind, .ancestor)
        XCTAssertEqual(m?.key, "wrap/inner/work")
        // ancestor match also not visible in normal mode
        XCTAssertFalse(store.isVisible("wrap"))
        // but isHidden (deny) does NOT cover ancestors
        XCTAssertFalse(store.isHidden("wrap"))
    }

    func testHiddenMatchCaseAndNFC() {
        apply(roots: ["Hide_Me", "é"])       // "é" NFC
        XCTAssertTrue(store.isHidden("hide_me"))
        XCTAssertTrue(store.isHidden("HIDE_ME/x"))
        // NFD form matches NFC key
        XCTAssertTrue(store.isHidden("e\u{301}"))
    }

    func testDotDotEscapesLibraryRoot() {
        apply(roots: ["a"])
        XCTAssertFalse(store.isHidden("../a"))
        XCTAssertNil(store.hiddenMatch("../a"))
    }

    // MARK: showAll

    func testShowAllRevealsEverything() {
        apply(roots: ["secret"])
        store.showAll = true
        XCTAssertTrue(store.isVisible("secret"))
        XCTAssertEqual(store.guardPath("secret"), .allow)
        // isHidden predicate still reports state (badges use it)
        XCTAssertTrue(store.isHidden("secret"))
    }

    // MARK: presentation — showAll only, editable rules

    func testPresentationHiddenInNormalMode() {
        apply(roots: ["secret"])
        XCTAssertNil(store.presentation("secret"))   // normal mode → null
    }

    func testPresentationShowAll() {
        apply(roots: ["A/B"])
        store.showAll = true
        let p1 = store.presentation("A/B", editable: true)
        XCTAssertEqual(p1?.badge, "非表示")
        XCTAssertTrue(p1?.dimmed == true)
        XCTAssertTrue(p1?.toggle == true)
        let p2 = store.presentation("A/B/c", editable: true)
        XCTAssertEqual(p2?.badge, "上位フォルダが非表示",
                       "a search hit or a drilled level shows no folder above that says so")
        XCTAssertTrue(p2?.dimmed == true)
        let p3 = store.presentation("A", editable: true)
        XCTAssertEqual(p3?.badge, "配下に非表示")
        XCTAssertFalse(p3?.toggle ?? true)    // ancestors never editable
    }

    // MARK: snapshot adoption — monotonic revision, owner switch reset

    func testDownrevRejected() {
        apply(rev: 5, roots: ["a"])
        store.testApply(owner: "o1", revision: 3, roots: ["b"])
        XCTAssertTrue(store.isHidden("a"))
        XCTAssertFalse(store.isHidden("b"))
        store.testApply(owner: "o1", revision: 3, roots: ["b"], allowDownrev: true)
        XCTAssertTrue(store.isHidden("b"))
        XCTAssertFalse(store.isHidden("a"))
    }

    func testOwnerSwitchResetsMode() {
        apply(owner: "o1", roots: ["a"])
        store.showAll = true
        store.testApply(owner: "o2", revision: 0, roots: [])
        XCTAssertFalse(store.showAll)
        XCTAssertTrue(store.isVisible("a"))
    }

    // MARK: account switch (review fix — no cross-account leakage)

    /// accountChanged() drops the previous owner's entire snapshot —
    /// hidden roots, revision, showAll — and returns to fail-closed
    /// loading until the new account's first refresh.
    func testAccountChangedClearsPriorOwner() {
        apply(owner: "o1", rev: 3, roots: ["secret", "work/b"])
        store.showAll = true
        store.accountChanged()
        XCTAssertFalse(store.showAll)
        XCTAssertTrue(store.readOnly == false)
        XCTAssertEqual(store.status, .loading)
        // Old hidden roots must not hide (or expose) anything in the
        // pending state — guardPath reports pending, not hidden/allow.
        XCTAssertEqual(store.guardPath("secret"), .pending)
        XCTAssertFalse(store.isVisible("work"))
    }

    /// The boot probe and a login announce the account by the app's own
    /// "host|email" scope; the snapshot's `owner` is an opaque id only the
    /// server can compute (an HMAC of the address). The same account keeps
    /// its hidden folders — dropped, they showed on the shelf, in Downloads
    /// and in the search once the link was gone before the next GET — and
    /// another account starts from nothing.
    func testAccountChangedKeepsTheSameAccountsSnapshot() {
        var scope = "x.example|a@x.example"
        let store = VisibilityStore(apiProvider: { nil }, scopeProvider: { scope }, cacheDir: dir)
        store.testApply(owner: "u-5f2c9e", revision: 3, roots: ["secret"])
        store.accountChanged(to: scope)
        XCTAssertTrue(store.hasSnapshot)
        XCTAssertEqual(store.guardPath("secret"), .hidden)
        XCTAssertFalse(store.failOpen(isOnline: false), "still known without a link")

        scope = "x.example|b@x.example"
        store.accountChanged(to: scope)
        XCTAssertFalse(store.hasSnapshot)
        XCTAssertEqual(store.guardPath("secret"), .pending)
    }

    /// Signing in starts with the hidden works hidden, also for the account
    /// whose list of them is kept.
    func testSigningInAgainEndsShowAll() {
        let mine = "x.example|a@x.example"
        let store = VisibilityStore(apiProvider: { nil }, scopeProvider: { mine }, cacheDir: dir)
        store.testApply(owner: "u-5f2c9e", revision: 3, roots: ["secret"])
        store.showAll = true
        store.accountChanged(to: mine)      // the boot probe
        XCTAssertTrue(store.showAll)
        store.signedIn(to: mine)
        XCTAssertFalse(store.showAll)
        XCTAssertTrue(store.isHidden("secret"), "the list is kept")
    }

    /// The same across a launch: the saved snapshot comes back for the
    /// account it was saved for, and only for that one.
    func testSavedSnapshotBelongsToTheAccountItWasSavedFor() {
        let mine = "x.example|a@x.example"
        VisibilityStore(apiProvider: { nil }, scopeProvider: { mine }, cacheDir: dir)
            .testApply(owner: "u-5f2c9e", revision: 3, roots: ["secret"])

        let relaunched = VisibilityStore(apiProvider: { nil }, scopeProvider: { mine }, cacheDir: dir)
        relaunched.accountChanged(to: mine)      // the boot probe answered
        XCTAssertTrue(relaunched.isHidden("secret"))
        XCTAssertTrue(relaunched.hasSnapshot)

        let other = VisibilityStore(apiProvider: { nil },
                                    scopeProvider: { "y.example|a@x.example" }, cacheDir: dir)
        XCTAssertFalse(other.hasSnapshot, "another server's list")
    }

    // MARK: cached restore

    func testCacheRestoreMarksReadonly() {
        store.testApply(owner: "o1", revision: 2, roots: ["x"])   // writes cache
        let s2 = VisibilityStore(apiProvider: { nil }, cacheDir: dir)
        XCTAssertEqual(s2.status, .readonly)
        XCTAssertTrue(s2.readOnly)
        XCTAssertTrue(s2.isHidden("x"))
        XCTAssertTrue(s2.hasSnapshot)
    }

    // MARK: refresh — one GET in flight, one more pass after a change

    nonisolated private static let visibilityPath = "/api/v1/folder-visibility"

    /// GETs of the snapshot sent so far (PUTs excluded).
    nonisolated private static func gets() -> Int {
        StubURLProtocol.requests.filter {
            $0.request.url?.path == visibilityPath && $0.request.httpMethod != "PUT"
        }.count
    }

    nonisolated private static func snapshot(_ owner: String = "o1", rev: Int,
                                             _ roots: [String]) -> StubURLProtocol.Response {
        StubURLProtocol.json(["owner": owner, "revision": rev, "hiddenRoots": roots])
    }

    private func liveStore() -> VisibilityStore {
        let api = StubURLProtocol.api()
        return VisibilityStore(apiProvider: { api }, cacheDir: dir)
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<300 where !condition() {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// The poll, the online recovery and a pending navigation ask at
    /// once: they share one GET.
    func testConcurrentRefreshesShareOneGET() async {
        StubURLProtocol.reset()
        let flight = InFlight()
        StubURLProtocol.asyncHandler = { _ in
            flight.enter()
            defer { flight.leave() }
            try? await Task.sleep(nanoseconds: 150_000_000)
            return Self.snapshot(rev: 1, ["a"])
        }
        let s = liveStore()
        async let a: Void = s.refresh()
        async let b: Void = s.refresh()
        async let c: Void = s.refresh()
        _ = await (a, b, c)
        XCTAssertEqual(Self.gets(), 1)
        XCTAssertEqual(flight.peak, 1)
        XCTAssertEqual(s.status, .ready)
        XCTAssertTrue(s.isHidden("a"))
    }

    /// Changes made while a GET is out (two retries here) get exactly
    /// one more GET, sent after the first is back — never a second GET
    /// beside it whose answer could land first.
    func testChangesDuringFlightQueueOneMorePassAfterIt() async {
        StubURLProtocol.reset()
        let flight = InFlight()
        StubURLProtocol.asyncHandler = { _ in
            flight.enter()
            defer { flight.leave() }
            if Self.gets() == 1 { try? await Task.sleep(nanoseconds: 500_000_000) }
            return Self.snapshot(rev: 1, [])
        }
        let s = liveStore()
        let first = Task { await s.refresh() }
        await waitUntil { Self.gets() == 1 }
        s.retry()
        s.retry()
        await first.value
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(Self.gets(), 2, "one more GET for both changes")
        XCTAssertEqual(flight.peak, 1, "the queued GET waits for the one in flight")
    }

    /// A GET sent before a save and back after it carries the pre-save
    /// set. It must not bring the folder just hidden back (it used to,
    /// until the convergence GET 400 ms later): it is dropped and the
    /// head read once more.
    func testSaveDuringFlightNeverShowsThePreSaveSet() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.asyncHandler = { req in
            if req.httpMethod == "PUT" { return Self.snapshot(rev: 2, ["A"]) }
            if Self.gets() == 1 {
                try? await Task.sleep(nanoseconds: 400_000_000)
                return Self.snapshot(rev: 1, [])
            }
            return Self.snapshot(rev: 2, ["A"])
        }
        let s = liveStore()
        let seen = Recorder()
        let sub = s.$hiddenRoots.sink { seen.values.append($0) }
        defer { sub.cancel() }
        let first = Task { await s.refresh() }
        await waitUntil { Self.gets() == 1 }
        try await s.setHidden("A", hidden: true)
        XCTAssertTrue(s.isHidden("A"))
        let afterSave = seen.values.count
        await first.value
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(s.isHidden("A"))
        XCTAssertFalse(seen.values[afterSave...].contains { !$0.contains("A") },
                       "the hidden folder never came back: \(seen.values)")
        XCTAssertEqual(Self.gets(), 2, "the pre-save answer is read again")
        XCTAssertEqual(s.revision, 2)
    }

    nonisolated private static func puts() -> [StubURLProtocol.Rec] {
        StubURLProtocol.requests.filter { $0.request.httpMethod == "PUT" }
    }

    /// Changes confirmed while one is being sent wait for it and go out one
    /// by one, in the order they were confirmed.
    func testChangesDuringASaveAreSentInOrder() async throws {
        StubURLProtocol.reset()
        let flight = InFlight()
        let first = AsyncGate()
        StubURLProtocol.asyncHandler = { _ in
            flight.enter()
            defer { flight.leave() }
            let n = Self.puts().count
            if n == 1 { await first.wait() }
            try? await Task.sleep(nanoseconds: 50_000_000)
            return Self.snapshot(rev: n, [["A"], [], ["B"]][n - 1])
        }
        let s = liveStore()
        let changes = [s.change("A", hidden: true), s.change("A", hidden: false),
                       s.change("B", hidden: true)]
        await waitUntil { Self.puts().count == 1 }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(Self.puts().count, 1, "the others wait for the first answer")
        XCTAssertTrue(s.saving)
        first.resume()
        for change in changes { try await change.value }
        let sent = Self.puts().map { put -> String in
            let body = StubURLProtocol.decodedBody(put)
            return "\(body?["root"] ?? "-") \(body?["hidden"] ?? "-")"
        }
        XCTAssertEqual(sent, ["A 1", "A 0", "B 1"])
        XCTAssertEqual(flight.peak, 1)
        XCTAssertEqual(s.hiddenRoots, ["B"])
        XCTAssertFalse(s.saving)
    }

    /// Changes of an account that has left are not made under the next one,
    /// and the answer to one already sent is not taken over.
    func testChangesDoNotFollowToAnotherAccount() async throws {
        StubURLProtocol.reset()
        let first = AsyncGate()
        StubURLProtocol.asyncHandler = { _ in
            if Self.puts().count == 1 { await first.wait() }
            return Self.snapshot("o1", rev: 5, ["A"])
        }
        let s = liveStore()
        let changes = [s.change("A", hidden: true), s.change("B", hidden: true)]
        await waitUntil { Self.puts().count == 1 }
        s.accountChanged()
        XCTAssertFalse(s.saving)
        first.resume()
        for change in changes {
            do {
                try await change.value
                XCTFail("the change was taken as made")
            } catch {
                XCTAssertTrue(error is CancellationError, "\(error)")
            }
        }
        XCTAssertEqual(Self.puts().count, 1)
        XCTAssertFalse(s.hasSnapshot)
        XCTAssertFalse(s.saving)
    }

    /// The server takes a folder off the list by the spelling it was hidden
    /// under, which may differ from this device's in case or normalization.
    func testShowingSendsTheStoredSpelling() async throws {
        let nfc = "\u{304C}", nfd = "\u{304B}\u{3099}"
        let s = liveStore()
        for (rev, stored, here) in [(1, "Hide_Me", "hide_me"), (3, nfc, nfd)] {
            StubURLProtocol.reset()
            StubURLProtocol.handler = { _ in Self.snapshot(rev: rev + 1, []) }
            s.testApply(owner: "o1", revision: rev, roots: ["Hide_Me", nfc])
            try await s.setHidden(here, hidden: false)
            XCTAssertEqual(Self.puts().count, 1)
            let body = try XCTUnwrap(StubURLProtocol.decodedBody(Self.puts().first))
            let root = try XCTUnwrap(body["root"] as? String)
            XCTAssertEqual(Array(root.utf8), Array(stored.utf8))
            XCTAssertEqual(body["hidden"] as? Bool, false)
        }
    }

    /// An account switch cancels the previous owner's pass: the new
    /// owner's refresh does not wait for it, the old answer never lands,
    /// and the old task ending does not unregister the new one.
    func testAccountSwitchCancelsInFlightRefresh() async {
        StubURLProtocol.reset()
        let flight = InFlight()
        StubURLProtocol.asyncHandler = { _ in
            let n = Self.gets()
            if n == 1 {
                try? await Task.sleep(nanoseconds: 400_000_000)
                return Self.snapshot("o1", rev: 2, ["old"])
            }
            flight.enter()
            defer { flight.leave() }
            try? await Task.sleep(nanoseconds: 100_000_000)
            return Self.snapshot("o2", rev: 1, ["new"])
        }
        let s = liveStore()
        // o1 is signed in (an owner-less store has no account to leave).
        s.testApply(owner: "o1", revision: 1, roots: ["kept"])
        let first = Task { await s.refresh() }
        await waitUntil { Self.gets() == 1 }
        s.accountChanged()
        await s.refresh()
        XCTAssertEqual(Self.gets(), 2, "the new owner's GET did not join the old one")
        XCTAssertEqual(s.owner, "o2")
        XCTAssertTrue(s.isHidden("new"))
        await first.value
        try? await Task.sleep(nanoseconds: 450_000_000)   // the old answer arrives
        XCTAssertEqual(s.owner, "o2")
        XCTAssertFalse(s.isHidden("old"))

        async let a: Void = s.refresh()
        async let b: Void = s.refresh()
        _ = await (a, b)
        XCTAssertEqual(Self.gets(), 3, "still one GET for concurrent callers")
        XCTAssertEqual(flight.peak, 1)
    }
}

/// Requests in flight at once, from the stub's handler (any thread).
private final class InFlight: @unchecked Sendable {
    private let lock = NSLock()
    private var now = 0
    private var maxSeen = 0

    func enter() {
        lock.lock()
        now += 1
        maxSeen = max(maxSeen, now)
        lock.unlock()
    }

    func leave() {
        lock.lock()
        now -= 1
        lock.unlock()
    }

    var peak: Int {
        lock.lock()
        defer { lock.unlock() }
        return maxSeen
    }
}

@MainActor
private final class Recorder {
    var values: [Set<String>] = []
}
