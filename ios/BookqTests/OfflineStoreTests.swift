import Observation
import os
import XCTest
@testable import Bookq

/// OfflineStore state-machine and path tests — mirrors storeAdapter.js
/// semantics (getOfflineBtnState / isFolderOffline / partialProgress).
@MainActor
final class OfflineStoreTests: XCTestCase {
    private var root: URL!
    private var store: OfflineStore!

    override func setUp() async throws {
        // A handler left by another test (an async one wins over `handler`)
        // would answer this test's requests.
        StubURLProtocol.reset()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        store = OfflineStore(apiProvider: { nil }, root: root)
    }

    override func tearDown() async throws {
        StubURLProtocol.reset()
        try? FileManager.default.removeItem(at: root)
        // The store's trash is a sibling of `root` (`<root>.trash`).
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent()
            .appendingPathComponent(root.lastPathComponent + ".trash", isDirectory: true))
    }

    private func putRecord(_ leaf: String, cached: Int, total: Int,
                         names: [String] = []) {
        store.testPut(OfflineStore.LeafRecord(
            folder: leaf, pageCount: total, cachedCount: cached, bytes: 0,
            thumb: names.first, names: names, addedAt: 1, lastReadAt: 1))
    }

    /// Stub-API store — image bytes via StubURLProtocol.
    private func wiredStore() -> OfflineStore {
        let api = StubURLProtocol.api()
        return OfflineStore(apiProvider: { api }, root: root)
    }

    // MARK: buttonState ordering (confirm > deleting > stopping >
    // downloading > partial > complete > idle)

    func testIdleByDefault() {
        XCTAssertEqual(store.buttonState("a", leaves: ["a"]), .idle)
    }

    func testCompleteWhenRecordFull() {
        putRecord("a", cached: 3, total: 3)
        XCTAssertEqual(store.buttonState("a", leaves: ["a"]), .complete)
    }

    func testPartialWhenRecordShort() {
        putRecord("a", cached: 2, total: 3)
        XCTAssertEqual(store.buttonState("a", leaves: ["a"]), .partial)
    }

    func testMultiLeafCompleteOnlyWhenAllRecorded() {
        let leaves = ["w/ch1", "w/ch2"]
        putRecord("w/ch1", cached: 2, total: 2)
        // one leaf missing → partial (aggregated pct 2/4)
        putRecord("w/ch2", cached: 1, total: 2)
        XCTAssertEqual(store.buttonState("w", leaves: leaves), .partial)
        putRecord("w/ch2", cached: 2, total: 2)
        XCTAssertEqual(store.buttonState("w", leaves: leaves), .complete)
    }

    func testParentFolderNotOfflineWithoutAllLeaves() {
        putRecord("w/ch1", cached: 1, total: 1)
        XCTAssertFalse(store.isFolderOffline("w", leaves: ["w/ch1", "w/ch2"]))
        putRecord("w/ch2", cached: 1, total: 1)
        XCTAssertTrue(store.isFolderOffline("w", leaves: ["w/ch1", "w/ch2"]))
    }

    /// Web: om[folder] directly true when a record exists for that key.
    func testExactKeyRecordIsOffline() {
        putRecord("a", cached: 1, total: 3)
        XCTAssertTrue(store.isFolderOffline("a", leaves: ["a"]))
    }

    // MARK: partialProgress aggregates leaf-most leaves

    func testPartialProgressSkipsAncestorLeaves() {
        // "w" is an ancestor of "w/ch1" — only leaf-most counted.
        putRecord("w", cached: 2, total: 2)
        putRecord("w/ch1", cached: 1, total: 2)
        let p = store.partialProgress(leaves: ["w", "w/ch1"])
        XCTAssertEqual(p.cached, 1)
        XCTAssertEqual(p.total, 2)
    }

    // MARK: paths

    func testDirURLEncodesSlashes() {
        let u = store.dirURL(for: "作品B/第1話")
        XCTAssertFalse(u.lastPathComponent.contains("/"))
        XCTAssertTrue(u.lastPathComponent.contains("%"))
    }

    func testRootLeafDir() {
        XCTAssertEqual(store.dirURL(for: "").lastPathComponent, "__root__")
    }

    func testLocalFileURLRoundTrip() throws {
        let leaf = "作品B/第1話"
        try FileManager.default.createDirectory(
            at: store.dirURL(for: leaf), withIntermediateDirectories: true)
        let f = store.fileURL(folder: leaf, name: "p1.jpg")
        try Data([1, 2, 3]).write(to: f)
        XCTAssertEqual(store.localFileURL(folder: leaf, name: "p1.jpg"), f)
        XCTAssertNil(store.localFileURL(folder: leaf, name: "p9.jpg"))
    }

    // MARK: remote URL → local mapping (/view, /image, /thumb)

    func testRemoteURLMapping() throws {
        let leaf = "作品B/第1話"
        try FileManager.default.createDirectory(
            at: store.dirURL(for: leaf), withIntermediateDirectories: true)
        let f = store.fileURL(folder: leaf, name: "p 1.jpg")
        try Data([1]).write(to: f)
        let base = URL(string: "https://x.example")!
        // Build the path the way BookqAPI does: every segment fully
        // percent-encoded. A string mixing raw non-ASCII with "%20" is not
        // what the app sends — Foundation then re-encodes the "%" too, so
        // `p%201.jpg` would be a literal file name.
        let encoded = try XCTUnwrap("作品B/第1話/p 1.jpg"
            .addingPercentEncoding(withAllowedCharacters: .urlPathAllowed))
        for prefix in ["/view/", "/image/", "/thumb/"] {
            let url = try XCTUnwrap(URL(string: prefix + encoded, relativeTo: base))
            XCTAssertEqual(store.localFileURL(remoteURL: url), f)
        }
    }

    /// Downloaded names containing '%', '+', '#' and '?' must map back
    /// from every remote form the app builds (`/view`, `/image`, `/thumb`
    /// via BookqAPI). `url.path` is already decoded, so the old second
    /// decode failed on "%e" (nil → offline miss) and turned a literal
    /// "%25"/"%20" into "%"/" " (wrong file). Exactly one decode is right.
    func testRemoteURLWithReservedCharactersInName() throws {
        let leaf = "作品B/第1話"
        let names = ["a+b#c?d%e.png", "100%25.png", "x%20y.png"]
        putRecord(leaf, cached: names.count, total: names.count, names: names)
        try FileManager.default.createDirectory(
            at: store.dirURL(for: leaf), withIntermediateDirectories: true)
        let api = BookqAPI(baseURL: try XCTUnwrap(URL(string: "https://x.example")),
                           tokenProvider: { nil })
        for name in names {
            let file = store.fileURL(folder: leaf, name: name)
            try Data([1]).write(to: file)
            let remotes = [
                api.pageURL(folder: leaf, name: name, original: false),
                api.pageURL(folder: leaf, name: name, original: true),
                api.thumbURL(folder: leaf, name: name),
            ]
            for remote in remotes {
                XCTAssertEqual(store.localFileURL(remoteURL: remote), file,
                               "\(name) via \(remote.absoluteString)")
            }
        }
        // Without a record the last-component fallback must decode once too.
        let loose = "w"
        try FileManager.default.createDirectory(
            at: store.dirURL(for: loose), withIntermediateDirectories: true)
        let looseFile = store.fileURL(folder: loose, name: "100%25.png")
        try Data([1]).write(to: looseFile)
        XCTAssertEqual(store.localFileURL(remoteURL: api.pageURL(
            folder: loose, name: "100%25.png", original: false)), looseFile)
    }

    /// Review fix — nested archive page: `work.cbz/sub/p1.jpg` must
    /// resolve via the longest recorded leaf prefix, not the naive
    /// last-component split (which would look in leaf "work.cbz/sub").
    func testRemoteURLNestedInnerPath() throws {
        let leaf = "work.cbz"
        putRecord(leaf, cached: 1, total: 1, names: ["sub/p1.jpg"])
        let nested = store.dirURL(for: leaf).appendingPathComponent("sub")
        try FileManager.default.createDirectory(
            at: nested, withIntermediateDirectories: true)
        let f = store.fileURL(folder: leaf, name: "sub/p1.jpg")
        try Data([1]).write(to: f)
        let url = URL(string: "https://x.example/view/work.cbz/sub/p1.jpg")!
        XCTAssertEqual(store.localFileURL(remoteURL: url), f)
        // And the naive split must NOT accidentally resolve elsewhere.
        XCTAssertNil(store.localFileURL(folder: "work.cbz/sub", name: "p1.jpg"))
    }

    /// Review DC_kwDOU81-HM4BOHJA: the image pipeline resolves downloaded
    /// pages through `fileIndex`, off the main actor. It must name the same
    /// file `localFileURL(remoteURL:)` finds, follow record changes, and
    /// leave existence to the reader of the file.
    func testFileIndexMatchesLocalFileURLAndFollowsRecords() throws {
        let leaf = "work.cbz"
        let url = try XCTUnwrap(URL(string: "https://x.example/view/work.cbz/sub/p1.jpg"))
        let naive = store.dirURL(for: "work.cbz/sub").appendingPathComponent("p1.jpg")
        // No record yet: the last-component fallback, as before.
        XCTAssertEqual(store.fileIndex.candidateFile(for: url), naive)

        putRecord(leaf, cached: 1, total: 1, names: ["sub/p1.jpg"])
        let nested = store.dirURL(for: leaf).appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let f = store.fileURL(folder: leaf, name: "sub/p1.jpg")
        try Data([1]).write(to: f)
        XCTAssertEqual(store.fileIndex.candidateFile(for: url), f,
                       "a new record switches to the longest leaf prefix")
        XCTAssertEqual(store.localFileURL(remoteURL: url), f)

        // A non-page URL has no candidate at all.
        let api = try XCTUnwrap(URL(string: "https://x.example/api/v1/tree"))
        XCTAssertNil(store.fileIndex.candidateFile(for: api))
    }

    /// A server/account switch moves the index to the new scope's root
    /// with the new scope's (empty) records.
    func testFileIndexFollowsScopeChange() throws {
        var scope = "h1|a@x"
        let scoped = OfflineStore(apiProvider: { nil }, scopeProvider: { scope },
                                  root: root.appendingPathComponent("scoped"))
        scoped.testPut(.init(folder: "A", pageCount: 1, cachedCount: 1, bytes: 1,
                             thumb: nil, names: ["p.jpg"], addedAt: 0, lastReadAt: 0))
        let url = try XCTUnwrap(URL(string: "https://x.example/view/A/p.jpg"))
        let before = try XCTUnwrap(scoped.fileIndex.candidateFile(for: url))
        scope = "h2|b@y"
        scoped.scopeChanged()
        let after = try XCTUnwrap(scoped.fileIndex.candidateFile(for: url))
        XCTAssertNotEqual(before, after)
        XCTAssertEqual(after, scoped.fileURL(folder: "A", name: "p.jpg"))
    }

    /// The index is read from the pipeline's executor while the store
    /// mutates on the main actor.
    func testFileIndexIsReadableOffTheMainActor() async throws {
        putRecord("A", cached: 1, total: 1, names: ["p.jpg"])
        let index = store.fileIndex
        let url = try XCTUnwrap(URL(string: "https://x.example/view/A/p.jpg"))
        let expected = store.fileURL(folder: "A", name: "p.jpg")
        let found = await Task.detached { index.candidateFile(for: url) }.value
        XCTAssertEqual(found, expected)
    }

    /// Review fix — records/files are namespaced per server+account:
    /// a scope switch exposes an empty store, not another user's data.
    func testScopeIsolatesRecordsAndFiles() throws {
        var scope = "h1|a@x"
        let s1 = OfflineStore(apiProvider: { nil },
                              scopeProvider: { scope }, root: root)
        s1.testPut(OfflineStore.LeafRecord(
            folder: "w", pageCount: 1, cachedCount: 1, bytes: 1,
            thumb: nil, names: ["p1.jpg"], addedAt: 1, lastReadAt: 1))
        XCTAssertEqual(s1.records.count, 1)
        // Same root, different account → nothing visible.
        let s2 = OfflineStore(apiProvider: { nil },
                              scopeProvider: { "h1|b@x" }, root: root)
        XCTAssertTrue(s2.records.isEmpty)
        // Same account, different server → also isolated.
        let s3 = OfflineStore(apiProvider: { nil },
                              scopeProvider: { "h2|a@x" }, root: root)
        XCTAssertTrue(s3.records.isEmpty)
        // scopeChanged() on a live store drops in-memory state and
        // reloads the new scope's records.
        scope = "h1|b@x"
        s1.scopeChanged()
        XCTAssertTrue(s1.records.isEmpty)
    }

    // MARK: legacy migration (review fix — pre-scope data must not vanish)

    /// Pre-scoping releases stored works.json + leaf dirs at root; the
    /// first signed-in scope must adopt them so pre-update downloads
    /// stay visible and readable.
    func testLegacyDataMigratesIntoScope() throws {
        let leaf = "w/ch1"
        var cs = CharacterSet.alphanumerics
        cs.insert(charactersIn: "-_.")
        let enc = leaf.addingPercentEncoding(withAllowedCharacters: cs)!
        let legacyDir = root.appendingPathComponent(enc, isDirectory: true)
        try FileManager.default.createDirectory(
            at: legacyDir, withIntermediateDirectories: true)
        try Data([1]).write(to: legacyDir.appendingPathComponent("p1.jpg"))
        let rec = OfflineStore.LeafRecord(
            folder: leaf, pageCount: 1, cachedCount: 1, bytes: 1,
            thumb: nil, names: ["p1.jpg"], addedAt: 1, lastReadAt: 1)
        try JSONEncoder().encode([leaf: rec])
            .write(to: root.appendingPathComponent("works.json"))
        // A foreign scope dir must NOT be swallowed by the migration.
        let foreign = root.appendingPathComponent("h2%7Cb%40x", isDirectory: true)
        try FileManager.default.createDirectory(
            at: foreign, withIntermediateDirectories: true)

        let s = OfflineStore(apiProvider: { nil },
                             scopeProvider: { "h1|a@x" }, root: root)
        XCTAssertEqual(s.records[leaf]?.cachedCount, 1)
        XCTAssertNotNil(s.localFileURL(folder: leaf, name: "p1.jpg"))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("works.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: foreign.path))
    }

    /// The anonymous scope must not claim a signed-in library — a
    /// logged-out boot leaves legacy data in place until the real
    /// account arrives.
    func testLegacyNotMigratedForAnonScope() throws {
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        let rec = OfflineStore.LeafRecord(
            folder: "w", pageCount: 1, cachedCount: 1, bytes: 1,
            thumb: nil, names: ["p1.jpg"], addedAt: 1, lastReadAt: 1)
        try JSONEncoder().encode(["w": rec])
            .write(to: root.appendingPathComponent("works.json"))
        _ = OfflineStore(apiProvider: { nil },
                         scopeProvider: { "h1|anon" }, root: root)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("works.json").path))
    }

    /// Review fix — a delete issued just before a scope switch must
    /// remove THIS scope's files only; the next scope's same-named work
    /// and its record survive.
    func testDeleteDuringScopeSwitchKeepsNewScopeFiles() async throws {
        var scope = "h|a@x"
        let s = OfflineStore(apiProvider: { nil },
                             scopeProvider: { scope }, root: root)
        let leaf = "w"
        try FileManager.default.createDirectory(
            at: s.dirURL(for: leaf), withIntermediateDirectories: true)
        try Data([1]).write(to: s.fileURL(folder: leaf, name: "p1.jpg"))
        s.testPut(OfflineStore.LeafRecord(
            folder: leaf, pageCount: 1, cachedCount: 1, bytes: 1,
            thumb: nil, names: ["p1.jpg"], addedAt: 1, lastReadAt: 1))
        let dirA = s.dirURL(for: leaf)
        s.delete(path: leaf, leaves: [leaf])
        // Switch before the delete task's filesystem pass runs.
        scope = "h|b@x"
        s.scopeChanged()
        let dirB = s.dirURL(for: leaf)
        try FileManager.default.createDirectory(
            at: dirB, withIntermediateDirectories: true)
        try Data([2]).write(to: dirB.appendingPathComponent("p1.jpg"))
        s.testPut(OfflineStore.LeafRecord(
            folder: leaf, pageCount: 1, cachedCount: 1, bytes: 1,
            thumb: nil, names: ["p1.jpg"], addedAt: 1, lastReadAt: 1))
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dirA.path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: dirB.appendingPathComponent("p1.jpg").path))
        XCTAssertNotNil(s.records[leaf])
    }

    // MARK: downloadedNames filters to existing files

    func testDownloadedNamesIntersection() throws {
        let leaf = "w/ch1"
        try FileManager.default.createDirectory(
            at: store.dirURL(for: leaf), withIntermediateDirectories: true)
        try Data([1]).write(to: store.fileURL(folder: leaf, name: "a.jpg"))
        putRecord(leaf, cached: 1, total: 2, names: ["a.jpg", "b.jpg"])
        XCTAssertEqual(store.downloadedNames(leaf: leaf), ["a.jpg"])
        XCTAssertNil(store.downloadedNames(leaf: "w/ch2"))
    }

    // MARK: confirm arm consumes second tap

    // MARK: - What a page of a download re-renders

    /// A download writes `progressPct` for every page. Only a reader of
    /// that progress — the downloading button, the downloads row — may
    /// hear of it: as an `ObservableObject` the store told every view
    /// holding it, and each browse level rebuilt its whole grid once per
    /// page (under the reader, too). An idle tile's state, the records
    /// and the download set change only when a download starts, records
    /// a chapter or ends.
    func testPageProgressNotifiesOnlyProgressReaders() async throws {
        let names = (1...8).map { String(format: "p%02d.jpg", $0) }
        StubURLProtocol.handler = { req in
            if req.url?.path == "/api/v1/images" {
                return StubURLProtocol.json(["folder": "w", "images": names])
            }
            Thread.sleep(forTimeInterval: 0.15)
            return .init(status: 200, body: Data([1]))
        }
        let s = wiredStore()
        s.download(path: "w", leaves: ["w"])
        await waitUntil { s.progressPct["w"] != nil }
        let first = try XCTUnwrap(s.progressPct["w"])

        let others = OSAllocatedUnfairLock(initialState: 0)
        let progress = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = s.buttonState("other", leaves: ["other"])
            _ = s.records
            _ = s.downloading
            _ = s.recordsRevision
            _ = s.toast
        } onChange: {
            others.withLock { $0 += 1 }
        }
        withObservationTracking {
            _ = s.progressPct["w"]
        } onChange: {
            progress.withLock { $0 += 1 }
        }
        await waitUntil { progress.withLock { $0 } > 0 }
        XCTAssertEqual(progress.withLock { $0 }, 1, "the next page reaches the progress reader")
        let now = try XCTUnwrap(s.progressPct["w"])
        XCTAssertGreaterThan(now, first)
        XCTAssertLessThan(now, 1, "the leaf is still downloading")
        XCTAssertEqual(others.withLock { $0 }, 0,
                       "a page must not reach readers of anything but the progress")

        s.stop(path: "w")
        await waitUntil { !s.downloading.contains("w") }
    }

    // MARK: - Records written off the main actor

    /// Reading a volume stamps that one, in one change of the records — one
    /// notification, one file-index rebuild, one write of works-v2.json —
    /// and one that is not on the device in none.
    func testTouchReadStampsTheVolumeAtOnce() {
        for leaf in ["w/1", "w/2"] { putRecord(leaf, cached: 1, total: 1) }
        let before = store.recordsRevision
        store.touchRead(leaf: "w/1")
        XCTAssertEqual(store.recordsRevision, before + 1)
        XCTAssertGreaterThan(store.records["w/1"]?.lastReadAt ?? 0, 1)
        XCTAssertEqual(store.records["w/2"]?.lastReadAt, 1)
        store.touchRead(leaf: "not-downloaded")
        XCTAssertEqual(store.recordsRevision, before + 1)
        XCTAssertNil(store.records["not-downloaded"])
    }

    /// The records are written off the main actor. A store that reads the
    /// scope next — a relaunch, a switch back to the account — waits for
    /// what is queued and sees the newest records, not an older file.
    func testQueuedRecordWritesLandBeforeTheNextRead() throws {
        let leaf = "w/1"
        try FileManager.default.createDirectory(at: store.dirURL(for: leaf),
                                                withIntermediateDirectories: true)
        putRecord(leaf, cached: 1, total: 1)
        for _ in 0..<20 { store.touchRead(leaf: leaf) }
        let newest = try XCTUnwrap(store.records[leaf]?.lastReadAt)
        XCTAssertNotEqual(newest, 1)

        let relaunched = OfflineStore(apiProvider: { nil }, root: root)
        XCTAssertEqual(relaunched.records[leaf]?.lastReadAt, newest)
    }

    // MARK: - Delete off the main actor

    /// A delete takes the record and the directory away at once, and
    /// removes the directory's files off the main actor: a large work's
    /// file I/O froze the main thread for its whole length.
    /// Leftovers of a delete the app did not finish are removed at launch,
    /// entry by entry: the trash itself stays for the deletes to come.
    func testLaunchRemovesTheTrashLeftoversButKeepsTheTrash() async throws {
        let trash = root.deletingLastPathComponent()
            .appendingPathComponent(root.lastPathComponent + ".trash", isDirectory: true)
        let leftover = trash.appendingPathComponent("old", isDirectory: true)
        try FileManager.default.createDirectory(at: leftover, withIntermediateDirectories: true)
        try Data([1]).write(to: leftover.appendingPathComponent("p1.jpg"))
        let s = OfflineStore(apiProvider: { nil }, root: root)
        let purge = try XCTUnwrap(s.launchPurge)
        await purge.value
        XCTAssertFalse(FileManager.default.fileExists(atPath: leftover.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: trash.path))
    }

    func testDeleteMovesTheFilesAsideAtOnceAndRemovesThemOffMain() async throws {
        let s = OfflineStore(apiProvider: { nil }, root: root)
        let onMain = OSAllocatedUnfairLock(initialState: [Bool]())
        s.removeTree = { url in
            onMain.withLock { $0.append(Thread.isMainThread) }
            try? FileManager.default.removeItem(at: url)
        }
        try FileManager.default.createDirectory(at: s.dirURL(for: "w"),
                                                withIntermediateDirectories: true)
        try Data([1]).write(to: s.fileURL(folder: "w", name: "p1.jpg"))
        s.testPut(.init(folder: "w", pageCount: 1, cachedCount: 1, bytes: 1,
                        thumb: "p1.jpg", names: ["p1.jpg"], addedAt: 1, lastReadAt: 1))

        s.delete(path: "w", leaves: ["w"])
        // Synchronously: no await between the call and these.
        XCTAssertFalse(FileManager.default.fileExists(atPath: s.dirURL(for: "w").path))
        XCTAssertNil(s.records["w"])
        XCTAssertTrue(s.deleting.contains("w"))

        await waitUntil { !s.deleting.contains("w") }
        XCTAssertEqual(s.toast, "削除しました")
        XCTAssertEqual(onMain.withLock { $0 }, [false], "the tree was removed off the main thread")
    }

    /// A delete still removing its files when the scope switches does not
    /// end a delete of the same path made in the new scope, nor announce it.
    func testADeleteFinishingAfterAScopeSwitchLeavesTheNewScopeAlone() async throws {
        var scope = "h|a@x"
        let s = OfflineStore(apiProvider: { nil }, scopeProvider: { scope }, root: root)
        // One gate per removal, in call order. The deletes' removals run in
        // detached tasks, so B's could start first: B is made only once
        // A's removal holds the first gate.
        let gates = [DispatchSemaphore(value: 0), DispatchSemaphore(value: 0)]
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let (firstStarted, firstStartedSignal) = AsyncStream<Void>.makeStream()
        s.removeTree = { url in
            let n = calls.withLock { n -> Int in defer { n += 1 }; return n }
            if n == 0 { firstStartedSignal.yield() }
            gates[min(n, 1)].wait()
            try? FileManager.default.removeItem(at: url)
        }
        func put() throws {
            try FileManager.default.createDirectory(at: s.dirURL(for: "w"),
                                                    withIntermediateDirectories: true)
            try Data([1]).write(to: s.fileURL(folder: "w", name: "p1.jpg"))
            s.testPut(.init(folder: "w", pageCount: 1, cachedCount: 1, bytes: 1,
                            thumb: "p1.jpg", names: ["p1.jpg"], addedAt: 1, lastReadAt: 1))
        }
        try put()
        s.delete(path: "w", leaves: ["w"])          // scope A, held in removeTree
        let deleteA = try XCTUnwrap(s.lastDelete)
        var started = firstStarted.makeAsyncIterator()
        _ = await started.next()                    // A holds gates[0]
        XCTAssertEqual(calls.withLock { $0 }, 1)
        scope = "h|b@x"
        s.scopeChanged()
        try put()
        s.delete(path: "w", leaves: ["w"])          // scope B, held at gates[1]
        let deleteB = try XCTUnwrap(s.lastDelete)
        XCTAssertTrue(s.deleting.contains("w"))
        gates[0].signal()                           // A finishes
        await deleteA.value                         // and its completion ran
        XCTAssertTrue(s.deleting.contains("w"), "A's completion ended B's delete")
        XCTAssertNil(s.toast)
        gates[1].signal()                           // B finishes
        await deleteB.value
        XCTAssertFalse(s.deleting.contains("w"))
        XCTAssertEqual(s.toast, "削除しました")
    }

    // MARK: - No delete under a running download

    /// Deleting a series while one of its volumes downloads is refused
    /// with a toast, whoever asks (a tile's menu, the button's own dialog
    /// or double tap, the Downloads tab): the running volume would write
    /// its record back with the pages gone. Only the tile menu's path
    /// checked, and only for the path itself.
    func testDeleteIsRefusedWhileADownloadWritesIntoIt() async throws {
        StubURLProtocol.handler = { req in
            if req.url?.path == "/api/v1/images" {
                return StubURLProtocol.json(["folder": "S/vol2", "images": ["p1.jpg", "p2.jpg"]])
            }
            Thread.sleep(forTimeInterval: 1.0)
            return .init(status: 200, body: Data([1]))
        }
        let s = wiredStore()
        try FileManager.default.createDirectory(at: s.dirURL(for: "S/vol1"),
                                                withIntermediateDirectories: true)
        try Data([1]).write(to: s.fileURL(folder: "S/vol1", name: "p.jpg"))
        s.testPut(.init(folder: "S/vol1", pageCount: 1, cachedCount: 1, bytes: 1,
                        thumb: "p.jpg", names: ["p.jpg"], addedAt: 1, lastReadAt: 1))
        s.download(path: "S/vol2", leaves: ["S/vol2"])
        XCTAssertTrue(s.hasDownloadOverlapping(path: "S", leaves: ["S/vol1", "S/vol2"]))
        XCTAssertFalse(s.hasDownloadOverlapping(path: "T", leaves: ["T/vol1"]))

        s.delete(path: "S", leaves: ["S/vol1", "S/vol2"])
        XCTAssertEqual(s.toast, "ダウンロード中のため削除できません")
        XCTAssertFalse(s.deleting.contains("S"))
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNotNil(s.records["S/vol1"], "nothing was deleted")
        XCTAssertTrue(FileManager.default.fileExists(atPath: s.dirURL(for: "S/vol1").path))

        s.stop(path: "S/vol2")
        await waitUntil { !s.downloading.contains("S/vol2") }
        s.delete(path: "S", leaves: ["S/vol1", "S/vol2"])
        await waitUntil { s.records["S/vol1"] == nil && !s.deleting.contains("S") }
        XCTAssertNil(s.records["S/vol1"], "once stopped, it deletes")
    }

    /// What this build and those before it wrote for a download has no mark:
    /// it is the user's, and nothing may take it away.
    func testRecordsWithoutTheMarkAreDownloads() throws {
        let scope = root.appendingPathComponent("anon")
        let leaf = scope.appendingPathComponent("w")
        try FileManager.default.createDirectory(at: leaf, withIntermediateDirectories: true)
        for name in ["1.jpg", "2.jpg"] { try Data([1]).write(to: leaf.appendingPathComponent(name)) }
        try Data(#"""
        {"version":2,"records":{"w":{"folder":"w","pageCount":2,"cachedCount":2,"bytes":2,
        "thumb":"1.jpg","names":["1.jpg","2.jpg"],"addedAt":5,"lastReadAt":6}}}
        """#.utf8)
            .write(to: scope.appendingPathComponent(OfflineStore.recordsFile))
        let s = OfflineStore(apiProvider: { nil }, root: root)
        XCTAssertEqual(s.records["w"]?.lastReadAt, 6, "the record was not read")
        XCTAssertEqual(s.records["w"]?.isAutomatic, false)
        XCTAssertEqual(s.buttonState("w", leaves: ["w"]), .complete)
        s.removeAutomatic(["w"])
        XCTAssertNotNil(s.records["w"])
        XCTAssertEqual(s.downloadedNames(leaf: "w"), ["1.jpg", "2.jpg"])

        // The mark itself outlives the store.
        s.testPut(.init(folder: "w", pageCount: 2, cachedCount: 2, bytes: 2, thumb: "1.jpg",
                        names: ["1.jpg", "2.jpg"], addedAt: 5, lastReadAt: 6, automatic: true))
        let again = OfflineStore(apiProvider: { nil }, root: root)
        XCTAssertEqual(again.records["w"]?.isAutomatic, true)
        XCTAssertEqual(again.buttonState("w", leaves: ["w"]), .idle)
        again.removeAutomatic(["w"])
        XCTAssertNil(again.records["w"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: leaf.path))
    }

    // MARK: - abort semantics (test_download_button 03/04 parity)

    /// Single-tap stop mid-download keeps the pages already on disk as a
    /// partial record (web: tap while DOWNLOADING → abort, keep partial).
    func testStopKeepsPartial() async throws {
        StubURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path == "/api/v1/images" {
                return StubURLProtocol.json(["folder": "w", "images": ["p1.jpg", "p2.jpg", "p3.jpg"]])
            }
            // p1 instant; p2/p3 slow so stop() lands mid-flight.
            if path.hasSuffix("p1.jpg") {
                return .init(status: 200, body: Data([1]))
            }
            Thread.sleep(forTimeInterval: 2.0)
            return .init(status: 200, body: Data([1]))
        }
        let s = wiredStore()
        s.download(path: "w", leaves: ["w"])
        let first = s.fileURL(folder: "w", name: "p1.jpg")
        var firstLanded = false
        for _ in 0..<200 {
            if FileManager.default.fileExists(atPath: first.path) {
                firstLanded = true
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(firstLanded)
        s.stop(path: "w")
        var rec: OfflineStore.LeafRecord?
        for _ in 0..<300 {
            rec = s.records["w"]
            if rec != nil { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        // The in-flight image finishes (URLProtocol sleep isn't
        // interruptible); the record keeps whatever landed — partial.
        XCTAssertNotNil(rec)
        guard let rec else { return }
        XCTAssertLessThan(rec.cachedCount, rec.pageCount)
        XCTAssertEqual(s.buttonState("w", leaves: ["w"]), .partial)
    }

    /// Abort during the listing phase returns to idle and clears the
    /// listing flag (web: listing abort → IDLE + is-listing removed).
    func testListingAbortReturnsIdle() async throws {
        StubURLProtocol.handler = { _ in
            Thread.sleep(forTimeInterval: 1.0)
            return StubURLProtocol.json(["folder": "w", "images": ["p1.jpg"]])
        }
        let s = wiredStore()
        s.download(path: "w", leaves: ["w"])
        XCTAssertTrue(s.listing.contains("w"))
        s.stop(path: "w")
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertNil(s.records["w"])
        XCTAssertFalse(s.listing.contains("w"))
        XCTAssertEqual(s.buttonState("w", leaves: ["w"]), .idle)
    }

    func testArmConfirmSecondTapFires() {
        var fired = 0
        store.armConfirm("a") { fired += 1 }
        XCTAssertEqual(store.buttonState("a", leaves: ["a"]), .confirmDelete)
        store.armConfirm("a") { fired += 1 }
        XCTAssertEqual(fired, 1)
        XCTAssertEqual(store.buttonState("a", leaves: ["a"]), .idle)
    }

    // MARK: - Names that do not fit in one file name

    /// Polls on the main actor until `done()` holds or the time runs out.
    private func waitUntil(seconds: Double = 5, _ done: () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !done(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// Lists `images` for any folder and answers every page with its own
    /// last path component, so a test can tell which file holds which
    /// page. Built outside the main actor: the stub calls it on a URL
    /// loading thread.
    nonisolated private static func pagesHandler(_ images: [String])
        -> (URLRequest) -> StubURLProtocol.Response {
        { req in
            if req.url?.path == "/api/v1/images" {
                return StubURLProtocol.json(["folder": "", "images": images])
            }
            return .init(status: 200, body: Data((req.url?.lastPathComponent ?? "").utf8))
        }
    }

    /// A Japanese leaf path percent-encodes to 9 bytes a character: this
    /// 32-character leaf is 260 bytes, over the 255 a file name may have,
    /// and creating its directory failed with POSIX 63 (File name too
    /// long) — the download ended as "DL失敗". It must download, resolve
    /// for the image pipeline, survive a relaunch and delete.
    func testLongJapaneseLeafDownloadsReadsAndDeletes() async throws {
        let leaf = "転生したらスライムだった件/転生したらスライムだった件 第01巻"
        let names = ["001.jpg", "002.jpg"]
        StubURLProtocol.handler = Self.pagesHandler(names)
        let api = StubURLProtocol.api()
        let s = OfflineStore(apiProvider: { api }, root: root)
        s.download(path: leaf, leaves: [leaf])
        await waitUntil { !s.downloading.contains(leaf) }
        XCTAssertEqual(s.records[leaf]?.cachedCount, 2, "toast: \(s.toast ?? "-")")
        XCTAssertEqual(s.buttonState(leaf, leaves: [leaf]), .complete)
        XCTAssertEqual(s.downloadedNames(leaf: leaf), names)
        let dir = s.dirURL(for: leaf)
        XCTAssertLessThanOrEqual(dir.lastPathComponent.utf8.count, 255)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.path))

        // The pipeline's snapshot index and the main-actor lookup name
        // the same stored file, for page and thumbnail URLs alike.
        for url in [api.pageURL(folder: leaf, name: "002.jpg", original: false),
                    api.pageURL(folder: leaf, name: "002.jpg", original: true),
                    api.thumbURL(folder: leaf, name: "002.jpg")] {
            let file = try XCTUnwrap(s.fileIndex.candidateFile(for: url))
            XCTAssertEqual(try Data(contentsOf: file), Data("002.jpg".utf8))
            XCTAssertEqual(s.localFileURL(remoteURL: url), file)
        }

        // A relaunch finds the directory again (pruneOrphans keeps it).
        let relaunched = OfflineStore(apiProvider: { nil }, root: root)
        XCTAssertEqual(relaunched.records[leaf]?.cachedCount, 2)
        XCTAssertEqual(relaunched.downloadedNames(leaf: leaf), names)

        s.delete(path: leaf, leaves: [leaf])
        await waitUntil { s.records[leaf] == nil && !s.deleting.contains(leaf) }
        XCTAssertNil(s.records[leaf])
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    }

    /// Page names are stored as listed, but a name one file name cannot
    /// hold — APFS takes 255 UTF-16 units of the canonical decomposition;
    /// an archive entry can be longer — failed the whole download. It gets
    /// a fixed-length name in its leaf directory instead; the short names
    /// next to it keep theirs.
    func testOverlongPageNameDownloadsAndResolves() async throws {
        let leaf = "w.zip"
        let longFile = String(repeating: "あ", count: 256) + ".jpg"
        let names = ["001.jpg", "sub/" + longFile]
        StubURLProtocol.handler = Self.pagesHandler(names)
        let api = StubURLProtocol.api()
        let s = OfflineStore(apiProvider: { api }, root: root)
        s.download(path: leaf, leaves: [leaf])
        await waitUntil { !s.downloading.contains(leaf) }
        XCTAssertEqual(s.records[leaf]?.cachedCount, 2, "toast: \(s.toast ?? "-")")
        XCTAssertEqual(s.downloadedNames(leaf: leaf), names)

        let url = api.pageURL(folder: leaf, name: names[1], original: false)
        let file = try XCTUnwrap(s.fileIndex.candidateFile(for: url))
        XCTAssertEqual(try Data(contentsOf: file), Data(longFile.utf8))
        XCTAssertEqual(file.deletingLastPathComponent().path, s.dirURL(for: leaf).path)
        XCTAssertEqual(s.fileURL(folder: leaf, name: "001.jpg"),
                       s.dirURL(for: leaf).appendingPathComponent("001.jpg"))
    }

    /// A listed name with a "." or ".." segment must stay inside its leaf
    /// directory: "../x.jpg" landed in the scope directory, next to
    /// works-v2.json.
    func testDotSegmentPageNameStaysInsideItsLeaf() async throws {
        let leaf = "w"
        let names = ["../escape.jpg"]
        StubURLProtocol.handler = Self.pagesHandler(names)
        let s = OfflineStore(apiProvider: { StubURLProtocol.api() }, root: root)
        s.download(path: leaf, leaves: [leaf])
        await waitUntil { !s.downloading.contains(leaf) }
        XCTAssertEqual(s.records[leaf]?.cachedCount, 1, "toast: \(s.toast ?? "-")")
        XCTAssertEqual(s.downloadedNames(leaf: leaf), names)
        let scoped = s.dirURL(for: leaf).deletingLastPathComponent()
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: scoped.appendingPathComponent("escape.jpg").path))
        XCTAssertEqual(s.fileURL(folder: leaf, name: names[0]).deletingLastPathComponent().path,
                       s.dirURL(for: leaf).path)
    }

    /// Downloads made before the fixed-length names keep their
    /// percent-encoded directory, and an older build keeps looking there:
    /// a leaf whose encoded name fits still maps to it (read, resolved for
    /// the pipeline, deleted) — nothing is moved, renamed or lost, and the
    /// v1 works.json the older build reads stays as it was.
    func testLegacyPercentEncodedLeafDirectoryStaysReadable() async throws {
        let leaf = "作品B/第1話"
        var cs = CharacterSet.alphanumerics
        cs.insert(charactersIn: "-_.")
        let legacyName = try XCTUnwrap(leaf.addingPercentEncoding(withAllowedCharacters: cs))
        let scoped = store.dirURL(for: "x").deletingLastPathComponent()
        let legacyDir = scoped.appendingPathComponent(legacyName, isDirectory: true)
        try FileManager.default.createDirectory(
            at: legacyDir.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data([1]).write(to: legacyDir.appendingPathComponent("p1.jpg"))
        try Data([2]).write(to: legacyDir.appendingPathComponent("sub/p2.jpg"))
        let names = ["p1.jpg", "sub/p2.jpg"]
        let v1URL = scoped.appendingPathComponent(OfflineStore.v1RecordsFile)
        let v1 = try JSONEncoder().encode([leaf: OfflineStore.LeafRecord(
            folder: leaf, pageCount: 2, cachedCount: 2, bytes: 2,
            thumb: "p1.jpg", names: names, addedAt: 1, lastReadAt: 1)])
        try v1.write(to: v1URL)

        let s = OfflineStore(apiProvider: { nil }, root: root)
        XCTAssertEqual(s.records[leaf]?.cachedCount, 2)
        XCTAssertEqual(s.dirURL(for: leaf).lastPathComponent, legacyName)
        XCTAssertEqual(s.downloadedNames(leaf: leaf), names)
        let api = BookqAPI(baseURL: try XCTUnwrap(URL(string: "https://x.example")),
                           tokenProvider: { nil })
        let url = api.pageURL(folder: leaf, name: "sub/p2.jpg", original: false)
        let file = try XCTUnwrap(s.fileIndex.candidateFile(for: url))
        XCTAssertEqual(try Data(contentsOf: file), Data([2]))

        s.delete(path: leaf, leaves: [leaf])
        await waitUntil { s.records[leaf] == nil && !s.deleting.contains(leaf) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyDir.path))
        XCTAssertEqual(try Data(contentsOf: v1URL), v1, "v1 stays as the older build wrote it")
    }

    // MARK: - A download belongs to the scope that started it

    /// Opened from the test; the async stub handler waits on it.
    private final class Gate: Sendable {
        private let isOpen = OSAllocatedUnfairLock(initialState: false)
        func open() { isOpen.withLock { $0 = true } }
        func wait() async {
            while !isOpen.withLock({ $0 }) {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
        }
    }

    /// Counts calls from the stub's loading threads.
    private final class Counter: Sendable {
        private let value = OSAllocatedUnfairLock(initialState: 0)
        func next() -> Int { value.withLock { $0 += 1; return $0 } }
    }

    /// Answers the listing at once (from the second listing on, only after
    /// `laterListings` opens) and p1 at once; every other page waits for
    /// `pages`.
    nonisolated private static func heldPagesHandler(pages: Gate, laterListings: Gate)
        -> @Sendable (URLRequest) async -> StubURLProtocol.Response {
        let listings = Counter()
        return { req in
            let path = req.url?.path ?? ""
            if path == "/api/v1/images" {
                if listings.next() > 1 { await laterListings.wait() }
                return StubURLProtocol.json(["folder": "w",
                                             "images": ["p1.jpg", "p2.jpg", "p3.jpg"]])
            }
            if !path.hasSuffix("p1.jpg") { await pages.wait() }
            return .init(status: 200, body: Data([1]))
        }
    }

    private func scopeStore(_ scope: String) -> OfflineStore {
        OfflineStore(apiProvider: { nil }, scopeProvider: { scope }, root: root)
    }

    /// Switching accounts cancels the running download, but the task runs
    /// on until the cancellation reaches it — and its partial record used
    /// to land in the NEW account's records and works-v2.json. What it got
    /// belongs to the account that started it: kept there, invisible here.
    func testScopeSwitchKeepsPartialDownloadInStartingScope() async throws {
        let pages = Gate(), listings = Gate()
        defer { pages.open(); listings.open() }
        StubURLProtocol.asyncHandler = Self.heldPagesHandler(pages: pages,
                                                             laterListings: listings)
        var scope = "h|a@x"
        let api = StubURLProtocol.api()
        let s = OfflineStore(apiProvider: { api }, scopeProvider: { scope }, root: root)
        s.download(path: "w", leaves: ["w"])
        let p1A = s.fileURL(folder: "w", name: "p1.jpg")
        await waitUntil { FileManager.default.fileExists(atPath: p1A.path) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: p1A.path))

        scope = "h|b@x"
        s.scopeChanged()
        await waitUntil { self.scopeStore("h|a@x").records["w"] != nil || s.records["w"] != nil }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNil(s.records["w"], "the new account sees none of the previous one's download")
        XCTAssertTrue(s.downloading.isEmpty)
        XCTAssertTrue(s.progressPct.isEmpty)
        XCTAssertEqual(s.buttonState("w", leaves: ["w"]), .idle)
        XCTAssertFalse(FileManager.default.fileExists(atPath: s.dirURL(for: "w").path))

        let a = scopeStore("h|a@x")
        XCTAssertEqual(a.records["w"]?.cachedCount, 1)
        XCTAssertNotNil(a.localFileURL(folder: "w", name: "p1.jpg"))
        scope = "h|a@x"
        s.scopeChanged()
        XCTAssertEqual(s.records["w"]?.cachedCount, 1)
        XCTAssertEqual(s.buttonState("w", leaves: ["w"]), .partial)
    }

    /// The cancelled task's cleanup used to clear the bookkeeping of a
    /// download of the same path the next account had already started:
    /// that one then showed idle and could no longer be stopped.
    func testCancelledDownloadLeavesNextScopesDownloadOfSamePathAlone() async throws {
        let pages = Gate(), listings = Gate()
        defer { pages.open(); listings.open() }
        StubURLProtocol.asyncHandler = Self.heldPagesHandler(pages: pages,
                                                             laterListings: listings)
        var scope = "h|a@x"
        let api = StubURLProtocol.api()
        let s = OfflineStore(apiProvider: { api }, scopeProvider: { scope }, root: root)
        s.download(path: "w", leaves: ["w"])
        let p1A = s.fileURL(folder: "w", name: "p1.jpg")
        await waitUntil { FileManager.default.fileExists(atPath: p1A.path) }

        scope = "h|b@x"
        s.scopeChanged()
        s.download(path: "w", leaves: ["w"])   // its listing is held
        XCTAssertEqual(s.buttonState("w", leaves: ["w"]), .listing)
        await waitUntil { self.scopeStore("h|a@x").records["w"] != nil || s.records["w"] != nil }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(s.buttonState("w", leaves: ["w"]), .listing,
                       "the next account's download is still tracked")

        s.stop(path: "w")
        await waitUntil { !s.downloading.contains("w") }
        XCTAssertEqual(s.buttonState("w", leaves: ["w"]), .idle)
        XCTAssertNil(s.records["w"])
    }

    /// The records in memory belong to the scope they were loaded for
    /// until scopeChanged() moves the store. A save in between — the
    /// account changed under a token refresh before the switch reached the
    /// store — wrote them into the next account's works-v2.json.
    func testSaveBeforeScopeChangedStaysInLoadedScope() throws {
        var scope = "h|a@x"
        let s = OfflineStore(apiProvider: { nil }, scopeProvider: { scope }, root: root)
        try FileManager.default.createDirectory(at: s.dirURL(for: "w"),
                                                withIntermediateDirectories: true)
        try Data([1]).write(to: s.fileURL(folder: "w", name: "p.jpg"))
        s.testPut(.init(folder: "w", pageCount: 1, cachedCount: 1, bytes: 1,
                        thumb: nil, names: ["p.jpg"], addedAt: 1, lastReadAt: 1))
        scope = "h|b@x"
        s.touchRead(leaf: "w")
        // The write is queued off the main actor: without waiting for it,
        // the check below would pass before any file was written.
        s.flushPendingWrites()
        XCTAssertFalse(FileManager.default.fileExists(atPath: root
            .appendingPathComponent("h%7Cb%40x")
            .appendingPathComponent(OfflineStore.recordsFile).path))
        s.scopeChanged()
        XCTAssertTrue(s.records.isEmpty)
        scope = "h|a@x"
        s.scopeChanged()
        XCTAssertNotNil(s.records["w"])
    }
}
