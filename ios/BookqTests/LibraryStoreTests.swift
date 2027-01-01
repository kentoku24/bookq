import BookqCore
import Combine
import os
import XCTest
@testable import Bookq

/// LibraryStore tree snapshot — offline-launch parity with the web SW's
/// NetworkFirst `/api/v1/tree` cache: save → new instance restores the
/// last-known tree before any network.
@MainActor
final class LibraryStoreTests: XCTestCase {
    private var host: String!

    override func setUp() async throws {
        StubURLProtocol.reset()
        host = "lib-\(UUID().uuidString.prefix(8)).test"
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: snapshotURL())
        StubURLProtocol.reset()
    }

    private func snapshotURL() -> URL {
        var cs = CharacterSet.alphanumerics
        cs.insert(charactersIn: "-_")
        let key = host.addingPercentEncoding(withAllowedCharacters: cs) ?? "d"
        return FileManager.default.urls(for: .applicationSupportDirectory,
                                        in: .userDomainMask)[0]
            .appendingPathComponent("tree-\(key).json")
    }

    private func api() -> BookqAPI { StubURLProtocol.api(host: host) }

    nonisolated private var treeJSON: [[String: Any]] {
        [["name": "作品A", "type": "folder", "children": [
            ["name": "p1.png", "type": "image"],
            ["name": "p2.png", "type": "image"]]]]
    }

    /// v1 envelope: every /api/v1/tree 200 body is {kind,nodes,generation}.
    nonisolated private func envelope(_ gen: Int) -> [String: Any] {
        ["kind": "tree", "nodes": treeJSON, "generation": gen]
    }

    /// API requests must bypass URLCache — RFC 7231 heuristically caches
    /// error responses, so a transient 404 (e.g. during a server restart)
    /// would otherwise replay on every later boot and skip server sync.
    func testRequestsBypassURLCache() async {
        StubURLProtocol.handler = { _ in StubURLProtocol.json(self.envelope(1)) }
        let s = LibraryStore(api: api())
        await s.load()
        let rec = StubURLProtocol.last(path: "api/v1/tree")
        XCTAssertEqual(rec?.request.cachePolicy, .reloadIgnoringLocalCacheData)
    }

    /// A fetched tree is persisted — a fresh store constructed later
    /// (e.g. next launch, offline) restores it before any network.
    func testSnapshotRestoreOnInit() async {
        StubURLProtocol.handler = { req in
            StubURLProtocol.json(self.envelope(1))
        }
        let s1 = LibraryStore(api: api())
        await s1.load()
        XCTAssertEqual(s1.tree.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: snapshotURL().path))

        // Second instance with NO network stub — snapshot still loads.
        StubURLProtocol.handler = { _ in
            StubURLProtocol.Response(status: 500, body: Data())
        }
        let s2 = LibraryStore(api: api())
        XCTAssertEqual(s2.tree.count, 1)
        XCTAssertEqual(s2.tree.first?.name, "作品A")
    }

    /// Full fetch → delta fetch: generation advances and since= is sent.
    /// v1 envelopes always carry `generation` in the body (a `since`
    /// mismatch re-sends kind="tree" with the new gen — no ETag parse).
    func testDeltaMergeGeneration() async {
        var calls = 0
        StubURLProtocol.handler = { req in
            calls += 1
            if req.url?.query?.contains("since=") == true {
                return StubURLProtocol.json(self.envelope(7))
            }
            return StubURLProtocol.json(self.envelope(42),
                                        headers: ["ETag": "\"abc123def-g42\""])
        }
        let s = LibraryStore(api: api())
        await s.load()
        XCTAssertEqual(s.generation, 42)   // from envelope body
        await s.load()
        XCTAssertEqual(s.generation, 7)    // from re-sent envelope
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/tree"), 2)
    }

    /// `leafPaths(under:)` is memoized per tree (review
    /// DC_kwDOU81-HM4BOHJA): a new tree must never serve the old answer.
    func testLeafPathsFollowTreeChanges() async {
        func volume(_ name: String) -> [String: Any] {
            ["name": name, "type": "folder", "children": [["name": "p.png", "type": "image"]]]
        }
        // Responses are built here, outside the handler, which runs off the
        // main actor.
        let first = StubURLProtocol.json(["kind": "tree", "generation": 1, "nodes": [
            ["name": "S", "type": "folder", "children": [volume("v1")]]]])
        let second = StubURLProtocol.json(["kind": "tree", "generation": 2, "nodes": [
            ["name": "S", "type": "folder", "children": [volume("v1"), volume("v2")]]]])
        StubURLProtocol.handler = { req in
            req.url?.query?.contains("since=") == true ? second : first
        }
        let s = LibraryStore(api: api())
        await s.load()
        XCTAssertEqual(s.leafPaths(under: "S"), ["S/v1"])
        XCTAssertEqual(s.leafPaths(under: "S"), ["S/v1"], "cached answer is the same")
        await s.load()
        XCTAssertEqual(s.leafPaths(under: "S"), ["S/v1", "S/v2"])
    }

    /// Fetch failure keeps the snapshot tree and surfaces error —
    /// offline launch degrades to browsing, not a dead screen.
    func testFailedLoadKeepsSnapshot() async {
        StubURLProtocol.handler = { _ in
            StubURLProtocol.json(self.envelope(1))
        }
        let s1 = LibraryStore(api: api())
        await s1.load()

        StubURLProtocol.handler = { _ in
            StubURLProtocol.Response(status: 500, body: Data())
        }
        let s2 = LibraryStore(api: api())
        await s2.load()
        XCTAssertEqual(s2.tree.count, 1)   // snapshot kept
        XCTAssertNotNil(s2.error)
    }

    // MARK: - Offline browse filtering (docs/offline-spec.md §6/§8)

    /// Two leaves + one two-episode series — the shape the uniform
    /// offline filter is judged against.
    nonisolated private var offlineTreeJSON: [[String: Any]] {
        [
            ["name": "作品A", "type": "folder", "children":
                [["name": "a1.png", "type": "image"]]],
            ["name": "作品B", "type": "folder", "children":
                [["name": "b1.png", "type": "image"]]],
            ["name": "series", "type": "folder", "children": [
                ["name": "ep1", "type": "folder", "children":
                    [["name": "e1.png", "type": "image"]]],
                ["name": "ep2", "type": "folder", "children":
                    [["name": "e2.png", "type": "image"]]]]],
        ]
    }

    private func offlineStore() -> OfflineStore {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("off-\(UUID().uuidString)", isDirectory: true)
        return OfflineStore(apiProvider: { nil }, root: tmp)
    }

    private func leafRec(_ folder: String,
                         _ names: [String] = ["p1.png"]) -> OfflineStore.LeafRecord {
        OfflineStore.LeafRecord(folder: folder, pageCount: names.count,
                                cachedCount: names.count, bytes: 1,
                                thumb: names.first, names: names,
                                addedAt: 0, lastReadAt: 0)
    }

    private func loadedOfflineStore(_ nodes: [[String: Any]]) async -> LibraryStore {
        StubURLProtocol.handler = { _ in
            StubURLProtocol.json(["kind": "tree", "nodes": nodes, "generation": 1])
        }
        let s = LibraryStore(api: api())
        await s.load()
        s.offline = OfflineStore(apiProvider: { nil }, root:
            FileManager.default.temporaryDirectory
                .appendingPathComponent("off-\(UUID().uuidString)", isDirectory: true))
        // Default state is .offline → the filter engages (no probes run).
        s.online = OnlineStatusStore(apiProvider: { nil })
        return s
    }

    /// Root level with downloads: every episode stays listed and only
    /// the downloaded one is readable; branches without downloads hide.
    func testOfflineRootLevelFilter() async {
        let s = await loadedOfflineStore(offlineTreeJSON)
        s.offline?.testPut(leafRec("作品A"))
        s.offline?.testPut(leafRec("series/ep1"))

        let root = s.levelFolders(path: "").map(\.path).sorted()
        XCTAssertEqual(root, ["series", "作品A", "作品B"].sorted(),
                       "level with downloads lists all episodes + eligible branches")
        XCTAssertFalse(s.tileUnavailable(path: "作品A", episodeLike: true))
        XCTAssertTrue(s.tileUnavailable(path: "作品B", episodeLike: true))
        XCTAssertTrue(s.workReadable("作品A"))
        XCTAssertFalse(s.workReadable("作品B"))
        XCTAssertFalse(s.workReadable("series"), "ep2 has no record")

        let eps = s.levelFolders(path: "series").map(\.path).sorted()
        XCTAssertEqual(eps, ["series/ep1", "series/ep2"])
        XCTAssertTrue(s.tileUnavailable(path: "series/ep2", episodeLike: true))
    }

    /// A branch with zero downloads disappears entirely offline —
    /// including while drilling (levelHasDl = subtreeHasDownload).
    func testOfflineBranchWithoutDownloadsHidden() async {
        let tree: [[String: Any]] = [
            ["name": "作品A", "type": "folder", "children":
                [["name": "a1.png", "type": "image"]]],
            ["name": "clean", "type": "folder", "children": [
                ["name": "c1", "type": "folder", "children":
                    [["name": "p.png", "type": "image"]]]]],
        ]
        let s = await loadedOfflineStore(tree)
        s.offline?.testPut(leafRec("作品A"))
        XCTAssertEqual(s.levelFolders(path: "").map(\.path), ["作品A"])
        XCTAssertTrue(s.levelFolders(path: "clean").isEmpty)
        XCTAssertFalse(s.subtreeHasDownload("clean"))
    }

    /// spec §8: a record whose path is missing from the snapshot still
    /// surfaces — synthesized intermediate + leaf nodes, readable.
    func testOfflineSynthesizesMissingRecordPaths() async {
        let s = await loadedOfflineStore(offlineTreeJSON)
        s.offline?.testPut(leafRec("dl-only/ch-1", ["p1.png", "p2.png"]))

        XCTAssertTrue(s.levelFolders(path: "").contains { $0.path == "dl-only" },
                      "synthesized parent must surface offline")
        let eps = s.levelFolders(path: "dl-only").map(\.path)
        XCTAssertEqual(eps, ["dl-only/ch-1"])
        XCTAssertTrue(s.workReadable("dl-only/ch-1"))
        XCTAssertTrue(BrowseModel.hasOnlyImages(s.node(at: "dl-only/ch-1")!),
                      "synthesized leaf behaves like an episode node")
        XCTAssertEqual(s.leafPaths(under: "dl-only"), ["dl-only/ch-1"])
    }

    /// A record nested under an existing LEAF is not materialized —
    /// synthesizing inside a leaf would double-render the flattened node
    /// (web `_ensureSynthPath` leaf-ancestor guard parity).
    func testRecordUnderLeafAncestorNotSynthesized() async {
        let tree: [[String: Any]] = [
            ["name": "chain", "type": "folder", "children":
                [["name": "p1.png", "type": "image"]]],
        ]
        let s = await loadedOfflineStore(tree)
        s.offline?.testPut(leafRec("chain/only/leaf"))
        XCTAssertEqual(s.levelFolders(path: "").map(\.path), ["chain"])
        XCTAssertNil(s.node(at: "chain/only/leaf"))
        XCTAssertTrue(s.subtreeHasDownload("chain"))
    }

    /// A record on an existing FLATTENED leaf (`a`→`b/c`) resolves via
    /// node(at:) — it must not synthesize a duplicate `a/b` folder chain
    /// beside the real node (web `findNodeByPath` missing-check parity).
    func testRecordOnFlattenedLeafNotDuplicated() async {
        let tree: [[String: Any]] = [
            ["name": "a", "type": "folder", "children": [
                ["name": "b/c", "type": "folder", "children":
                    [["name": "p1.png", "type": "image"]]]]],
        ]
        let s = await loadedOfflineStore(tree)
        s.offline?.testPut(leafRec("a/b/c"))
        let kids = s.levelFolders(path: "a").map(\.path)
        XCTAssertEqual(kids, ["a/b/c"],
                       "flattened leaf must not gain a synthetic sibling chain")
        XCTAssertTrue(s.workReadable("a/b/c"))
    }

    /// While online the filter disengages — the full tree is browsable
    /// and nothing is synthesized.
    func testOnlineDisablesOfflineFilter() async {
        let s = await loadedOfflineStore(offlineTreeJSON)
        s.offline?.testPut(leafRec("作品A"))
        s.online?.reportSuccess()   // .online
        let root = s.levelFolders(path: "").map(\.path).sorted()
        XCTAssertEqual(root, ["series", "作品A", "作品B"].sorted())
        XCTAssertFalse(s.tileUnavailable(path: "作品B", episodeLike: true))
    }

    /// spec §9 fail-open — offline boot with NO visibility snapshot still
    /// lists downloaded works (fail-closed `isVisible` would hide all).
    /// The download filter stays the stricter gate: `series` (no
    /// downloads) stays hidden.
    func testOfflineFailOpenWithoutVisibilitySnapshot() async {
        let s = await loadedOfflineStore(offlineTreeJSON)
        s.offline?.testPut(leafRec("作品A"))
        s.visibility = VisibilityStore(apiProvider: { nil }, cacheDir:
            FileManager.default.temporaryDirectory
                .appendingPathComponent("vis-\(UUID().uuidString)",
                                        isDirectory: true))
        let root = s.levelFolders(path: "").map(\.path)
        XCTAssertTrue(root.contains("作品A"),
                      "no-snapshot offline must fail-open for downloads")
        XCTAssertTrue(root.contains("作品B"),
                      "same level: all episodes listed when any is downloaded")
        XCTAssertFalse(root.contains("series"),
                       "download filter still applies under fail-open")
    }

    /// spec §9: fail-open is ONLY for the no-snapshot case — with a cached
    /// snapshot, hidden roots still apply offline (fail-closed).
    func testOfflineSnapshotStillAppliesHiddenRoots() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vis-\(UUID().uuidString)",
                                    isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: [
            "v": 1, "owner": "o", "revision": 1, "hiddenRoots": ["作品B"],
        ]).write(to: dir.appendingPathComponent("o.json"))
        try "o".write(to: dir.appendingPathComponent("last-owner.txt"),
                      atomically: true, encoding: .utf8)
        let s = await loadedOfflineStore(offlineTreeJSON)
        s.offline?.testPut(leafRec("作品A"))
        s.offline?.testPut(leafRec("作品B"))
        s.visibility = VisibilityStore(apiProvider: { nil }, cacheDir: dir)
        XCTAssertEqual(s.levelFolders(path: "").map(\.path), ["作品A"],
                       "snapshot hidden roots stay fail-closed offline")
    }

    // MARK: - Browse surface memo (offline and online)

    private func bytes(_ paths: [String]) -> [[UInt8]] { paths.map { Array($0.utf8) } }

    /// Offline the surface (snapshot + synthesized records) is built once
    /// and every query of a render pass reads it — it used to be rebuilt
    /// on each call.
    func testOfflineSurfaceIsBuiltOncePerInput() async {
        let s = await loadedOfflineStore(offlineTreeJSON)
        s.offline?.testPut(leafRec("作品A"))
        s.offline?.testPut(leafRec("dl-only/ch-1"))
        let before = s.browseBuilds
        for _ in 0..<3 {
            _ = s.levelFolders(path: "")
            _ = s.selfTiles(path: "")
            _ = s.node(at: "dl-only/ch-1")
            _ = s.leafPaths(under: "dl-only")
            _ = s.workReadable("series")
            _ = s.folderMatches("ch")
        }
        XCTAssertEqual(s.browseBuilds, before + 1)
        XCTAssertEqual(s.leafPaths(under: "dl-only"), ["dl-only/ch-1"])
    }

    /// Never a stale answer: a record that appears, changes its listing,
    /// stops being usable or goes away shows in the next query.
    func testOfflineSurfaceFollowsRecordChanges() async throws {
        let s = await loadedOfflineStore(offlineTreeJSON)
        s.offline?.testPut(leafRec("作品A"))
        XCTAssertNil(s.node(at: "dl-only/ch-1"))
        XCTAssertFalse(s.leafPaths(under: "").contains("dl-only/ch-1"))

        s.offline?.testPut(leafRec("dl-only/ch-1", ["p1.png"]))
        XCTAssertEqual(s.node(at: "dl-only/ch-1")?.children?.map(\.name), ["p1.png"])
        XCTAssertTrue(s.leafPaths(under: "").contains("dl-only/ch-1"))
        XCTAssertTrue(s.levelFolders(path: "").contains { $0.path == "dl-only" })

        s.offline?.testPut(leafRec("dl-only/ch-1", ["p1.png", "p2.png"]))
        XCTAssertEqual(s.node(at: "dl-only/ch-1")?.children?.map(\.name),
                       ["p1.png", "p2.png"], "a new listing reaches the synthesized leaf")

        var unusable = leafRec("dl-only/ch-1")
        unusable.cachedCount = 0
        s.offline?.testPut(unusable)
        XCTAssertNil(s.node(at: "dl-only/ch-1"))
        XCTAssertEqual(s.leafPaths(under: "dl-only"), [])
        XCTAssertFalse(s.levelFolders(path: "").contains { $0.path == "dl-only" })

        s.offline?.testPut(leafRec("dl-only/ch-1"))
        XCTAssertNotNil(s.node(at: "dl-only/ch-1"))
        let offline = try XCTUnwrap(s.offline)
        offline.delete(path: "dl-only/ch-1", leaves: ["dl-only/ch-1"])
        for _ in 0..<100 where offline.records["dl-only/ch-1"] != nil {
            await Task.yield()
        }
        XCTAssertNil(offline.records["dl-only/ch-1"])
        XCTAssertNil(s.node(at: "dl-only/ch-1"), "a deleted record leaves the surface")
        XCTAssertFalse(s.leafPaths(under: "").contains("dl-only/ch-1"))
    }

    /// Opening a chapter stamps `lastReadAt` (`touchRead`): the records
    /// change, the surface does not, so it is not rebuilt.
    func testReadStampDoesNotRebuildOfflineSurface() async {
        let s = await loadedOfflineStore(offlineTreeJSON)
        s.offline?.testPut(leafRec("dl-only/ch-1"))
        _ = s.levelFolders(path: "")
        let builds = s.browseBuilds
        let revision = s.offline?.recordsRevision
        s.offline?.touchRead(leaf: "dl-only/ch-1")
        XCTAssertNotEqual(s.offline?.recordsRevision, revision)
        XCTAssertNotNil(s.node(at: "dl-only/ch-1"))
        _ = s.leafPaths(under: "")
        XCTAssertEqual(s.browseBuilds, builds)
    }

    /// The surface follows the online/offline gate both ways: online it
    /// is the tree alone (nothing synthesized), offline the records are
    /// back.
    func testOnlineOfflineSwitchRebuildsSurface() async {
        let s = await loadedOfflineStore(offlineTreeJSON)
        let online = OnlineStatusStore(apiProvider: { nil }, probeTimeout: 0.05,
                                       backoffs: [], maxAttempts: 1)
        s.online = online
        s.offline?.testPut(leafRec("dl-only/ch-1"))
        XCTAssertNotNil(s.node(at: "dl-only/ch-1"))
        XCTAssertTrue(s.leafPaths(under: "").contains("dl-only/ch-1"))

        online.reportSuccess()                     // .online
        XCTAssertNil(s.node(at: "dl-only/ch-1"), "online: nothing synthesized")
        XCTAssertFalse(s.leafPaths(under: "").contains("dl-only/ch-1"))
        XCTAssertEqual(s.levelFolders(path: "").map(\.path).sorted(),
                       ["series", "作品A", "作品B"].sorted())

        let cycle = online.reportFail()            // .connecting = offline surface
        XCTAssertEqual(online.state, .connecting)
        XCTAssertNotNil(s.node(at: "dl-only/ch-1"))
        XCTAssertTrue(s.leafPaths(under: "").contains("dl-only/ch-1"))
        _ = await cycle?.value
    }

    /// A new tree while offline replaces the synthesized node with the
    /// real one (the record's path is now in the snapshot).
    func testTreeChangeWhileOfflineRebuildsSurface() async {
        let first = StubURLProtocol.json(["kind": "tree", "generation": 1, "nodes": [
            ["name": "作品A", "type": "folder", "children": [["name": "a1.png", "type": "image"]]]]])
        let second = StubURLProtocol.json(["kind": "tree", "generation": 2, "nodes": [
            ["name": "作品A", "type": "folder", "children": [["name": "a1.png", "type": "image"]]],
            ["name": "dl-only", "type": "folder", "children": [
                ["name": "ch-1", "type": "folder", "children": [
                    ["name": "real1.png", "type": "image"],
                    ["name": "real2.png", "type": "image"]]]]]]])
        StubURLProtocol.handler = { req in
            req.url?.query?.contains("since=") == true ? second : first
        }
        let s = LibraryStore(api: api())
        await s.load()
        s.offline = offlineStore()
        s.online = OnlineStatusStore(apiProvider: { nil })
        s.offline?.testPut(leafRec("dl-only/ch-1", ["p1.png"]))
        XCTAssertEqual(s.node(at: "dl-only/ch-1")?.children?.map(\.name), ["p1.png"])

        await s.load()
        XCTAssertEqual(s.node(at: "dl-only/ch-1")?.children?.map(\.name),
                       ["real1.png", "real2.png"])
        XCTAssertEqual(s.levelFolders(path: "dl-only").map(\.path), ["dl-only/ch-1"])
    }

    /// NFC and NFD records are two synthesized works; losing one leaves
    /// the other.
    func testOfflineSurfaceKeepsNFCAndNFDRecordsApart() async {
        let nfc = "\u{30AC}"            // ガ
        let nfd = "\u{30AB}\u{3099}"    // カ + combining dakuten
        let s = await loadedOfflineStore(offlineTreeJSON)
        s.offline?.testPut(leafRec(nfc + "/v1"))
        s.offline?.testPut(leafRec(nfd + "/v1"))
        let synthesized = s.levelFolders(path: "").map(\.path)
            .filter { !["series", "作品A", "作品B"].contains($0) }
        XCTAssertEqual(Set(bytes(synthesized)), Set(bytes([nfc, nfd])))
        XCTAssertEqual(bytes(s.leafPaths(under: nfd)), bytes([nfd + "/v1"]))

        var gone = leafRec(nfc + "/v1")
        gone.cachedCount = 0
        s.offline?.testPut(gone)
        XCTAssertNil(s.node(at: nfc + "/v1"))
        XCTAssertEqual(bytes(s.leafPaths(under: nfd)), bytes([nfd + "/v1"]))
        XCTAssertEqual(bytes(s.leafPaths(under: nfc)), [])
    }

    /// What the offline surface reads: usable records, their folder,
    /// names and cover — by bytes. Read stamps and byte counts do not.
    func testOfflineTreeInputsChanged() {
        let nfc = "\u{30AC}", nfd = "\u{30AB}\u{3099}"
        let base = leafRec("S/v1", ["p1.png", "p2.png"])
        func changed(_ edit: (inout OfflineStore.LeafRecord) -> Void) -> Bool {
            var rec = base
            edit(&rec)
            return LibraryStore.offlineTreeInputsChanged(from: ["S/v1": base],
                                                         to: ["S/v1": rec])
        }
        XCTAssertFalse(changed { _ in })
        XCTAssertFalse(changed { $0.lastReadAt = 99; $0.addedAt = 7 })
        XCTAssertFalse(changed { $0.bytes = 1234; $0.pageCount = 9; $0.cachedCount = 1 })
        XCTAssertTrue(changed { $0.cachedCount = 0 })
        XCTAssertTrue(changed { $0.names = ["p1.png"] })
        XCTAssertTrue(changed { $0.names = ["p1.png", "p3.png"] })
        XCTAssertTrue(changed { $0.thumb = nil })
        XCTAssertTrue(changed { $0.thumb = nfc }, "cover p1.png → ガ")
        // Same `String`, other bytes.
        var a = base, b = base
        a.names = [nfc]; b.names = [nfd]
        XCTAssertTrue(LibraryStore.offlineTreeInputsChanged(from: ["S/v1": a], to: ["S/v1": b]))
        a.thumb = nfc; b.thumb = nfd; b.names = [nfc]
        XCTAssertTrue(LibraryStore.offlineTreeInputsChanged(from: ["S/v1": a], to: ["S/v1": b]))

        var unusable = leafRec("T")
        unusable.cachedCount = 0
        XCTAssertFalse(LibraryStore.offlineTreeInputsChanged(
            from: ["S/v1": base], to: ["S/v1": base, "T": unusable]),
            "an unusable record shows nowhere")
        XCTAssertTrue(LibraryStore.offlineTreeInputsChanged(
            from: ["S/v1": base], to: ["S/v1": base, "T": leafRec("T")]))
        XCTAssertTrue(LibraryStore.offlineTreeInputsChanged(from: ["S/v1": base], to: [:]))
    }

    /// Online the memo outlives downloads: a record change is no input of
    /// the online surface.
    func testOnlineSurfaceIgnoresRecordChanges() async {
        let s = await loadedOfflineStore(offlineTreeJSON)
        s.online?.reportSuccess()
        _ = s.levelFolders(path: "")
        let builds = s.browseBuilds
        s.offline?.testPut(leafRec("作品A"))
        _ = s.levelFolders(path: "")
        _ = s.leafPaths(under: "series")
        XCTAssertEqual(s.browseBuilds, builds)
    }

    /// The reader names a book only when it may be listed, is still there,
    /// and its pages can be had.
    func testOnlyBooksThatCanBeOpenedAreOffered() async {
        func book(_ name: String) -> [String: Any] {
            ["name": name, "type": "folder", "children": [["name": "p1.png", "type": "image"]]]
        }
        let s = await loadedOfflineStore([book("Other"), book("Long")])
        let online = OnlineStatusStore(apiProvider: { nil }, probeTimeout: 0.05,
                                       backoffs: [], maxAttempts: 1)
        s.online = online
        online.reportSuccess()
        let visibility = VisibilityStore(
            apiProvider: { nil },
            cacheDir: FileManager.default.temporaryDirectory
                .appendingPathComponent("vis-\(UUID().uuidString)", isDirectory: true))
        s.visibility = visibility
        XCTAssertFalse(s.canOffer("Other"), "what is hidden is not known yet")
        visibility.testApply(owner: "u", revision: 1, roots: [])
        XCTAssertTrue(s.canOffer("Other"))

        visibility.testApply(owner: "u", revision: 2, roots: ["Other"])
        XCTAssertFalse(s.canOffer("Other"), "hidden")
        visibility.testApply(owner: "u", revision: 3, roots: [])
        XCTAssertTrue(s.canOffer("Other"))

        let gone = StubURLProtocol.json(["kind": "tree", "nodes": [book("Long")], "generation": 2])
        let back = StubURLProtocol.json(["kind": "tree", "nodes": [book("Other"), book("Long")],
                                         "generation": 3])
        StubURLProtocol.handler = { _ in gone }
        await s.load(force: true)
        XCTAssertFalse(s.canOffer("Other"), "no longer in the tree")
        XCTAssertTrue(s.canOffer("Long"))
        StubURLProtocol.handler = { _ in back }
        await s.load(force: true)
        XCTAssertTrue(s.canOffer("Other"))

        _ = await online.reportFail()?.value
        XCTAssertFalse(online.isOnline)
        XCTAssertFalse(s.canOffer("Other"), "offline, not on the device")
        s.offline?.testPut(leafRec("Other"))
        XCTAssertTrue(s.canOffer("Other"), "offline, downloaded")

        let damaged: [String: Any] = ["name": "Other", "type": "folder", "archive": true,
                                      "children": [Any]()]
        let tree = StubURLProtocol.json(["kind": "tree", "nodes": [damaged, book("Long")],
                                         "generation": 4])
        let works = StubURLProtocol.json(["works": [["id": "w", "title": "W", "books": [
            ["path": "Other", "label": "Other", "kind": "volume", "pages": 0],
        ]]]])
        let none = StubURLProtocol.json([:], status: 404)
        StubURLProtocol.handler = {
            ["/api/v1/tree": tree, "/api/v1/works": works][$0.url!.path] ?? none
        }
        online.reportSuccess()
        await s.load(force: true)
        await s.brokenCheck.running?.value
        XCTAssertTrue(s.canOffer("Other"), "damaged, downloaded")
        var part = leafRec("Other", ["p1.png", "p2.png"])
        part.cachedCount = 1
        s.offline?.testPut(part)
        XCTAssertFalse(s.canOffer("Other"), "damaged, one page of two")
        s.offline = offlineStore()
        XCTAssertFalse(s.canOffer("Other"), "damaged")
        XCTAssertTrue(s.canOffer("Long"))
    }

    /// The pictures at the top of the library are no node of the tree: they
    /// can be led back to whenever the shelf's tile would open them, and are
    /// called what it is.
    func testThePicturesAtTheTopAreOfferedAsTheirTileIs() async {
        let picture: [String: Any] = ["name": "p1.png", "type": "image"]
        let book: [String: Any] = ["name": "Long", "type": "folder", "children": [picture]]
        for (isOnline, hasPictures, isSaved, isOffered) in [
            (true, true, false, true), (false, true, false, false), (false, true, true, true),
            (true, false, false, false), (false, false, false, false),
            // Gone from the server, still on the device.
            (true, false, true, false), (false, false, true, true),
        ] {
            let what = "online \(isOnline), pictures \(hasPictures), saved \(isSaved)"
            let s = await loadedOfflineStore((hasPictures ? [picture] : []) + [book])
            XCTAssertEqual(s.tree.count, hasPictures ? 2 : 1)
            if isOnline { s.online?.reportSuccess() }
            XCTAssertEqual(s.online?.isOnline, isOnline)
            if isSaved { s.offline?.testPut(leafRec("")) }
            XCTAssertEqual(s.canOffer(""), isOffered, what)
            let hasTile = s.selfTiles(path: "").contains { $0.path.isEmpty }
            XCTAssertEqual(hasTile && !s.tileUnavailable(path: "", episodeLike: true), isOffered, what)
            XCTAssertEqual(WorkTitle.full("", in: s), "このフォルダを読む")

            // Online, and what is hidden is not known yet: that cannot be the
            // pictures, which keep their tile.
            let visibility = VisibilityStore(
                apiProvider: { nil },
                cacheDir: FileManager.default.temporaryDirectory
                    .appendingPathComponent("vis-\(UUID().uuidString)", isDirectory: true))
            s.visibility = visibility
            XCTAssertEqual(s.canOffer(""), isOffered, what)
            XCTAssertFalse(s.canOffer("Long"), what)
        }
    }

    // MARK: - Reader presentation pauses the poll (spec 7.1)

    /// A cover on screen stops the 3 s tree poll; dismissing resumes it —
    /// but only if the shell still wants polling (it went offline in
    /// between → stopPolling → resume must not restart it).
    func testPollingSuspendedWhileReaderPresented() {
        let s = LibraryStore(api: api())
        s.startPolling()                       // no online store → allowed
        XCTAssertTrue(s.isPolling)
        s.pollingSuspended = true
        XCTAssertFalse(s.isPolling, "reader on screen stops the poll")
        s.pollingSuspended = false
        XCTAssertTrue(s.isPolling, "dismiss resumes the requested poll")
        s.stopPolling()
        s.pollingSuspended = true
        s.pollingSuspended = false
        XCTAssertFalse(s.isPolling, "resume never restarts a stopped poll")
    }

    /// Online recovery while a reader is up requests the poll; it starts
    /// only once the cover goes away.
    func testStartPollingWhileSuspendedWaitsForResume() {
        let s = LibraryStore(api: api())
        s.pollingSuspended = true
        s.startPolling()
        XCTAssertFalse(s.isPolling)
        s.pollingSuspended = false
        XCTAssertTrue(s.isPolling)
        s.stopPolling()
        XCTAssertFalse(s.isPolling)
    }

    // MARK: - Pull to refresh

    /// Requests to the tree endpoint, in order.
    private func treeRequests() -> [URLRequest] {
        StubURLProtocol.requests.map(\.request)
            .filter { $0.url?.path == "/api/v1/tree" }
    }

    /// A pull on an idle store fetches the WHOLE tree again — never the
    /// `since` delta the poll sends.
    func testReloadForcesFullTreeFetch() async {
        let env = StubURLProtocol.json(envelope(1))
        StubURLProtocol.handler = { _ in env }
        let s = LibraryStore(api: api())
        await s.load()
        await s.load()      // the poll: a delta
        await s.reload()
        let trees = treeRequests()
        XCTAssertEqual(trees.count, 3)
        XCTAssertEqual(trees[1].url?.query?.contains("since=1"), true, "poll sends the delta")
        XCTAssertFalse(trees[2].url?.query?.contains("since") ?? false,
                       "pull asks for the whole tree")
        XCTAssertFalse(s.loading)
    }

    /// A pull asks the server to scan the library first — a work added a
    /// moment ago is not in the tree it already has — and fetches the tree
    /// also when the scan is refused.
    func testReloadAsksForARescanFirst() async {
        let env = StubURLProtocol.json(envelope(1))
        for status in [200, 500] {
            StubURLProtocol.reset()
            StubURLProtocol.handler = { req in
                req.url?.path == "/api/v1/index/refresh"
                    ? StubURLProtocol.json(["status": "ok"], status: status) : env
            }
            let s = LibraryStore(api: api())
            await s.reload()
            XCTAssertEqual(StubURLProtocol.requests.compactMap(\.request.url?.path),
                           ["/api/v1/index/refresh", "/api/v1/tree"], "HTTP \(status)")
            XCTAssertFalse(s.tree.isEmpty)
            XCTAssertNil(s.error)
        }
    }

    /// What came of the rescan is told: the tree that is fetched after it is
    /// the old one when there was none, and looks like an answer.
    func testReloadTellsWhatCameOfTheRescan() async {
        let env = StubURLProtocol.json(envelope(1))
        func reload(rescan: Int?, tree: Int = 200) async -> LibraryStore.Rescan {
            StubURLProtocol.reset()
            StubURLProtocol.isUnanswered = {
                rescan == nil && $0.url?.path == "/api/v1/index/refresh"
            }
            StubURLProtocol.handler = { req in
                if req.url?.path == "/api/v1/index/refresh" {
                    return StubURLProtocol.json(["status": "ok"], status: rescan ?? 0)
                }
                return tree == 200 ? env : .init(status: tree, body: Data())
            }
            return await LibraryStore(api: api()).reload()
        }
        var got = await reload(rescan: 200)
        XCTAssertEqual(got, .done)
        got = await reload(rescan: 500)
        XCTAssertEqual(got, .failed("サーバーエラー (HTTP 500)"))
        got = await reload(rescan: nil)
        XCTAssertEqual(got, .goesOn, "no answer in time, but the server is there")
        for status in [504, 524] {
            got = await reload(rescan: status)
            XCTAssertEqual(got, .goesOn, "a proxy did not wait longer: HTTP \(status)")
        }
        for rescan in [200, nil] {
            got = await reload(rescan: rescan, tree: 503)
            XCTAssertEqual(got, .failed("サーバーエラー (HTTP 503)"), "the server is not there")
        }
        StubURLProtocol.reset()
        StubURLProtocol.failWith = .cannotConnectToHost
        got = await LibraryStore(api: api()).reload()
        guard case .failed = got else { return XCTFail("\(got)") }
    }

    /// The 3 s poll mostly learns nothing new, and then nothing is told: what
    /// is told redraws the shelf, and that makes the items of an open
    /// long-press menu anew under the finger.
    func testAPollThatLearnsNothingRedrawsNothing() async throws {
        let answers = OSAllocatedUnfairLock(initialState: (tree: 200, seen: 200, roots: ["Secret"]))
        let tree = StubURLProtocol.json(envelope(1))
        StubURLProtocol.handler = { request in
            let now = answers.withLock { $0 }
            guard request.url?.path == "/api/v1/tree" else {
                return StubURLProtocol.json(
                    ["owner": "o", "revision": now.roots.count, "hiddenRoots": now.roots],
                    status: now.seen)
            }
            return now.tree == 200 ? tree : .init(status: now.tree, body: Data())
        }
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cache) }
        let api = api()
        let visibility = VisibilityStore(apiProvider: { api }, cacheDir: cache)
        let s = LibraryStore(api: api)
        s.visibility = visibility
        var told: [String] = []
        let watches = [s.objectWillChange.sink { told.append("library") },
                       visibility.objectWillChange.sink { told.append("visibility") }]
        defer { watches.forEach { $0.cancel() } }
        func poll() async -> Set<String> {
            told = []
            await s.load()
            // The one that `load` starts is joined or made up for.
            await visibility.refresh(afterChange: true)
            return Set(told)
        }

        var first = await poll()
        XCTAssertEqual(first, ["library", "visibility"], "the first answers")
        XCTAssertFalse(s.tree.isEmpty)
        XCTAssertEqual(visibility.status, .ready)

        for (tree, seen) in [(304, 200), (500, 500), (503, 401)] {
            answers.withLock { ($0.tree, $0.seen) = (tree, seen) }
            first = await poll()
            XCTAssertEqual(first.isEmpty, tree == 304, "\(tree) \(seen): the first time")
            let asked = StubURLProtocol.requests.count
            for _ in 0..<2 {
                let again = await poll()
                XCTAssertEqual(again, [], "\(tree) \(seen): and again")
            }
            XCTAssertGreaterThanOrEqual(StubURLProtocol.requests.count, asked + 4)
        }

        answers.withLock { ($0.tree, $0.seen, $0.roots) = (304, 200, ["Secret", "Other"]) }
        let changed = await poll()
        XCTAssertEqual(changed, ["library", "visibility"], "the errors are over, another is hidden")
        XCTAssertNil(s.error)
        XCTAssertTrue(visibility.isHidden("Other"))
        // The other spelling of a name is another folder.
        for name in ["\u{304C}", "\u{304B}\u{3099}"] {
            answers.withLock { $0.roots = [name] }
            let spelled = await poll()
            XCTAssertEqual(spelled, ["visibility"])
            XCTAssertEqual(visibility.hiddenRoots.first.map { Array($0.utf8) }, Array(name.utf8))
        }
    }

    /// While there is no tree, that one is on its way does show, and that it
    /// is over: with an empty library nothing else says so.
    func testLoadingIsToldWhileThereIsNoTree() async {
        let status = OSAllocatedUnfairLock(initialState: 500)
        let empty = StubURLProtocol.json(["kind": "tree", "generation": 1, "nodes": [Any]()])
        StubURLProtocol.handler = { _ in
            let status = status.withLock { $0 }
            return status == 200 ? empty : .init(status: status, body: Data())
        }
        let s = LibraryStore(api: api())
        // Each one speaks before it is changed.
        var told: [Bool] = []
        let watch = s.objectWillChange.sink { told.append(s.loading) }
        defer { watch.cancel() }
        await s.load()
        XCTAssertEqual(told, [false, true, true], "it begins, the error, it is over")
        XCTAssertFalse(s.loading)

        status.withLock { $0 = 200 }
        await s.load()
        XCTAssertNil(s.error)
        status.withLock { $0 = 304 }
        told = []
        await s.load()
        XCTAssertEqual(told, [false, true], "it begins, it is over")
        XCTAssertFalse(s.loading)
    }

    /// Without a connection there is no server to ask for a scan: the pull
    /// tries the tree once instead of waiting out two timeouts. Should the
    /// server be back, it is asked after all.
    func testReloadOfflineAsksForARescanOnceTheServerAnswers() async {
        let s = await loadedOfflineStore(searchTreeJSON)
        StubURLProtocol.reset()
        StubURLProtocol.failWith = .cannotConnectToHost
        var rescan = await s.reload()
        XCTAssertEqual(rescan, .notAsked)
        XCTAssertEqual(StubURLProtocol.requests.compactMap(\.request.url?.path), ["/api/v1/tree"])

        StubURLProtocol.reset()
        let env = StubURLProtocol.json(envelope(1))
        StubURLProtocol.handler = { _ in env }
        rescan = await s.reload()
        XCTAssertEqual(rescan, .done)
        XCTAssertEqual(StubURLProtocol.requests.compactMap(\.request.url?.path),
                       ["/api/v1/tree", "/api/v1/index/refresh", "/api/v1/tree"])
    }

    /// A connection that was kept open may be gone when the app comes back to
    /// it: then the server never got the question.
    func testARescanIsAskedForAgainOnAConnectionThatWasLost() async {
        let env = StubURLProtocol.json(envelope(1))
        for losses in 1...2 {
            StubURLProtocol.reset()
            let asked = OSAllocatedUnfairLock(initialState: 0)
            StubURLProtocol.failure = { request in
                guard request.url?.path == "/api/v1/index/refresh" else { return nil }
                return asked.withLock { $0 += 1; return $0 <= losses } ? .networkConnectionLost : nil
            }
            StubURLProtocol.handler = { _ in env }
            let rescan = await LibraryStore(api: api()).reload()
            XCTAssertEqual(rescan, losses == 1 ? .done : .goesOn)
            XCTAssertEqual(asked.withLock { $0 }, 2)
        }
    }

    /// A pull while a load is in flight is not dropped (the plain
    /// `load()` guard would): it waits for the running load, then
    /// fetches once more — that load may have been sent before the change
    /// the user is pulling for — and the second answer wins.
    func testReloadDuringLoadWaitsThenFetchesAgain() async throws {
        let gate = ResponseGate()
        let first = StubURLProtocol.json(envelope(1))
        let second = StubURLProtocol.json(["kind": "tree", "generation": 2, "nodes": [
            ["name": "作品A", "type": "folder", "children": [["name": "p1.png", "type": "image"]]],
            ["name": "作品B", "type": "folder", "children": [["name": "p1.png", "type": "image"]]],
        ]])
        StubURLProtocol.asyncHandler = { req in
            guard req.url?.path == "/api/v1/tree" else {
                return StubURLProtocol.Response(status: 404, body: Data())
            }
            // The first tree request is held until the test opens the gate.
            if await gate.claimFirst() {
                await gate.wait()
                return first
            }
            return second
        }
        let s = LibraryStore(api: api())
        let poll = Task { await s.load() }
        var waited = 0
        while treeRequests().isEmpty, waited < 500 {
            try await Task.sleep(nanoseconds: 2_000_000)
            waited += 1
        }
        XCTAssertTrue(s.loading, "the first load is in flight")

        let pull = Task { await s.reload() }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(treeRequests().count, 1,
                       "the pull waits instead of stacking a second request")

        await gate.open()
        await poll.value
        _ = await pull.value
        XCTAssertEqual(treeRequests().count, 2, "the pull fetched again after the load")
        XCTAssertEqual(s.generation, 2)
        XCTAssertEqual(s.tree.map(\.name), ["作品A", "作品B"])
        XCTAssertFalse(s.loading)
    }

    /// The menu's 再読み込み (a server rescan) during a running load waits
    /// for it and then fetches the whole tree: before, its load returned at
    /// once and the rescanned tree waited for the next poll.
    func testRefreshDuringLoadWaitsThenFetchesTheWholeTree() async throws {
        let gate = ResponseGate()
        let first = StubURLProtocol.json(envelope(1))
        let second = StubURLProtocol.json(["kind": "tree", "generation": 2, "nodes": [
            ["name": "作品A", "type": "folder", "children": [["name": "p1.png", "type": "image"]]],
            ["name": "作品B", "type": "folder", "children": [["name": "p1.png", "type": "image"]]],
        ]])
        let ok = StubURLProtocol.json([:])
        StubURLProtocol.asyncHandler = { req in
            if req.url?.path == "/api/v1/index/refresh" { return ok }
            guard req.url?.path == "/api/v1/tree" else {
                return StubURLProtocol.Response(status: 404, body: Data())
            }
            if await gate.claimFirst() {
                await gate.wait()
                return first
            }
            return second
        }
        let s = LibraryStore(api: api())
        let poll = Task { await s.load() }
        var waited = 0
        while treeRequests().isEmpty, waited < 500 {
            try await Task.sleep(nanoseconds: 2_000_000)
            waited += 1
        }
        XCTAssertTrue(s.loading, "the poll's load is in flight")

        var menuDone = false
        let menu = Task { await s.reload(); menuDone = true }
        waited = 0
        while s.loadWaiterCountForTesting == 0, !menuDone, waited < 1500 {
            try await Task.sleep(nanoseconds: 2_000_000)
            waited += 1
        }
        XCTAssertFalse(menuDone, "the rescan's load must wait, not drop its fetch")

        await gate.open()
        await poll.value
        await menu.value
        let trees = treeRequests()
        XCTAssertEqual(trees.count, 2, "fetched again after the running load")
        XCTAssertFalse(trees.last?.url?.query?.contains("since") ?? false,
                       "the whole tree, not a delta")
        XCTAssertEqual(s.generation, 2)
        XCTAssertEqual(s.tree.map(\.name), ["作品A", "作品B"])
        XCTAssertFalse(s.loading)
    }

    // MARK: - Local folder-name search (spec 7.4)

    /// Series/vol1, Series/vol2, Other, and a name written with a
    /// decomposed "が" (か + U+3099) the way macOS file names arrive.
    nonisolated private var searchTreeJSON: [[String: Any]] {
        [
            ["name": "Series", "type": "folder", "children": [
                ["name": "vol1", "type": "folder", "children":
                    [["name": "p.jpg", "type": "image"]]],
                ["name": "vol2", "type": "folder", "children":
                    [["name": "p.jpg", "type": "image"]]]]],
            ["name": "Other", "type": "folder", "children":
                [["name": "p.jpg", "type": "image"]]],
            ["name": "か\u{3099}っこう", "type": "folder", "children":
                [["name": "p.jpg", "type": "image"]]],
        ]
    }

    /// No online store attached → online browse rules (no download gate).
    private func loadedOnlineStore(_ nodes: [[String: Any]]) async -> LibraryStore {
        StubURLProtocol.handler = { _ in
            StubURLProtocol.json(["kind": "tree", "nodes": nodes, "generation": 1])
        }
        let s = LibraryStore(api: api())
        await s.load()
        return s
    }

    /// Case-insensitive, tree order, with the ancestor chain a drill
    /// needs to rebuild the navigation stack.
    func testFolderMatchesCaseInsensitiveWithChain() async {
        let s = await loadedOnlineStore(searchTreeJSON)
        let hits = s.folderMatches("VOL")
        XCTAssertEqual(hits.map(\.path), ["Series/vol1", "Series/vol2"])
        XCTAssertEqual(hits.first?.chain, ["Series"])
        XCTAssertEqual(s.folderMatches("series").map(\.path), ["Series"])
        XCTAssertEqual(s.folderMatches("series").first?.chain, [])
        XCTAssertTrue(s.folderMatches("zzqx").isEmpty)
        XCTAssertTrue(s.folderMatches("   ").isEmpty, "blank query matches nothing")
    }

    /// A precomposed query finds a decomposed (NFD) folder name.
    func testFolderMatchesNormalizesToNFC() async {
        let s = await loadedOnlineStore(searchTreeJSON)
        XCTAssertEqual(s.folderMatches("がっこう").count, 1)
        XCTAssertEqual(s.folderMatches("がっ").count, 1)
    }

    /// The cap applies in tree order.
    func testFolderMatchesLimit() async {
        let s = await loadedOnlineStore(searchTreeJSON)
        XCTAssertEqual(s.folderMatches("o", limit: 2).map(\.path),
                       ["Series/vol1", "Series/vol2"])
    }

    /// Offline the search obeys the download filter: only branches that
    /// hold a download are offered (anything else could not be read).
    func testFolderMatchesOfflineOnlyDownloadedBranches() async {
        let s = await loadedOfflineStore(searchTreeJSON)
        s.offline?.testPut(leafRec("Series/vol1"))
        XCTAssertEqual(s.folderMatches("vol").map(\.path), ["Series/vol1"])
        XCTAssertEqual(s.folderMatches("series").map(\.path), ["Series"])
        XCTAssertTrue(s.folderMatches("Other").isEmpty)
    }

    /// Hidden roots stay out of local results (fail-closed snapshot).
    func testFolderMatchesSkipHiddenRoots() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vis-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: [
            "v": 1, "owner": "o", "revision": 1, "hiddenRoots": ["Series"],
        ]).write(to: dir.appendingPathComponent("o.json"))
        try "o".write(to: dir.appendingPathComponent("last-owner.txt"),
                      atomically: true, encoding: .utf8)
        let s = await loadedOnlineStore(searchTreeJSON)
        s.visibility = VisibilityStore(apiProvider: { nil }, cacheDir: dir)
        XCTAssertTrue(s.folderMatches("vol").isEmpty,
                      "descendants of a hidden root never surface")
        XCTAssertEqual(s.folderMatches("other").map(\.path), ["Other"])
    }

    /// A folder hidden after the search ran (the snapshot landed, another
    /// device hid it) leaves the results on the next render: the matches
    /// are judged again there, like the server's hits.
    func testFolderNameResultsFollowTheHiddenRoots() async {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vis-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let vis = VisibilityStore(apiProvider: { nil }, cacheDir: dir)
        vis.testApply(owner: "o", revision: 1, roots: [])
        let s = await loadedOnlineStore(searchTreeJSON)
        s.visibility = vis
        let matches = s.folderMatches("vol")
        func shown() -> [String] {
            SearchResultsView.localItems(matches, besides: [], in: s).map(\.path)
        }
        XCTAssertFalse(matches.isEmpty)
        XCTAssertEqual(shown(), matches.map(\.path))

        vis.testApply(owner: "o", revision: 2, roots: ["Series"])
        XCTAssertFalse(shown().contains { $0.hasPrefix("Series") })
        vis.showAll = true
        XCTAssertEqual(shown(), matches.map(\.path), "全表示 lists them")
    }

    /// The chips are judged before a match counts toward the limit: the
    /// only folder carrying the artist is the 150th name match, and the
    /// first 100 then filtered (the earlier order) lost it.
    func testFolderMatchesJudgeChipsBeforeTheLimit() async {
        var nodes: [[String: Any]] = (0..<149).map { i in
            ["name": String(format: "vol%03d", i), "type": "folder",
             "children": [["name": "p.jpg", "type": "image"]]]
        }
        nodes.append(["name": "vol149", "type": "folder",
                      "subtree_facets": ["artists": ["Hokusai"], "tags": [String]()],
                      "children": [["name": "p.jpg", "type": "image"]]])
        let s = await loadedOnlineStore(nodes)
        XCTAssertEqual(s.folderMatches("vol").count, 100, "without chips: the first 100")
        XCTAssertEqual(s.folderMatches("vol", artists: ["hokusai"]).map(\.path), ["vol149"])
        XCTAssertTrue(s.folderMatches("vol", artists: ["hiroshige"]).isEmpty)
    }

    // MARK: - Volumes that cannot be opened

    private func broken(_ s: LibraryStore) -> [String] {
        BrokenVolumes.candidates(in: s.tree).filter { s.isBroken($0) }
    }

    /// Of four empty archives only the one that both answers call damaged
    /// counts. A hidden one is asked about in 全表示 alone.
    func testBrokenVolumesAreConfirmedByTheServer() async {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vis-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let vis = VisibilityStore(apiProvider: { nil }, cacheDir: dir)
        vis.testApply(owner: "o", revision: 1, roots: ["H"])
        StubLibrary(
            tree: ["S/A.zip", "S/B.zip", "S/C.zip", "S/D.zip", "H/E.zip"].map { ($0, 0) },
            works: ["S/A.zip": 0, "S/B.zip": 0, "S/C.zip": 0],
            hidden: ["H/E.zip": 0],
            book: ["S/B.zip": 503, "S/C.zip": 200]).serve()
        let s = LibraryStore(api: api())
        s.visibility = vis
        await s.loadAndCheck()
        XCTAssertEqual(broken(s), ["S/A.zip"])
        XCTAssertEqual(StubLibrary.hits("api/v1/book", "path", "S/A.zip"), 1)
        XCTAssertEqual(StubLibrary.hits("api/v1/book", "path", "S/D.zip"), 0)
        XCTAssertEqual(StubLibrary.hits("api/v1/book", "path", "H/E.zip"), 0)
        XCTAssertEqual(StubLibrary.hits("api/v1/works", "hidden", "only"), 0)

        vis.showAll = true
        await s.brokenCheck.running?.value
        XCTAssertEqual(broken(s), ["S/A.zip", "H/E.zip"])

        // Back in normal mode nothing is asked about it.
        let asked = StubURLProtocol.requests.count
        vis.showAll = false
        await settle()
        XCTAssertEqual(StubURLProtocol.requests.count, asked)
        await s.loadAndCheck()
        XCTAssertEqual(StubLibrary.hits("api/v1/book", "path", "H/E.zip"), 1)
        XCTAssertEqual(StubLibrary.hits("api/v1/works", "hidden", "only"), 1)
    }

    func testNoAnswerNeverMarksAVolumeBroken() async {
        let s = LibraryStore(api: api())
        var stub = StubLibrary.shelf(["S/A.zip", "S/B.zip"], broken: ["S/A.zip"])
        for status in [404, 500] {
            stub.worksStatus = status
            stub.serve()
            await s.loadAndCheck()
            XCTAssertEqual(broken(s), [], "\(status)")
        }
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/works"), 2)
        StubURLProtocol.failWith = .notConnectedToInternet
        await s.loadAfterRecovery()
        await s.brokenCheck.running?.value
        XCTAssertEqual(broken(s), [], "no answer")
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/works"), 3)
        StubURLProtocol.failWith = nil

        // What is known stays while nobody answers, and goes with an answer.
        stub.worksStatus = 200
        stub.serve()
        await s.loadAndCheck()
        XCTAssertEqual(broken(s), ["S/A.zip"])
        StubURLProtocol.failWith = .notConnectedToInternet
        await s.loadAfterRecovery()
        await s.brokenCheck.running?.value
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/works"), 5)
        XCTAssertEqual(broken(s), ["S/A.zip"])
        StubURLProtocol.failWith = nil
        stub.book = ["S/A.zip": 503]
        stub.serve()
        await s.loadAndCheck()
        XCTAssertEqual(broken(s), [])

        // Nothing looks broken: nothing to ask.
        StubURLProtocol.requests = []
        StubLibrary.shelf(["S/A.zip", "S/B.zip"], broken: []).serve()
        await s.loadAndCheck()
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/tree"), 1)
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/works"), 0)
    }

    /// The list of works comes, the volume's own answer does not.
    func testAnUnansweredVolumeStaysAsItWas() async {
        var stub = StubLibrary.shelf(["S/A.zip", "S/B.zip"], broken: ["S/A.zip", "S/B.zip"])
        stub.serve()
        let s = LibraryStore(api: api())
        StubURLProtocol.isUnanswered = { $0.url?.path == "/api/v1/book" }
        await s.loadAndCheck()
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/works"), 1)
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/book"), 1)
        XCTAssertEqual(broken(s), [])

        StubURLProtocol.isUnanswered = nil
        stub.book = ["S/B.zip": 503]
        stub.serve()
        await s.loadAndCheck()
        XCTAssertEqual(broken(s), ["S/A.zip"])

        let asked = StubURLProtocol.hits(path: "api/v1/book")
        StubURLProtocol.isUnanswered = { $0.url?.path == "/api/v1/book" }
        await s.loadAndCheck()
        XCTAssertGreaterThan(StubURLProtocol.hits(path: "api/v1/book"), asked)
        XCTAssertEqual(broken(s), ["S/A.zip"])
    }

    /// 全表示, and only the list of hidden works does not come: nothing is
    /// learnt about a hidden volume, one way or the other.
    func testAnUnansweredHiddenListLeavesHiddenVolumesAsTheyWere() async {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vis-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let vis = VisibilityStore(apiProvider: { nil }, cacheDir: dir)
        vis.testApply(owner: "o", revision: 1, roots: ["H"])
        vis.showAll = true
        StubLibrary(tree: [("S/A.zip", 0), ("H/E.zip", 0)], works: ["S/A.zip": 0],
                    hidden: ["H/E.zip": 0]).serve()
        let s = LibraryStore(api: api())
        s.visibility = vis
        let unanswered: (URLRequest) -> Bool = { $0.url?.query == "hidden=only" }
        StubURLProtocol.isUnanswered = unanswered
        await s.loadAndCheck()
        XCTAssertEqual(StubLibrary.hits("api/v1/works", "hidden", "only"), 1)
        XCTAssertEqual(broken(s), ["S/A.zip"])

        StubURLProtocol.isUnanswered = nil
        await s.loadAndCheck()
        XCTAssertEqual(broken(s), ["S/A.zip", "H/E.zip"])

        StubURLProtocol.isUnanswered = unanswered
        await s.loadAndCheck()
        XCTAssertEqual(StubLibrary.hits("api/v1/works", "hidden", "only"), 3)
        XCTAssertEqual(broken(s), ["S/A.zip", "H/E.zip"])
    }

    /// The level is on screen when the verdict comes: it is told to draw
    /// again.
    func testALateVerdictIsAnnounced() async {
        let gate = AsyncGate()
        StubLibrary.shelf(["S/A.zip", "S/B.zip"], broken: ["S/A.zip"])
            .serve(holdingBookUntil: gate)
        let s = LibraryStore(api: api())
        await s.load()
        let isAsked = await eventually { StubURLProtocol.hits(path: "api/v1/book") == 1 }
        XCTAssertTrue(isAsked)
        XCTAssertEqual(broken(s), [])
        var changes = 0
        let watch = s.objectWillChange.sink { changes += 1 }
        defer { watch.cancel() }
        await settle()
        XCTAssertEqual(changes, 0)

        gate.resume()
        await s.brokenCheck.running?.value
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(broken(s), ["S/A.zip"])
    }

    func testABrokenVolumeRecoversWithTheTree() async {
        let volumes = ["S/A.zip", "S/B.zip"]
        let damaged = StubLibrary.shelf(volumes, broken: ["S/A.zip"])
        damaged.serve()
        let s = LibraryStore(api: api())
        await s.loadAndCheck()
        XCTAssertEqual(broken(s), ["S/A.zip"])

        // Its pages are in the tree: no longer broken, without asking.
        var mended = damaged
        mended.tree = [("S/A.zip", 3), ("S/B.zip", 2)]
        mended.serve()
        await s.load()
        XCTAssertFalse(s.isBroken("S/A.zip"))
        await s.brokenCheck.running?.value

        damaged.serve()
        await s.loadAndCheck()
        XCTAssertEqual(broken(s), ["S/A.zip"])

        // Its pages are in the list of works only, the tree is behind.
        var listed = damaged
        listed.works["S/A.zip"] = 3
        listed.serve()
        await s.loadAndCheck()
        XCTAssertEqual(broken(s), [])
    }

    func testABrokenVolumeIsListedButNotCounted() async {
        let volumes = ["S/第1巻.zip", "S/第2巻.zip", "S/第3巻.zip"]
        StubLibrary.shelf(volumes, broken: ["S/第2巻.zip"]).serve()
        let s = LibraryStore(api: api())
        await s.loadAndCheck()
        XCTAssertTrue(s.isBroken("S/第2巻.zip"))
        XCTAssertEqual(s.levelFolders(path: "S").map(\.path), volumes)
        let tiles = s.levelItems(path: "S", sort: .title)
        XCTAssertEqual(tiles.map(\.path), volumes)
        XCTAssertEqual(tiles.map(\.isBroken), [false, true, false])
        let counted = LibraryStore.volumes(in: s.levelFolders(path: "S")).map(\.path)
        XCTAssertEqual(counted, ["S/第1巻.zip", "S/第3巻.zip"])
        let finished = ReadingProgressStore.Entry(page: 1, total: 2, ts: 1, title: nil,
                                                  lastVisible: nil)
        XCTAssertEqual(SeriesHeader.primary(works: counted, leaves: s.leafPaths(under: "S"),
                                            entry: { $0 == "S/第1巻.zip" ? finished : nil }),
                       .next(path: "S/第3巻.zip"))

        // Offline it stays among the volumes of a series with a download,
        // and one that is on the device itself is not broken there.
        s.offline = offlineStore()
        s.online = OnlineStatusStore(apiProvider: { nil })
        s.offline?.testPut(leafRec("S/第1巻.zip"))
        XCTAssertEqual(s.levelFolders(path: "S").map(\.path), volumes)
        s.offline?.testPut(leafRec("S/第2巻.zip"))
        XCTAssertFalse(s.isBroken("S/第2巻.zip"))
    }

    /// S holds A, a broken B, a hidden C, and D.
    func testReadingOrderFollowsTheLibrary() async {
        StubLibrary(tree: [("S/A", 2), ("S/B", 0), ("S/C", 2), ("S/D", 2)],
                    works: ["S/A": 2, "S/B": 0, "S/D": 2]).serve()
        let s = LibraryStore(api: api())
        s.visibility = visibilityStore(hiding: ["S/C"])
        await s.loadAndCheck()
        XCTAssertTrue(s.isBroken("S/B"))
        func paths() -> [String] { s.readingOrder(for: "S/A").chapters.map(\.fullPath) }
        func skipped(_ from: String, _ to: String) -> [String] {
            s.readingOrder(for: "S/A").skipped(between: from, and: to)
        }
        XCTAssertEqual(paths(), ["S/A", "S/D"])
        XCTAssertEqual(skipped("S/A", "S/D"), ["B"])

        s.visibility?.showAll = true
        XCTAssertEqual(paths(), ["S/A", "S/C", "S/D"])
        XCTAssertEqual(skipped("S/A", "S/C"), ["B"])
        XCTAssertEqual(skipped("S/C", "S/D"), [])

        // Offline, with no list of hidden folders kept: only then is C
        // taken for visible. What is not on the device stays in the order.
        s.visibility = VisibilityStore(apiProvider: { nil }, cacheDir:
            FileManager.default.temporaryDirectory
                .appendingPathComponent("vis-\(UUID().uuidString)", isDirectory: true))
        XCTAssertEqual(paths(), ["S/A"], "online the list may still come")
        s.offline = offlineStore()
        s.online = OnlineStatusStore(apiProvider: { nil })
        s.offline?.testPut(leafRec("S/A"))
        XCTAssertEqual(paths(), ["S/A", "S/C", "S/D"])
        XCTAssertEqual(skipped("S/A", "S/C"), ["B"])
    }

    func testSearchResultsCarryTheBrokenMark() async {
        let volumes = ["S/第1巻.zip", "S/第2巻.zip", "S/第3巻.zip"]
        StubLibrary.shelf(volumes, broken: ["S/第2巻.zip"]).serve()
        let s = LibraryStore(api: api())
        await s.loadAndCheck()
        let items = SearchResultsView.localItems(s.folderMatches("第"), besides: [], in: s)
        XCTAssertEqual(items.map(\.path), volumes)
        XCTAssertEqual(items.map(\.isBroken), [false, true, false])
    }

    // MARK: - Readings and order

    private func leaf(_ name: String) -> [String: Any] {
        ["name": name, "type": "folder", "children": [["name": "p.jpg", "type": "image"]]]
    }

    private func shelf(_ name: String, _ children: [[String: Any]]) -> [String: Any] {
        ["name": name, "type": "folder", "children": children]
    }

    private func visibilityStore(hiding roots: [String]) -> VisibilityStore {
        let vis = VisibilityStore(apiProvider: { nil }, cacheDir:
            FileManager.default.temporaryDirectory
                .appendingPathComponent("vis-\(UUID().uuidString)", isDirectory: true))
        vis.testApply(owner: "o", revision: 1, roots: roots)
        return vis
    }

    /// The names of `s` can be found by their reading.
    private func readingsAreIn(_ s: LibraryStore, _ name: String = "潮風の町",
                               _ typed: String = "しおかぜ") async -> Bool {
        _ = s.folderMatches(typed)      // builds the browse surface
        return await eventually { s.titles.index.matches(name, .init(typed)) }
    }

    func testLevelFilterFindsByReading() async {
        let s = await loadedOnlineStore([shelf("a", [
            shelf("潮風の町", [leaf("1")]), shelf("灯台", [leaf("1")])])])
        let ready = await readingsAreIn(s)
        XCTAssertTrue(ready)
        func found(_ typed: String) -> [String] {
            s.levelItems(path: "a", query: typed, sort: .title).map(\.path)
        }
        for typed in ["しおかぜ", "shiokaze", "シオカセ", "潮風"] {
            XCTAssertEqual(found(typed), ["a/潮風の町"], typed)
        }
        XCTAssertEqual(found("a/"), ["a/潮風の町", "a/灯台"], "the path is searched too")
        XCTAssertEqual(found("zzqx"), [])
        XCTAssertEqual(found(" "), ["a/潮風の町", "a/灯台"], "a blank filter is none")
    }

    /// A reading finds nothing the browse levels do not show.
    func testReadingMatchesObeyTheGates() async {
        let nodes = [shelf("潮風の町", [leaf("1")]), leaf("灯台")]
        let s = await loadedOnlineStore(nodes)
        let vis = visibilityStore(hiding: ["潮風の町"])
        s.visibility = vis
        let ready = await readingsAreIn(s)
        XCTAssertTrue(ready)
        XCTAssertEqual(s.folderMatches("しおかぜ").count, 0, "hidden")
        XCTAssertEqual(s.levelItems(path: "", query: "しおかぜ", sort: .title).count, 0)
        XCTAssertEqual(s.levelItems(path: "", sort: .title).map(\.path), ["灯台"])
        vis.showAll = true
        XCTAssertEqual(s.folderMatches("しおかぜ").map(\.path), ["潮風の町"])
        XCTAssertEqual(s.levelItems(path: "", query: "しおかぜ", sort: .title).map(\.path), ["潮風の町"])

        let offline = await loadedOfflineStore(nodes)
        offline.offline?.testPut(leafRec("灯台"))
        let readyOffline = await readingsAreIn(offline)
        XCTAssertTrue(readyOffline)
        XCTAssertEqual(offline.folderMatches("しおかぜ").count, 0, "not on the device")
        XCTAssertEqual(offline.folderMatches("とうだい").map(\.path), ["灯台"])
        offline.offline?.testPut(leafRec("潮風の町/1"))
        XCTAssertEqual(offline.folderMatches("しおかぜ").map(\.path), ["潮風の町"])
    }

    /// An order by arrival over `added` (path of a book → its time).
    private func order(_ s: LibraryStore, byArrival added: [String: Int]) async -> ArrivalDates {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("works-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let works = KeptWorks(scopeProvider: { "order" }, root: root)
        await works.keep(WorksListing(works: added.map { path, time in
            .init(id: path, title: path, books: [.init(path: path, label: path, pages: 1, added: time)])
        }), tag: nil)
        let vis = visibilityStore(hiding: [])
        let arrivals = ArrivalDates(apiProvider: { nil }, works: works, isWanted: { true },
                                    isListed: { _ in true }, showAll: vis.$showAll)
        s.arrivals = arrivals
        return arrivals
    }

    private func positions(_ ts: [String: Int]) -> ServerPathMap<ReadingProgressStore.Entry> {
        var map: ServerPathMap<ReadingProgressStore.Entry> = [:]
        for (path, ts) in ts { map[path] = .init(page: 1, total: 3, ts: ts) }
        return map
    }

    func testSelfTileStaysLastInEveryOrder() async {
        // Loose pages at the top, and a folder with pages and a subfolder.
        let page: [String: Any] = ["name": "p.jpg", "type": "image"]
        let s = await loadedOnlineStore([page, shelf("わに", [page, leaf("1")]), leaf("あめ"),
                                         shelf("棚", [shelf("二", [page, leaf("1")]), shelf("一", [leaf("1")])])])
        let ready = await readingsAreIn(s, "棚", "たな")
        XCTAssertTrue(ready)
        _ = await order(s, byArrival: ["わに/1": 9, "あめ": 5, "棚/一/1": 1])
        let read = positions(["わに/1": 100, "あめ": 300])
        for (sort, folders) in [(BrowseSort.title, ["あめ", "棚", "わに"]),
                                (.added, ["わに", "あめ", "棚"]), (.read, ["あめ", "わに", "棚"])] {
            let items = s.levelItems(path: "", sort: sort, positions: read)
            XCTAssertEqual(items.map(\.path), folders + [""], "\(sort)")
            XCTAssertEqual(items.last?.kind, .selfTile)
            let below = s.levelItems(path: "棚", sort: sort, positions: read)
            XCTAssertEqual(below.map(\.kind), [.folder, .folder, .selfTile], "\(sort)")
            XCTAssertEqual(below.last?.path, "棚/二")
        }
    }

    /// Volumes stay in the order they are read, whatever is chosen.
    func testVolumeLevelsKeepTheServerOrder() async {
        let s = await loadedOnlineStore([shelf("作品", [leaf("第二話"), leaf("第十話")]),
                                         leaf("第二話"), leaf("第十話")])
        let ready = await readingsAreIn(s, "作品", "さくひん")
        XCTAssertTrue(ready)
        _ = await order(s, byArrival: ["作品/第二話": 1, "作品/第十話": 2, "第十話": 3, "第二話": 1])
        let read = positions(["作品/第二話": 1, "作品/第十話": 2])
        for sort in BrowseSort.allCases {
            XCTAssertEqual(s.levelItems(path: "作品", sort: sort, positions: read).map(\.path),
                           ["作品/第二話", "作品/第十話"], "\(sort)")
        }
        // At the top the same names are works like any other.
        XCTAssertEqual(s.levelItems(path: "", sort: .added).map(\.path), ["第十話", "作品", "第二話"])
    }

    /// だい is in the reading of every 第N巻: those must not use up the
    /// limit before the names that have it as written.
    func testReadingMatchesLeaveRoomForWrittenOnes() async {
        let s = await loadedOnlineStore([shelf("棚", (1...5).map { leaf("第\($0)巻") }),
                                         leaf("だいすき"), leaf("灯台"), leaf("まだいる")])
        let ready = await readingsAreIn(s, "第1巻", "だい")
        XCTAssertTrue(ready)
        func found(_ typed: String, _ limit: Int) -> [String] {
            s.folderMatches(typed, limit: limit).map(\.path)
        }
        XCTAssertEqual(found("だい", 1), ["だいすき"])
        XCTAssertEqual(found("だい", 2), ["だいすき", "まだいる"])
        // What is left goes to the readings, and all is in tree order.
        XCTAssertEqual(found("だい", 4), ["棚/第1巻", "棚/第2巻", "だいすき", "まだいる"])
        XCTAssertEqual(found("だい", 100), (1...5).map { "棚/第\($0)巻" } + ["だいすき", "灯台", "まだいる"])
    }

    /// A level is put in order when something its order depends on is new,
    /// not every time it is drawn.
    func testLevelsAreOrderedOnlyWhenSomethingIsNew() async {
        let nodes = [leaf("わに"), leaf("潮風の町"), leaf("あめ")]
        let s = await loadedOnlineStore(nodes)
        let vis = visibilityStore(hiding: [])
        s.visibility = vis
        let ready = await readingsAreIn(s)
        XCTAssertTrue(ready)
        func level(_ sort: BrowseSort, _ read: [String: Int] = [:], _ query: String = "") -> [String] {
            s.levelItems(path: "", query: query, sort: sort, positions: positions(read)).map(\.path)
        }
        XCTAssertEqual(level(.title), ["あめ", "潮風の町", "わに"])
        let count = s.orders.count
        // The poll that finds nothing new, a page saved, a filter typed.
        StubURLProtocol.handler = { _ in .init(status: 304, body: Data()) }
        await s.load()
        XCTAssertEqual(level(.title), ["あめ", "潮風の町", "わに"])
        XCTAssertEqual(level(.title, ["わに": 5]), ["あめ", "潮風の町", "わに"])
        XCTAssertEqual(level(.title, [:], "しおかぜ"), ["潮風の町"])
        XCTAssertEqual(s.orders.count, count)

        XCTAssertEqual(level(.read, ["わに": 5]), ["わに", "あめ", "潮風の町"])
        XCTAssertEqual(level(.read, ["わに": 5]), ["わに", "あめ", "潮風の町"])
        XCTAssertEqual(s.orders.count, count + 1)
        XCTAssertEqual(level(.read, ["わに": 5, "潮風の町": 6]), ["潮風の町", "わに", "あめ"])
        XCTAssertEqual(s.orders.count, count + 2)

        XCTAssertEqual(level(.title), ["あめ", "潮風の町", "わに"])
        vis.testApply(owner: "o", revision: 2, roots: ["潮風の町"])
        XCTAssertEqual(level(.title), ["あめ", "わに"])
        XCTAssertEqual(s.orders.count, count + 4)
    }

    /// The readings of the last run are in place from the first screen on;
    /// where there are none, the server's order stays until they are made.
    func testTitlesAreInOrderFromTheStart() async {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("readings-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let files = ScopedFiles(root: root)
        var nodes = [leaf("わに"), leaf("潮風の町"), leaf("あめ")]
        StubURLProtocol.handler = { _ in
            StubURLProtocol.json(["kind": "tree", "nodes": nodes, "generation": 1])
        }
        /// The next run of the app; its readings are made when `gate` opens.
        func launch(_ scope: String, _ gate: AsyncGate) -> LibraryStore {
            LibraryStore(api: api(), titles: TitleReadings(files: files, scope: scope) { names in
                await gate.wait()
                return TitleIndex(names)
            })
        }
        func level(_ s: LibraryStore) -> [String] {
            s.levelItems(path: "", sort: .title).map(\.path)
        }
        let server = ["わに", "潮風の町", "あめ"], read = ["あめ", "潮風の町", "わに"]

        let gate = AsyncGate(), first = launch("a", gate)
        await first.load()
        XCTAssertEqual(level(first), server)
        XCTAssertEqual(first.levelItems(path: "", sort: .read, positions: positions(["潮風の町": 1]))
            .map(\.path), ["潮風の町", "わに", "あめ"])
        await settle()
        XCTAssertEqual(level(first), server)
        gate.resume()
        let isInOrder = await eventually { level(first) == read }
        XCTAssertTrue(isInOrder)
        let isKept = await eventually { files.read(TitleIndex.self, from: "readings.json", scope: "a") != nil }
        XCTAssertTrue(isKept)

        // From the kept tree, before anything was asked or made.
        let held = AsyncGate(), second = launch("a", held)
        XCTAssertEqual(level(second), read)
        XCTAssertEqual(second.folderMatches("しおかぜ").map(\.path), ["潮風の町"])
        // A new name waits after the others until it was read.
        nodes = [leaf("わに"), leaf("海"), leaf("潮風の町"), leaf("あめ")]
        await second.load()
        XCTAssertEqual(level(second), read + ["海"])
        held.resume()
        let hasNew = await eventually { level(second) == ["あめ", "海", "潮風の町", "わに"] }
        XCTAssertTrue(hasNew)

        XCTAssertEqual(level(launch("b", AsyncGate())), ["わに", "海", "潮風の町", "あめ"],
                       "another account has its own")
    }

    // MARK: - Hierarchy helpers

    /// Parents come from the tree — a flattened root node ("A/B" as one
    /// name) has the root as parent; unknown paths split on "/".
    func testParentPathAndWorkKey() async {
        let tree: [[String: Any]] = [
            ["name": "Series", "type": "folder", "children": [
                ["name": "vol1", "type": "folder", "children":
                    [["name": "p.jpg", "type": "image"]]]]],
            ["name": "A/B", "type": "folder", "children":
                [["name": "p.jpg", "type": "image"]]],
        ]
        let s = await loadedOnlineStore(tree)
        XCTAssertEqual(s.parentPath(of: "Series/vol1"), "Series")
        XCTAssertEqual(s.workKey(for: "Series/vol1"), "Series")
        XCTAssertEqual(s.parentPath(of: "A/B"), "", "flattened root node")
        XCTAssertEqual(s.workKey(for: "A/B"), "A/B")
        XCTAssertEqual(s.parentPath(of: "x/y/z"), "x/y", "unknown path splits")
    }

    // MARK: - Downloads grouping (spec 7.5)

    /// A hidden work stays hidden on the Downloads tab: in normal mode its
    /// leaves — and a download of it still in flight — are left out, by
    /// the same gate as the browse levels. The tab listed them with cover
    /// and title, rows `openWork` then refused. showAll lists them again.
    func testDownloadGroupsLeaveOutHiddenWorks() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vis-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: [
            "v": 1, "owner": "o", "revision": 1, "hiddenRoots": ["Series"],
        ]).write(to: dir.appendingPathComponent("o.json"))
        try "o".write(to: dir.appendingPathComponent("last-owner.txt"),
                      atomically: true, encoding: .utf8)
        let s = await loadedOnlineStore(searchTreeJSON)
        s.offline = OfflineStore(apiProvider: { nil }, root:
            FileManager.default.temporaryDirectory
                .appendingPathComponent("off-\(UUID().uuidString)", isDirectory: true))
        s.offline?.testPut(leafRec("Series/vol1"))
        s.offline?.testPut(leafRec("Other"))
        let visibility = VisibilityStore(apiProvider: { nil }, cacheDir: dir)
        s.visibility = visibility

        XCTAssertEqual(s.downloadGroups().map(\.key), ["Other"],
                       "a hidden series is not listed in normal mode")
        visibility.showAll = true
        XCTAssertEqual(Set(s.downloadGroups().map(\.key)), ["Series", "Other"],
                       "showAll lists it, so it can still be deleted")
    }

    /// Until the hidden roots are known (online, no snapshot) the count is
    /// what is on the device — the fail-closed gate hid every work, and
    /// Settings and the ⋯ menu read 0 works. The Downloads tab's list
    /// stays empty meanwhile (it shows 読込中… instead).
    func testDownloadSummaryCountsEverythingWhileHiddenRootsArePending() async {
        let s = await loadedOnlineStore(searchTreeJSON)
        s.offline = OfflineStore(apiProvider: { nil }, root:
            FileManager.default.temporaryDirectory
                .appendingPathComponent("off-\(UUID().uuidString)", isDirectory: true))
        s.offline?.testPut(leafRec("Series/vol1"))
        s.offline?.testPut(leafRec("Other"))
        let visibility = VisibilityStore(apiProvider: { nil }, cacheDir:
            FileManager.default.temporaryDirectory
                .appendingPathComponent("vis-\(UUID().uuidString)", isDirectory: true))
        s.visibility = visibility
        XCTAssertNotEqual(visibility.blockedState, .none, "no snapshot yet")
        XCTAssertTrue(s.downloadGroups().isEmpty, "the list waits for the judgment")
        XCTAssertEqual(s.downloadSummary(), DownloadGroup.Summary(works: 2, bytes: 2))
    }

    /// A delete waits for every download that writes into the work: its
    /// own, a leaf's under it (the tile's check saw only the path itself,
    /// so deleting a series under a running volume let the volume write a
    /// record back with its pages gone), an ancestor's, and one landing in it.
    func testDownloadTouchesTheWorkItWritesInto() {
        XCTAssertTrue(LibraryStore.download("S", touches: "S", landsIn: "S"))
        XCTAssertTrue(LibraryStore.download("S/vol2", touches: "S", landsIn: "S"))
        XCTAssertTrue(LibraryStore.download("S/vol2", touches: "S", landsIn: "Other"),
                      "a leaf under the work, whatever its group")
        XCTAssertTrue(LibraryStore.download("Lib", touches: "Lib/S", landsIn: "Lib/A"),
                      "an ancestor's download spans the work")
        XCTAssertFalse(LibraryStore.download("T/vol1", touches: "S", landsIn: "T"))
        XCTAssertFalse(LibraryStore.download("Series2", touches: "Series", landsIn: "Series2"),
                       "a sibling sharing the prefix is not under it")
    }

    /// The ⋯ menu, Settings and the Downloads tab heading show one count:
    /// works with saved pages (a 2-volume series is 1, not 2 leaf records),
    /// hidden works left out like the rows, a download still waiting for
    /// its first leaf not counted yet. They read 2 件 / 1 作品 / 1 作品.
    func testDownloadSummaryCountsWorksLikeTheDownloadsTab() async throws {
        let s = await loadedOnlineStore(searchTreeJSON)
        s.offline = OfflineStore(apiProvider: { nil }, root:
            FileManager.default.temporaryDirectory
                .appendingPathComponent("off-\(UUID().uuidString)", isDirectory: true))
        s.offline?.testPut(leafRec("Series/vol1"))
        s.offline?.testPut(leafRec("Series/vol2"))
        s.offline?.testPut(leafRec("Other"))

        XCTAssertEqual(s.downloadSummary(), DownloadGroup.Summary(works: 2, bytes: 3))
        XCTAssertEqual(s.downloadSummary(), DownloadGroup.summary(s.downloadGroups()))
        XCTAssertEqual(DownloadGroup.summary(DownloadGroup.build(
            records: [:], inFlight: ["New/ep1"], workKey: { $0 })).works, 0,
                       "an in-flight row with nothing saved is not counted")
    }

    /// One group per work: leaves summed and naturally ordered, newest
    /// download first, in-flight downloads without a record listed first.
    func testDownloadGroupsPerWork() {
        func rec(_ folder: String, pages: Int, cached: Int, bytes: Int64,
                 added: Int64) -> OfflineStore.LeafRecord {
            OfflineStore.LeafRecord(folder: folder, pageCount: pages,
                                    cachedCount: cached, bytes: bytes,
                                    thumb: "p00.jpg", names: [],
                                    addedAt: added, lastReadAt: added)
        }
        let records: ServerPathMap<OfflineStore.LeafRecord> = [
            "Series/vol10": rec("Series/vol10", pages: 10, cached: 10, bytes: 200, added: 5),
            "Series/vol2": rec("Series/vol2", pages: 10, cached: 4, bytes: 100, added: 3),
            "Other": rec("Other", pages: 5, cached: 5, bytes: 50, added: 9),
            "Gone": rec("Gone", pages: 5, cached: 0, bytes: 0, added: 99),
        ]
        let groups = DownloadGroup.build(records: records, inFlight: ["New/ep1"]) { leaf in
            leaf.split(separator: "/").count > 1
                ? leaf.split(separator: "/").dropLast().joined(separator: "/") : leaf
        }
        XCTAssertEqual(groups.map(\.key), ["New", "Other", "Series"],
                       "in-flight first, then newest; empty records skipped")
        let series = groups[2]
        XCTAssertEqual(series.leaves, ["Series/vol2", "Series/vol10"], "natural order")
        XCTAssertEqual(series.pageCount, 20)
        XCTAssertEqual(series.cachedCount, 14)
        XCTAssertEqual(series.bytes, 300)
        XCTAssertFalse(series.isComplete)
        XCTAssertEqual(series.fraction, 0.7, accuracy: 0.0001)
        XCTAssertEqual(series.coverLeaf, "Series/vol2")
        XCTAssertTrue(groups[1].isComplete)
        XCTAssertTrue(groups[0].leaves.isEmpty)
    }

    /// 完了 is for the whole work: with some volumes not downloaded the row
    /// says how many are there, although every page asked for is saved.
    func testDownloadGroupIsCompleteOnlyWithEveryVolume() {
        func rec(_ folder: String, cached: Int = 10) -> OfflineStore.LeafRecord {
            OfflineStore.LeafRecord(folder: folder, pageCount: 10, cachedCount: cached, bytes: 1,
                                    thumb: nil, names: [], addedAt: 1, lastReadAt: 1)
        }
        func group(_ records: [OfflineStore.LeafRecord], volumes: Int) -> DownloadGroup? {
            var map: ServerPathMap<OfflineStore.LeafRecord> = [:]
            for r in records { map[r.folder] = r }
            return DownloadGroup.build(
                records: map, inFlight: [], workKey: { _ in "S" },
                leaves: { _ in (1...volumes).map { "S/vol\($0)" } }).first
        }
        let two = group([rec("S/vol1"), rec("S/vol2")], volumes: 10)
        XCTAssertEqual(two?.isComplete, false)
        XCTAssertEqual(two?.stateText, "2/10 冊")
        XCTAssertEqual(group([rec("S/vol1"), rec("S/vol2", cached: 5)], volumes: 10)?.stateText,
                       "1/10 冊", "a volume counts when all of it is here")
        XCTAssertEqual(group([rec("S/vol1"), rec("S/vol2")], volumes: 2)?.stateText, "完了")
        XCTAssertEqual(group([rec("S/vol1"), rec("S/vol2", cached: 5)], volumes: 2)?.stateText,
                       "一部 75%")
    }

    /// The Downloads tab's groups know the volumes the tree lists.
    func testDownloadGroupsCountTheVolumesNotDownloaded() async {
        let s = await loadedOnlineStore(searchTreeJSON)
        s.offline = offlineStore()
        let volumes = s.leafPaths(under: "Series")
        XCTAssertGreaterThan(volumes.count, 1)
        s.offline?.testPut(leafRec(volumes[0]))
        XCTAssertEqual(s.downloadGroups().first?.missingLeaves, volumes.count - 1)
    }

    /// Only the group's own volumes count: a folder of extras inside the
    /// series is a group of its own, and loose images at the top of the
    /// library are not one of all its volumes. Both rows could never read
    /// 完了.
    func testDownloadGroupsCountOnlyTheirOwnVolumes() async {
        func folder(_ name: String, _ children: [[String: Any]]) -> [String: Any] {
            ["name": name, "type": "folder", "children": children]
        }
        let page: [String: Any] = ["name": "p.jpg", "type": "image"]
        let s = await loadedOnlineStore([
            folder("Series", [folder("vol1", [page]), folder("vol2", [page]),
                              folder("番外編", [folder("ex1", [page]), folder("ex2", [page])])]),
            page,
        ])
        s.offline = offlineStore()
        let leaves = s.leafPaths()
        XCTAssertTrue(leaves.contains(""), "the loose images are a leaf")
        XCTAssertEqual(leaves.count, 5)
        for leaf in leaves { s.offline?.testPut(leafRec(leaf)) }
        let groups = s.downloadGroups()
        XCTAssertEqual(Set(groups.map(\.key)), ["", "Series", "Series/番外編"])
        for group in groups {
            XCTAssertEqual(group.missingLeaves, 0, group.key)
            XCTAssertEqual(group.stateText, "完了", group.key)
        }
    }

    /// The question names the volume, not only the series it belongs to:
    /// one volume's delete read like the whole series'.
    func testDeleteQuestionNamesTheVolume() async {
        let s = await loadedOnlineStore(searchTreeJSON)
        let store = offlineStore()
        s.offline = store
        let volume = s.leafPaths(under: "Series")[0]
        let request = OfflineDeleteRequest.make(path: volume, leaves: [volume],
                                                offline: store, library: s)
        XCTAssertEqual(request.title, "Series " + volume.dropFirst("Series/".count))
        XCTAssertEqual(OfflineDeleteRequest.make(path: "Series", leaves: [volume],
                                                 offline: store, library: s).title, "Series")
    }

    /// A download started on a series tile below an author folder lands
    /// its records under the series (the leaves' work key). Its in-flight
    /// row must join that group instead of adding an empty row named
    /// after the author.
    func testInFlightSeriesDownloadJoinsItsLeavesGroup() {
        let records: ServerPathMap<OfflineStore.LeafRecord> = [
            "Author/Series/vol1": OfflineStore.LeafRecord(
                folder: "Author/Series/vol1", pageCount: 3, cachedCount: 3,
                bytes: 30, thumb: "p00.jpg", names: [], addedAt: 1, lastReadAt: 1),
        ]
        let parent: (String) -> String = { path in
            let parts = path.split(separator: "/")
            return parts.count > 1 ? parts.dropLast().joined(separator: "/") : path
        }
        let groups = DownloadGroup.build(
            records: records, inFlight: ["Author/Series"], workKey: parent,
            inFlightKey: { _ in "Author/Series" })
        XCTAssertEqual(groups.map(\.key), ["Author/Series"])
    }
}

/// ReadingProgressStore.syncWithServer is single-flight (spec 7.1):
/// boot, online recovery and every foreground ask for a merge; calls
/// that overlap join the running one instead of issuing parallel GETs.
@MainActor
final class ReadingProgressSyncSingleFlightTests: XCTestCase {
    private var sync: ProgressSync?

    override func setUp() async throws {
        StubURLProtocol.reset()
        for key in UserDefaults.standard.dictionaryRepresentation().keys
            where key.hasPrefix(ReadingProgressStore.storagePrefix) {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    override func tearDown() async throws {
        sync?.reset()
        sync = nil
        StubURLProtocol.reset()
    }

    private func pulls() -> Int {
        StubURLProtocol.requests.filter {
            $0.request.httpMethod == "GET"
                && $0.request.url?.path == "/api/v1/reading-positions"
        }.count
    }

    func testOverlappingSyncsShareOnePull() async {
        StubURLProtocol.asyncHandler = { _ in
            // Hold the GET so the second call surely overlaps the first.
            try? await Task.sleep(nanoseconds: 150_000_000)
            return StubURLProtocol.json(["positions": [
                ["folder": "A", "page": 2, "total": 9, "ts": 1234]]])
        }
        let sync = ProgressSync(api: StubURLProtocol.api())
        sync.sleep = { _ in }
        self.sync = sync
        let store = ReadingProgressStore()
        store.attach(sync)

        async let first: Void = store.syncWithServer()
        async let second: Void = store.syncWithServer()
        _ = await (first, second)
        XCTAssertEqual(pulls(), 1, "overlapping calls coalesce")
        XCTAssertEqual(store.entries["A"]?.page, 2, "both callers see the merge")

        // Once finished, the next call runs a fresh merge.
        await store.syncWithServer()
        XCTAssertEqual(pulls(), 2)
    }

    /// A server/account switch (a new transport attached) must not let the
    /// new server's sync join the previous server's merge still in flight:
    /// it runs a pull of its own.
    func testTransportSwitchStartsItsOwnMerge() async {
        StubURLProtocol.asyncHandler = { _ in
            try? await Task.sleep(nanoseconds: 300_000_000)
            return StubURLProtocol.json(["positions": [
                ["folder": "A", "page": 2, "total": 9, "ts": 1234]]])
        }
        let old = ProgressSync(api: StubURLProtocol.api())
        old.sleep = { _ in }
        let store = ReadingProgressStore()
        store.attach(old)
        async let stale: Void = store.syncWithServer()
        try? await Task.sleep(nanoseconds: 50_000_000)

        let fresh = ProgressSync(api: StubURLProtocol.api())
        fresh.sleep = { _ in }
        self.sync = fresh
        store.attach(fresh)
        let before = pulls()
        await store.syncWithServer()
        XCTAssertEqual(pulls(), before + 1, "the new transport pulls for itself")
        XCTAssertEqual(store.entries["A"]?.page, 2)
        _ = await stale
        old.reset()
    }
}

/// AppModel.initialPageRef — web `_resolveInitialPageRef`/`_pickRef`
/// parity: leaf = all children, mixed = image children only, fallback =
/// fetched listing, saved resume page clamped into range.
@MainActor
final class InitialPageRefTests: XCTestCase {

    private func node(_ name: String, _ type: String,
                      _ children: [TreeNode]? = nil) -> TreeNode {
        TreeNode(name: name, type: type, children: children)
    }

    /// Leaf folder → child names taken verbatim (no fetch).
    func testLeafUsesTreeChildren() async {
        // Flattened node: name carries the full path at root level
        // (scanner single-child hoist) — same shape the API returns.
        let leaf = node("W/ch1", "folder",
                        [node("p1.png", "image"), node("p2.png", "image")])
        let tree = [leaf]
        var fetchCalled = false
        let ref = await AppModel.initialPageRef(
            folder: "W/ch1", tree: tree,
            images: { fetchCalled = true; return nil },
            savedPage: nil)
        XCTAssertFalse(fetchCalled)
        XCTAssertEqual(ref?.name, "p1.png")
        XCTAssertEqual(ref?.folder, "W/ch1")
    }

    /// Mixed folder → only image children enter the ref list (web reads
    /// direct images only — subfolders are navigation, not pages).
    func testMixedUsesImageChildrenOnly() async {
        let mixed = node("M", "folder", [
            node("sub", "folder"), node("a.png", "image"),
            node("b.png", "image")])
        let ref = await AppModel.initialPageRef(
            folder: "M", tree: [mixed],
            images: { nil }, savedPage: nil)
        XCTAssertEqual(ref?.name, "a.png")
    }

    /// Unknown folder → listing fallback (fetched names).
    func testFallbackFetchesListing() async {
        let ref = await AppModel.initialPageRef(
            folder: "ghost", tree: [],
            images: { ["x1.png", "x2.png"] }, savedPage: nil)
        XCTAssertEqual(ref?.name, "x1.png")
    }

    /// Saved resume page selects the entry; out-of-range clamps to last.
    func testSavedPageClamp() async {
        let leaf = node("L", "folder",
                        [node("p1", "image"), node("p2", "image"),
                         node("p3", "image")])
        let ref = await AppModel.initialPageRef(
            folder: "L", tree: [leaf],
            images: { nil }, savedPage: 99)
        XCTAssertEqual(ref?.name, "p3")
    }

    /// Empty work (no tree node, empty listing) → nil, caller stays put.
    func testEmptyWorkReturnsNil() async {
        let ref = await AppModel.initialPageRef(
            folder: "ghost", tree: [], images: { [] }, savedPage: nil)
        XCTAssertNil(ref)
    }

}


/// Holds the first stubbed response until `open()`. Opening before the
/// handler reaches `wait()` is not lost (the flag is checked first).
private actor ResponseGate {
    private var claimed = false
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// true exactly once — for the request the gate holds.
    func claimFirst() -> Bool {
        defer { claimed = true }
        return !claimed
    }

    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        opened = true
        let pending = waiters
        waiters = []
        for waiter in pending { waiter.resume() }
    }
}
