import CryptoKit
import XCTest
import BookqCore
@testable import Bookq

/// OfflineStore state-machine and path tests — mirrors storeAdapter.js
/// semantics (getOfflineBtnState / isFolderOffline / partialProgress).
@MainActor
final class OfflineStoreTests: XCTestCase {
    private var root: URL!
    private var store: OfflineStore!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        store = OfflineStore(apiProvider: { nil }, root: root)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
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

    /// Build URLs the same way BookqAPI does: path encoding belongs in
    /// percentEncodedPath. URL(string:) is not a faithful test constructor
    /// for mixed raw-Unicode/already-encoded paths.
    private func encodedPathURL(_ encodedPath: String) -> URL {
        var comps = URLComponents(string: "https://x.example")!
        comps.percentEncodedPath = encodedPath
        return comps.url!
    }

    private func writeTestFile(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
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
        try writeTestFile(Data([1, 2, 3]), to: f)
        XCTAssertEqual(store.localFileURL(folder: leaf, name: "p1.jpg"), f)
        XCTAssertNil(store.localFileURL(folder: leaf, name: "p9.jpg"))
    }

    // MARK: remote URL → local mapping (/view, /image, /thumb)

    func testRemoteURLMapping() throws {
        let leaf = "作品B/第1話"
        try FileManager.default.createDirectory(
            at: store.dirURL(for: leaf), withIntermediateDirectories: true)
        let f = store.fileURL(folder: leaf, name: "p 1.jpg")
        try writeTestFile(Data([1]), to: f)
        let encoded = ImageURL.encodePath("作品B/第1話/p 1.jpg")
        for prefix in ["/view/", "/image/", "/thumb/"] {
            let url = encodedPathURL(prefix + encoded)
            XCTAssertEqual(store.localFileURL(remoteURL: url), f)
        }
    }

    /// Review fix — nested archive page: `work.cbz/sub/p1.jpg` must
    /// resolve via the longest recorded leaf prefix, not the naive
    /// last-component split (which would look in leaf "work.cbz/sub").
    func testRemoteURLNestedInnerPath() throws {
        let leaf = "work.cbz"
        putRecord(leaf, cached: 1, total: 1, names: ["sub/p1.jpg"])
        let f = store.fileURL(folder: leaf, name: "sub/p1.jpg")
        try writeTestFile(Data([1]), to: f)
        let url = encodedPathURL(
            "/view/" + ImageURL.encodePath("work.cbz/sub/p1.jpg"))
        XCTAssertEqual(store.localFileURL(remoteURL: url), f)
        XCTAssertEqual(store.mediaFileURL(remoteURL: url), f,
                       "pipeline resolver must use the same longest-leaf mapping")
        // And the naive split must NOT accidentally resolve elsewhere.
        XCTAssertNil(store.localFileURL(folder: "work.cbz/sub", name: "p1.jpg"))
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
        XCTAssertEqual(s1.allRecords.count, 1)
        // Same root, different account → nothing visible.
        let s2 = OfflineStore(apiProvider: { nil },
                              scopeProvider: { "h1|b@x" }, root: root)
        XCTAssertTrue(s2.allRecords.isEmpty)
        // Same account, different server → also isolated.
        let s3 = OfflineStore(apiProvider: { nil },
                              scopeProvider: { "h2|a@x" }, root: root)
        XCTAssertTrue(s3.allRecords.isEmpty)
        // scopeChanged() on a live store drops in-memory state and
        // reloads the new scope's records.
        scope = "h1|b@x"
        s1.scopeChanged()
        XCTAssertTrue(s1.allRecords.isEmpty)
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
        XCTAssertEqual(s.record(for: leaf)?.cachedCount, 1)
        XCTAssertNotNil(s.localFileURL(folder: leaf, name: "p1.jpg"))
        // Legacy works.json stays untouched for older builds; the migrated
        // records are written to the separate v2 file instead.
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("works.json").path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("h1%7Ca%40x")
                .appendingPathComponent("works-v2.json").path))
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
        let s = OfflineStore(apiProvider: { nil },
                             scopeProvider: { "h1|anon" }, root: root)
        XCTAssertTrue(s.allRecords.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("works.json").path))
    }



    /// New v2 records/page bytes live in separately named locations so
    /// switching back to main (which reads works.json and old leaf dirs under
    /// BookqOffline) cannot interpret v2 as empty or migrate its page store.
    func testNewStoreWritesSeparateV2FilesOutsideLegacyRoot() throws {
        putRecord("w", cached: 1, total: 1, names: ["p.jpg"])
        let scopeDir = root.appendingPathComponent("anon")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: scopeDir.appendingPathComponent("works-v2.json").path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: scopeDir.appendingPathComponent("works.json").path))
        let page = store.fileURL(folder: "w", name: "p.jpg")
        XCTAssertFalse(page.path.hasPrefix(root.path + "/"),
                       "v2 page store must live outside BookqOffline")
        XCTAssertTrue(page.path.contains("PagesV2"))
    }

    /// Pages written by the earlier in-root v2 layout
    /// (`BookqOffline/pages-v2+sha256/...`) must remain readable and must not
    /// be pruned as orphans after the store moved outside `BookqOffline`.
    func testEarlierInRootV2PagesRemainReadable() throws {
        func hash(_ value: String) -> String {
            SHA256.hash(data: Data(value.utf8))
                .map { String(format: "%02x", $0) }.joined()
        }
        let oldLeaf = root.appendingPathComponent("pages-v2+sha256")
            .appendingPathComponent(hash("anon"))
            .appendingPathComponent(hash("w"))
        try FileManager.default.createDirectory(at: oldLeaf, withIntermediateDirectories: true)
        let oldFile = oldLeaf.appendingPathComponent(hash("p.jpg"))
        try Data([7]).write(to: oldFile)

        let store = OfflineStore(apiProvider: { nil }, scopeProvider: { "anon" }, root: root)
        store.testPut(OfflineStore.LeafRecord(
            folder: "w", pageCount: 1, cachedCount: 1, bytes: 1,
            thumb: nil, names: ["p.jpg"], addedAt: 1, lastReadAt: 1))
        let reloaded = OfflineStore(apiProvider: { nil }, scopeProvider: { "anon" }, root: root)
        XCTAssertEqual(reloaded.record(for: "w")?.cachedCount, 1)
        let newFile = reloaded.fileURL(folder: "w", name: "p.jpg")
        XCTAssertEqual(reloaded.localFileURL(folder: "w", name: "p.jpg")?.path, newFile.path)
        XCTAssertEqual(try Data(contentsOf: newFile), Data([7]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldFile.path),
                       "earlier in-root v2 page should be migrated into the external store")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("pages-v2+sha256").path),
            "empty earlier v2 root should be cleaned up")
    }

    /// Migration must not overwrite a newer external-store page and must leave
    /// other scopes in the earlier in-root store intact.
    func testEarlierInRootV2MigrationPreservesNewerAndOtherScopes() throws {
        func hash(_ value: String) -> String {
            SHA256.hash(data: Data(value.utf8))
                .map { String(format: "%02x", $0) }.joined()
        }
        let oldRoot = root.appendingPathComponent("pages-v2+sha256")
        let oldLeaf = oldRoot.appendingPathComponent(hash("anon"))
            .appendingPathComponent(hash("w"))
        try FileManager.default.createDirectory(at: oldLeaf, withIntermediateDirectories: true)
        let oldFile = oldLeaf.appendingPathComponent(hash("p.jpg"))
        try Data([1]).write(to: oldFile)
        let otherScopeLeaf = oldRoot.appendingPathComponent(hash("h|other"))
        try FileManager.default.createDirectory(at: otherScopeLeaf, withIntermediateDirectories: true)
        let otherFile = otherScopeLeaf.appendingPathComponent(hash("q.jpg"))
        try Data([2]).write(to: otherFile)

        let store = OfflineStore(apiProvider: { nil }, scopeProvider: { "anon" }, root: root)
        store.testPut(OfflineStore.LeafRecord(
            folder: "w", pageCount: 1, cachedCount: 1, bytes: 1,
            thumb: nil, names: ["p.jpg"], addedAt: 1, lastReadAt: 1))
        // Newer external-store file already exists and wins.
        let newFile = store.fileURL(folder: "w", name: "p.jpg")
        try FileManager.default.createDirectory(
            at: newFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([9]).write(to: newFile)

        let reloaded = OfflineStore(apiProvider: { nil }, scopeProvider: { "anon" }, root: root)
        XCTAssertEqual(try Data(contentsOf: reloaded.fileURL(folder: "w", name: "p.jpg")), Data([9]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldFile.path),
                      "unmoved old file remains readable fallback when new exists")
        XCTAssertTrue(FileManager.default.fileExists(atPath: otherFile.path),
                      "other scopes in the old in-root store must not be removed")
    }

    /// The shared v2 page store is scope-indexed internally and must never be
    /// claimed as one account's pre-scoping legacy leaf directory.
    func testPagesV2StoreIsNotClaimedByAccountMigration() throws {
        let shared = root.appendingPathComponent("pages-v2+sha256", isDirectory: true)
        try FileManager.default.createDirectory(
            at: shared, withIntermediateDirectories: true)
        _ = OfflineStore(apiProvider: { nil },
                         scopeProvider: { "h1|a@x" }, root: root)
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: shared.path, isDirectory: &isDir))
        XCTAssertTrue(isDir.boolValue)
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
        try writeTestFile(Data([1]), to: s.fileURL(folder: leaf, name: "p1.jpg"))
        s.testPut(OfflineStore.LeafRecord(
            folder: leaf, pageCount: 1, cachedCount: 1, bytes: 1,
            thumb: nil, names: ["p1.jpg"], addedAt: 1, lastReadAt: 1))
        let dirA = s.dirURL(for: leaf)
        let fileA = s.fileURL(folder: leaf, name: "p1.jpg")
        s.delete(path: leaf, leaves: [leaf])
        // Switch before the delete task's filesystem pass runs.
        scope = "h|b@x"
        s.scopeChanged()
        let fileB = s.fileURL(folder: leaf, name: "p1.jpg")
        try writeTestFile(Data([2]), to: fileB)
        s.testPut(OfflineStore.LeafRecord(
            folder: leaf, pageCount: 1, cachedCount: 1, bytes: 1,
            thumb: nil, names: ["p1.jpg"], addedAt: 1, lastReadAt: 1))
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dirA.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileA.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileB.path))
        XCTAssertNotNil(s.record(for: leaf))
    }


    /// Cancellation caused by an account switch belongs to the scope that
    /// started the download. Its partial record must neither appear in the
    /// replacement account nor strand the original account's partial state.
    func testScopeSwitchCancelKeepsPartialRecordInOriginalScopeOnly() async throws {
        var scope = "h|a@x"
        let leaf = "w"
        StubURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path == "/api/v1/images" {
                return StubURLProtocol.json(["folder": leaf, "images": ["p1.jpg", "p2.jpg"]])
            }
            if path.contains("p1.jpg") {
                return .init(status: 200, body: Data([1]))
            }
            Thread.sleep(forTimeInterval: 0.25)
            return .init(status: 200, body: Data([2]))
        }
        let api = StubURLProtocol.api()
        let s = OfflineStore(apiProvider: { api },
                             scopeProvider: { scope }, root: root)
        s.download(path: leaf, leaves: [leaf])

        let fileA = s.fileURL(folder: leaf, name: "p1.jpg")
        var firstLanded = false
        for _ in 0..<200 {
            if FileManager.default.fileExists(atPath: fileA.path) {
                firstLanded = true
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(firstLanded)

        scope = "h|b@x"
        s.scopeChanged()
        // scopeChanged clears the public downloading flags synchronously,
        // so they cannot observe the cancelled URLSession continuation.
        // Stay in scope B long enough for that continuation to settle; a
        // regression writes the foreign partial record here.
        try? await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertNil(s.record(for: leaf),
                     "cancelled scope-A download must not write into scope B")

        scope = "h|a@x"
        s.scopeChanged()
        var restored: OfflineStore.LeafRecord?
        for _ in 0..<300 {
            if let rec = s.record(for: leaf) {
                restored = rec
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(restored?.cachedCount, 1,
                       "partial download should remain with the account that started it")
        XCTAssertEqual(restored?.pageCount, 2)
    }

    // MARK: downloadedNames filters to existing files

    func testDownloadedNamesIntersection() throws {
        let leaf = "w/ch1"
        try FileManager.default.createDirectory(
            at: store.dirURL(for: leaf), withIntermediateDirectories: true)
        try writeTestFile(Data([1]), to: store.fileURL(folder: leaf, name: "a.jpg"))
        putRecord(leaf, cached: 1, total: 2, names: ["a.jpg", "b.jpg"])
        XCTAssertEqual(store.downloadedNames(leaf: leaf), ["a.jpg"])
        XCTAssertNil(store.downloadedNames(leaf: "w/ch2"))
    }

    // MARK: confirm arm consumes second tap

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
            rec = s.record(for: "w")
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
        XCTAssertTrue(s.isListing("w"))
        s.stop(path: "w")
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertNil(s.record(for: "w"))
        XCTAssertFalse(s.isListing("w"))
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

    /// Unicode canonical equivalents are distinct server objects. Saving
    /// only the precomposed work must not make the decomposed sibling look
    /// downloaded, and deleting the untouched sibling must not remove the
    /// saved work's record.
    func testCanonicalEquivalentOfflineRecordsRemainDistinct() async throws {
        let pre = "Works/ガ"
        let de = "Works/カ\u{3099}"
        putRecord(pre, cached: 1, total: 1, names: ["p1.jpg"])

        XCTAssertEqual(store.buttonState(pre, leaves: [pre]), .complete)
        XCTAssertEqual(store.buttonState(de, leaves: [de]), .idle)

        store.delete(path: de, leaves: [de])
        for _ in 0..<200 {
            if store.buttonState(de, leaves: [de]) == .idle { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertNotNil(store.record(for: pre))
        XCTAssertNil(store.record(for: de))
        XCTAssertEqual(store.buttonState(pre, leaves: [pre]), .complete)
    }

    /// v2 persistence keeps byte-distinct records across a store restart;
    /// `LeafRecord.folder` remains the exact server path while the JSON key
    /// is only a storage encoding.
    func testCanonicalEquivalentOfflineRecordsPersistAcrossReload() throws {
        let pre = "Works/ガ"
        let de = "Works/カ\u{3099}"
        try FileManager.default.createDirectory(
            at: store.dirURL(for: pre), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: store.dirURL(for: de), withIntermediateDirectories: true)
        putRecord(pre, cached: 1, total: 1, names: ["p1.jpg"])
        putRecord(de, cached: 1, total: 1, names: ["p1.jpg"])

        let reloaded = OfflineStore(apiProvider: { nil }, root: root)

        XCTAssertEqual(reloaded.allRecords.count, 2)
        XCTAssertNotNil(reloaded.record(for: pre))
        XCTAssertNotNil(reloaded.record(for: de))
    }


    /// UTF-8 prefix slicing must preserve a combining mark at the start of
    /// the page name. Grapheme-based dropping treats the "/" plus that mark
    /// as one cluster and would resolve the distinct plain-named sibling.
    func testRemoteURLMappingPreservesLeadingCombiningMarkInPageName() throws {
        let leaf = "作品"
        let combining = "\u{0301}1.jpg"
        try FileManager.default.createDirectory(
            at: store.dirURL(for: leaf), withIntermediateDirectories: true)
        let combiningFile = store.fileURL(folder: leaf, name: combining)
        let plainFile = store.fileURL(folder: leaf, name: "1.jpg")
        try writeTestFile(Data([1]), to: combiningFile)
        try writeTestFile(Data([2]), to: plainFile)
        putRecord(leaf, cached: 2, total: 2, names: [combining, "1.jpg"])

        let combiningURL = encodedPathURL(
            "/view/" + ImageURL.encodePath("\(leaf)/\(combining)"))
        let plainURL = encodedPathURL(
            "/view/" + ImageURL.encodePath("\(leaf)/1.jpg"))

        XCTAssertEqual(store.localFileURL(remoteURL: combiningURL), combiningFile)
        XCTAssertEqual(store.mediaFileURL(remoteURL: combiningURL), combiningFile)
        XCTAssertEqual(store.localFileURL(remoteURL: plainURL), plainFile)
        XCTAssertEqual(store.mediaFileURL(remoteURL: plainURL), plainFile)
    }

    /// The resolver must decode the wire path exactly once: a literal `%20`
    /// in the server-side filename is distinct from a space.
    func testRemoteURLMappingDoesNotDoubleDecodePercentLiteral() throws {
        let leaf = "pct"
        try FileManager.default.createDirectory(
            at: store.dirURL(for: leaf), withIntermediateDirectories: true)
        let percentFile = store.fileURL(folder: leaf, name: "a%20b.jpg")
        let spaceFile = store.fileURL(folder: leaf, name: "a b.jpg")
        try writeTestFile(Data([1]), to: percentFile)
        try writeTestFile(Data([2]), to: spaceFile)
        putRecord(leaf, cached: 2, total: 2, names: ["a%20b.jpg", "a b.jpg"])

        let percentURL = encodedPathURL(
            "/view/" + ImageURL.encodePath("pct/a%20b.jpg"))
        let spaceURL = encodedPathURL(
            "/view/" + ImageURL.encodePath("pct/a b.jpg"))

        XCTAssertEqual(store.localFileURL(remoteURL: percentURL), percentFile)
        XCTAssertEqual(store.mediaFileURL(remoteURL: percentURL), percentFile)
        XCTAssertEqual(store.localFileURL(remoteURL: spaceURL), spaceFile)
        XCTAssertEqual(store.mediaFileURL(remoteURL: spaceURL), spaceFile)
        XCTAssertEqual(try Data(contentsOf: store.localFileURL(remoteURL: percentURL)!), Data([1]))
        XCTAssertEqual(try Data(contentsOf: store.localFileURL(remoteURL: spaceURL)!), Data([2]))
    }

    /// Local filesystems may treat canonically equivalent Unicode names as
    /// one file. Offline storage therefore hashes the exact UTF-8 server
    /// path into a fixed-length key, keeping both pages byte-exactly distinct.
    func testOfflineStorageKeepsCanonicalEquivalentPageNamesDistinct() throws {
        let leaf = "作品"
        let pre = "ガ.jpg"
        let de = "カ\u{3099}.jpg"
        try FileManager.default.createDirectory(
            at: store.dirURL(for: leaf), withIntermediateDirectories: true)
        let preFile = store.fileURL(folder: leaf, name: pre)
        let deFile = store.fileURL(folder: leaf, name: de)
        XCTAssertNotEqual(preFile.path, deFile.path)
        try writeTestFile(Data([1]), to: preFile)
        try writeTestFile(Data([2]), to: deFile)
        putRecord(leaf, cached: 2, total: 2, names: [pre, de])

        let preURL = encodedPathURL(
            "/view/" + ImageURL.encodePath("\(leaf)/\(pre)"))
        let deURL = encodedPathURL(
            "/view/" + ImageURL.encodePath("\(leaf)/\(de)"))

        XCTAssertEqual(store.localFileURL(remoteURL: preURL), preFile)
        XCTAssertEqual(store.mediaFileURL(remoteURL: preURL), preFile)
        XCTAssertEqual(store.localFileURL(remoteURL: deURL), deFile)
        XCTAssertEqual(store.mediaFileURL(remoteURL: deURL), deFile)
        XCTAssertEqual(try Data(contentsOf: store.localFileURL(remoteURL: preURL)!), Data([1]))
        XCTAssertEqual(try Data(contentsOf: store.localFileURL(remoteURL: deURL)!), Data([2]))
    }

    /// Downloads written before page-name storage encoding remain readable;
    /// only new writes prefer the encoded location.
    func testLegacyUnencodedOfflineFileRemainsReadable() throws {
        let leaf = "legacy"
        let name = "ガ.jpg"
        try FileManager.default.createDirectory(
            at: store.dirURL(for: leaf), withIntermediateDirectories: true)
        let legacy = store.dirURL(for: leaf).appendingPathComponent(name)
        XCTAssertNotEqual(legacy.path, store.fileURL(folder: leaf, name: name).path)
        try Data([7]).write(to: legacy)
        putRecord(leaf, cached: 1, total: 1, names: [name])

        let url = encodedPathURL(
            "/view/" + ImageURL.encodePath("\(leaf)/\(name)"))
        XCTAssertEqual(store.localFileURL(remoteURL: url), legacy)
        XCTAssertEqual(store.mediaFileURL(remoteURL: url), legacy)
        XCTAssertEqual(store.downloadedNames(leaf: leaf), [name])
    }

    /// Archive member paths are server data, not filesystem instructions:
    /// dot segments must stay inside the encoded leaf directory.
    func testOfflineStorageUsesFixedLengthKeyForArchiveInnerPath() {
        let file = store.fileURL(folder: "work.cbz", name: "sub/../p1.jpg")
        XCTAssertEqual(file.lastPathComponent.count, 64)
        XCTAssertTrue(file.lastPathComponent.allSatisfy { $0.isHexDigit })
        XCTAssertFalse(file.path.contains("/../"))
        XCTAssertNil(store.localFileURL(folder: "work.cbz", name: "sub/../p1.jpg"))
    }


    /// Legacy raw files keep their exact names, so even a space/percent pair
    /// that would collide with percent-encoding expansion remains distinct.
    func testLegacySpaceAndPercentLiteralFilesRemainDistinct() throws {
        let leaf = "pct"
        try FileManager.default.createDirectory(
            at: store.dirURL(for: leaf), withIntermediateDirectories: true)
        let percentLegacy = store.dirURL(for: leaf).appendingPathComponent("a%20b.jpg")
        let spaceLegacy = store.dirURL(for: leaf).appendingPathComponent("a b.jpg")
        try Data([1]).write(to: percentLegacy)
        try Data([2]).write(to: spaceLegacy)
        putRecord(leaf, cached: 2, total: 2, names: ["a%20b.jpg", "a b.jpg"])

        let percentURL = encodedPathURL(
            "/view/" + ImageURL.encodePath("pct/a%20b.jpg"))
        let spaceURL = encodedPathURL(
            "/view/" + ImageURL.encodePath("pct/a b.jpg"))

        XCTAssertEqual(store.localFileURL(remoteURL: percentURL), percentLegacy)
        XCTAssertEqual(store.mediaFileURL(remoteURL: percentURL), percentLegacy)
        XCTAssertEqual(store.localFileURL(remoteURL: spaceURL), spaceLegacy)
        XCTAssertEqual(store.mediaFileURL(remoteURL: spaceURL), spaceLegacy)
        XCTAssertEqual(try Data(contentsOf: store.localFileURL(remoteURL: percentURL)!), Data([1]))
        XCTAssertEqual(try Data(contentsOf: store.localFileURL(remoteURL: spaceURL)!), Data([2]))
    }

    /// A long non-ASCII page name still downloads into a fixed-length v2 key
    /// and resolves back through both local-media paths.
    func testLongJapanesePageNameDownloadUsesFixedLengthStorage() async throws {
        let leaf = "long"
        let name = String(repeating: "漢", count: 30) + ".jpg"
        XCTAssertGreaterThan(name.utf8.count * 3, 255,
                             "fixture must exceed the filename limit after percent expansion")
        let payload = Data([9, 8, 7])
        StubURLProtocol.handler = { req in
            if req.url?.path == "/api/v1/images" {
                return StubURLProtocol.json(["folder": leaf, "images": [name]])
            }
            return .init(status: 200, body: payload)
        }
        let s = wiredStore()
        s.download(path: leaf, leaves: [leaf])

        var rec: OfflineStore.LeafRecord?
        for _ in 0..<300 {
            if let current = s.record(for: leaf), current.cachedCount == 1 {
                rec = current
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNotNil(rec)

        let file = s.fileURL(folder: leaf, name: name)
        XCTAssertEqual(file.lastPathComponent.count, 64)
        XCTAssertTrue(file.lastPathComponent.allSatisfy { $0.isHexDigit })
        XCTAssertEqual(try Data(contentsOf: file), payload)
        let url = encodedPathURL(
            "/view/" + ImageURL.encodePath("\(leaf)/\(name)"))
        XCTAssertEqual(s.localFileURL(remoteURL: url), file)
        XCTAssertEqual(s.mediaFileURL(remoteURL: url), file)
    }

    /// Offline media resolution must not serve the precomposed work's bytes
    /// for a decomposed URL merely because Swift strings compare equal.
    func testRemoteURLMappingDoesNotCrossCanonicalEquivalentLeaves() throws {
        let pre = "Works/ガ"
        let de = "Works/カ\u{3099}"
        try FileManager.default.createDirectory(
            at: store.dirURL(for: pre), withIntermediateDirectories: true)
        let file = store.fileURL(folder: pre, name: "p1.jpg")
        try writeTestFile(Data([1]), to: file)
        putRecord(pre, cached: 1, total: 1, names: ["p1.jpg"])

        let preURL = encodedPathURL(
            "/view/" + ImageURL.encodePath("\(pre)/p1.jpg"))
        let deURL = encodedPathURL(
            "/view/" + ImageURL.encodePath("\(de)/p1.jpg"))

        XCTAssertEqual(store.localFileURL(remoteURL: preURL), file)
        XCTAssertNil(store.localFileURL(remoteURL: deURL))
        XCTAssertNil(store.mediaFileURL(remoteURL: deURL))
    }

}
