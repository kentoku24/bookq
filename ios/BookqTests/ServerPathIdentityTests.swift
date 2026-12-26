import BookqCore
import UIKit
import XCTest
@testable import Bookq

/// Two folders whose names differ only in Unicode normalization — NFC
/// "ガ" and NFD "カ" + U+3099, the usual result of copying a Mac library
/// onto the Linux server — are two folders on the server, which compares
/// path bytes. Swift's `String ==` calls them equal, so every store keyed
/// by a path used to fold them into one. These tests pin that each keeps
/// its own reading position, download record, leaf, tile and page shape,
/// and that the v2 storage reads v1 once without ever writing v1 again.
@MainActor
final class ServerPathIdentityTests: XCTestCase {
    nonisolated private static let scope = "server-path.test|a@example.com"
    private let nfc = "\u{30AC}"            // ガ
    private let nfd = "\u{30AB}\u{3099}"    // カ + combining dakuten

    private var root: URL!

    private func bytes(_ s: String?) -> [UInt8]? { s.map { Array($0.utf8) } }

    override func setUp() async throws {
        StubURLProtocol.reset()
        Self.clearProgressKeys()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ServerPathIdentityTests-\(UUID().uuidString)",
                                    isDirectory: true)
    }

    override func tearDown() async throws {
        Self.clearProgressKeys()
        try? FileManager.default.removeItem(at: root)
        StubURLProtocol.reset()
    }

    nonisolated private static func clearProgressKeys() {
        UserDefaults.standard.removeObject(forKey: ReadingProgressStore.v1StorageKey(scope: scope))
        UserDefaults.standard.removeObject(forKey: ReadingProgressStore.storageKey(scope: scope))
    }

    // MARK: - Reading positions

    func testReadingPositionsStaySeparate() throws {
        let store = ReadingProgressStore(scopeProvider: { Self.scope })
        store.mergeRemote(path: "S/" + nfc, page: 3, total: 10, ts: 100)
        store.mergeRemote(path: "S/" + nfd, page: 7, total: 9, ts: 200)
        XCTAssertEqual(store.entries.count, 2)
        XCTAssertEqual(store.entries["S/" + nfc]?.page, 3)
        XCTAssertEqual(store.entries["S/" + nfd]?.page, 7)
        XCTAssertEqual(bytes(store.lastRead?.path), bytes("S/" + nfd),
                       "the stored path is the server's spelling, byte for byte")
        XCTAssertEqual(store.progress(for: "S/" + nfc, leaves: ["S/" + nfc]), 0.4, accuracy: 0.001)

        // Persisted as v2 and read back as two entries.
        let reloaded = ReadingProgressStore(scopeProvider: { Self.scope })
        XCTAssertEqual(reloaded.entries.count, 2)
        XCTAssertEqual(reloaded.entries["S/" + nfc]?.page, 3)
        XCTAssertEqual(reloaded.entries["S/" + nfd]?.page, 7)
        XCTAssertEqual(Set(reloaded.entries.keys.map { Array($0.utf8) }),
                       Set([Array(("S/" + nfc).utf8), Array(("S/" + nfd).utf8)]))
        XCTAssertNil(UserDefaults.standard.data(
            forKey: ReadingProgressStore.v1StorageKey(scope: Self.scope)),
                     "v1 is never written")
    }

    func testRecordOnOneSpellingNeverTouchesTheOther() {
        let store = ReadingProgressStore(scopeProvider: { Self.scope })
        store.record(path: nfc, page: 2, total: 5)
        store.record(path: nfd, page: 2, total: 5)
        // Same page and total: as one key the second call was a no-op.
        XCTAssertEqual(store.entries.count, 2)
        XCTAssertNotNil(store.entries[nfd])
    }

    /// v1 (raw-path JSON keys) is read once into v2; the v1 data is left
    /// byte for byte as it was, and a later load reads v2 only. Entries
    /// v1 already folded into one stay one.
    func testV1MigratesOnceAndStaysUntouched() throws {
        // The decoder folds the two raw keys into one — v1 cannot tell them apart.
        let v1JSON = "{\"\(nfc)\":{\"page\":1,\"total\":4,\"ts\":5},"
            + "\"\(nfd)\":{\"page\":2,\"total\":4,\"ts\":6},"
            + "\"W\":{\"page\":3,\"total\":4,\"ts\":7}}"
        let v1Data = Data(v1JSON.utf8)
        let v1Key = ReadingProgressStore.v1StorageKey(scope: Self.scope)
        UserDefaults.standard.set(v1Data, forKey: v1Key)

        let store = ReadingProgressStore(scopeProvider: { Self.scope })
        XCTAssertEqual(store.entries.count, 2, "the folded pair stays one entry")
        XCTAssertEqual(store.entries["W"]?.page, 3)
        XCTAssertNotNil(UserDefaults.standard.data(
            forKey: ReadingProgressStore.storageKey(scope: Self.scope)), "written as v2")
        XCTAssertEqual(UserDefaults.standard.data(forKey: v1Key), v1Data)

        store.record(path: "New", page: 1, total: 2)
        XCTAssertEqual(UserDefaults.standard.data(forKey: v1Key), v1Data,
                       "a save goes to v2 only")

        // v2 now exists: whatever v1 holds is no longer read.
        UserDefaults.standard.set(Data("{}".utf8), forKey: v1Key)
        let reloaded = ReadingProgressStore(scopeProvider: { Self.scope })
        XCTAssertEqual(reloaded.entries["W"]?.page, 3)
        XCTAssertEqual(reloaded.entries["New"]?.page, 1)
    }

    func testV2KeysThatAreNotServerPathKeysAreDropped() throws {
        let json = "{\"version\":2,\"entries\":{"
            + "\"\(ServerPath.key(nfd))\":{\"page\":1,\"total\":2,\"ts\":1},"
            + "\"\(nfc)\":{\"page\":1,\"total\":2,\"ts\":1}}}"
        UserDefaults.standard.set(Data(json.utf8),
                                  forKey: ReadingProgressStore.storageKey(scope: Self.scope))
        let store = ReadingProgressStore(scopeProvider: { Self.scope })
        XCTAssertEqual(store.entries.keys.map { Array($0.utf8) }, [Array(nfd.utf8)],
                       "a raw path is never read as a key")
    }

    func testProgressSyncSendsTheOtherSpelling() async throws {
        StubURLProtocol.handler = { _ in StubURLProtocol.json(["status": "ok"]) }
        let sync = ProgressSync(api: StubURLProtocol.api())
        sync.sleep = { _ in }
        defer { sync.reset() }
        sync.push(.init(folder: nfc, page: 3, total: 10, ts: 1000))
        sync.push(.init(folder: nfd, page: 3, total: 10, ts: 1500))
        sync.flush()
        for _ in 0..<200 where StubURLProtocol.hits(path: "api/v1/reading-positions") < 1 {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let url = try XCTUnwrap(StubURLProtocol.last(path: "api/v1/reading-positions")?.request.url)
        let query = try XCTUnwrap(url.query(percentEncoded: true))
        XCTAssertTrue(query.contains("%E3%82%AB%E3%82%99"), query)
        XCTAssertFalse(query.contains("%E3%82%AC"), query)
    }

    // MARK: - Offline records

    private func offlineStore(api: BookqAPI? = nil) -> OfflineStore {
        OfflineStore(apiProvider: { api }, scopeProvider: { Self.scope }, root: root)
    }

    private func record(_ leaf: String, pages: [String]) -> OfflineStore.LeafRecord {
        OfflineStore.LeafRecord(folder: leaf, pageCount: pages.count, cachedCount: pages.count,
                                bytes: Int64(pages.count), thumb: pages.first, names: pages,
                                addedAt: 1, lastReadAt: 1)
    }

    private func putWithFiles(_ store: OfflineStore, _ leaf: String, pages: [String]) throws {
        try FileManager.default.createDirectory(at: store.dirURL(for: leaf),
                                                withIntermediateDirectories: true)
        for page in pages {
            try Data([1]).write(to: store.fileURL(folder: leaf, name: page))
        }
        store.testPut(record(leaf, pages: pages))
    }

    func testOfflineRecordsStaySeparate() throws {
        let store = offlineStore()
        try putWithFiles(store, "S/" + nfc, pages: ["c.jpg"])
        try putWithFiles(store, "S/" + nfd, pages: ["d1.jpg", "d2.jpg"])
        XCTAssertEqual(store.records.count, 2)
        XCTAssertNotEqual(store.dirURL(for: "S/" + nfc).lastPathComponent,
                          store.dirURL(for: "S/" + nfd).lastPathComponent)
        XCTAssertEqual(store.downloadedNames(leaf: "S/" + nfd), ["d1.jpg", "d2.jpg"])
        XCTAssertEqual(store.buttonState("S/" + nfd, leaves: ["S/" + nfd]), .complete)

        // A page URL resolves into its own leaf's directory.
        let url = try XCTUnwrap(URL(string: "https://x.example/view/S/%E3%82%AB%E3%82%99/d1.jpg"))
        XCTAssertEqual(store.localFileURL(remoteURL: url),
                       store.fileURL(folder: "S/" + nfd, name: "d1.jpg"))
        let nfcURL = try XCTUnwrap(URL(string: "https://x.example/view/S/%E3%82%AC/d1.jpg"))
        XCTAssertNil(store.localFileURL(remoteURL: nfcURL), "the NFC leaf has no d1.jpg")

        // Persisted as works-v2.json and read back as two records.
        let reloaded = offlineStore()
        XCTAssertEqual(reloaded.records.count, 2)
        XCTAssertEqual(reloaded.records["S/" + nfd]?.pageCount, 2)
        XCTAssertEqual(bytes(reloaded.records["S/" + nfd]?.folder), bytes("S/" + nfd))
        let scoped = store.dirURL(for: "x").deletingLastPathComponent()
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: scoped.appendingPathComponent(OfflineStore.recordsFile).path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: scoped.appendingPathComponent(OfflineStore.v1RecordsFile).path),
                       "v1 is never written")
    }

    func testDeletingOneSpellingKeepsTheOther() async throws {
        let store = offlineStore()
        try putWithFiles(store, nfc, pages: ["c.jpg"])
        try putWithFiles(store, nfd, pages: ["d.jpg"])
        store.delete(path: nfc, leaves: [nfc])
        for _ in 0..<100 where store.records[nfc] != nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNil(store.records[nfc])
        XCTAssertNotNil(store.records[nfd])
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: store.fileURL(folder: nfd, name: "d.jpg").path))
    }

    /// works.json (v1) is read once into works-v2.json and left as it was.
    func testOfflineV1MigratesOnceAndStaysUntouched() throws {
        let probe = offlineStore()
        let scoped = probe.dirURL(for: "x").deletingLastPathComponent()
        try FileManager.default.createDirectory(at: probe.dirURL(for: "W"),
                                                withIntermediateDirectories: true)
        try Data([1]).write(to: probe.fileURL(folder: "W", name: "p.jpg"))
        let v1URL = scoped.appendingPathComponent(OfflineStore.v1RecordsFile)
        let v1Data = try JSONEncoder().encode(["W": record("W", pages: ["p.jpg"])])
        try v1Data.write(to: v1URL)

        let store = offlineStore()
        XCTAssertEqual(store.records["W"]?.cachedCount, 1)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: scoped.appendingPathComponent(OfflineStore.recordsFile).path))
        XCTAssertEqual(try Data(contentsOf: v1URL), v1Data)

        try putWithFiles(store, nfd, pages: ["d.jpg"])
        XCTAssertEqual(try Data(contentsOf: v1URL), v1Data, "a save goes to v2 only")

        // v2 now exists: an emptied v1 is no longer read.
        try Data("{}".utf8).write(to: v1URL)
        let reloaded = offlineStore()
        XCTAssertNotNil(reloaded.records["W"])
        XCTAssertNotNil(reloaded.records[nfd])
    }

    /// An older build reads and writes works.json only. What it downloaded
    /// after works-v2.json existed (new → old → new) is taken into v2 on
    /// the next load when its directory is there and it holds pages; a
    /// key v2 has (by bytes) keeps v2's record, and v1 is left as it was.
    func testOfflineV1RecordsAnOlderBuildAddedAreTakenIntoV2() throws {
        let store = offlineStore()
        try putWithFiles(store, "A", pages: ["a.jpg"])
        try putWithFiles(store, nfc, pages: ["c.jpg"])
        let scoped = store.dirURL(for: "x").deletingLastPathComponent()
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: scoped.appendingPathComponent(OfflineStore.recordsFile).path))

        // The older build's downloads: files in the same directories.
        let fm = FileManager.default
        for (leaf, page) in [("X", "p.jpg"), (nfd, "d.jpg")] {
            try fm.createDirectory(at: store.dirURL(for: leaf), withIntermediateDirectories: true)
            try Data([1]).write(to: store.fileURL(folder: leaf, name: page))
        }
        try fm.createDirectory(at: store.dirURL(for: "Empty"), withIntermediateDirectories: true)
        var empty = record("Empty", pages: ["e.jpg"])
        empty.cachedCount = 0
        let v1: [String: OfflineStore.LeafRecord] = [
            "A": record("A", pages: ["a.jpg", "b.jpg"]),
            "X": record("X", pages: ["p.jpg"]),
            nfd: record(nfd, pages: ["d.jpg"]),
            "Gone": record("Gone", pages: ["g.jpg"]),    // deleted by a newer build
            "Empty": empty,
        ]
        let v1URL = scoped.appendingPathComponent(OfflineStore.v1RecordsFile)
        let v1Data = try JSONEncoder().encode(v1)
        try v1Data.write(to: v1URL)

        let reloaded = offlineStore()
        XCTAssertEqual(reloaded.records["X"]?.names, ["p.jpg"])
        XCTAssertEqual(reloaded.downloadedNames(leaf: "X"), ["p.jpg"])
        XCTAssertEqual(reloaded.records[nfd]?.names, ["d.jpg"], "the other spelling is another work")
        XCTAssertEqual(reloaded.records[nfc]?.names, ["c.jpg"])
        XCTAssertEqual(reloaded.records["A"]?.names, ["a.jpg"], "v2's own record stays")
        XCTAssertNil(reloaded.records["Gone"], "no directory")
        XCTAssertNil(reloaded.records["Empty"], "no pages")
        XCTAssertEqual(reloaded.records.count, 4)
        XCTAssertEqual(reloaded.buttonState("X", leaves: ["X"]), .complete)
        XCTAssertEqual(try Data(contentsOf: v1URL), v1Data, "v1 is never written")

        // Written to v2: still there once the older build drops it from v1.
        try Data("{}".utf8).write(to: v1URL)
        let again = offlineStore()
        XCTAssertNotNil(again.records["X"])
        XCTAssertNotNil(again.records[nfd])
    }

    /// v1 is never written, so it still lists a download this build
    /// deleted as complete. Downloading that work again and losing the app
    /// part-way leaves a directory without a v2 record — the v1 record then
    /// came back as 完了. What is taken from v1 counts the pages on disk.
    func testOfflineV1RecordsCountThePagesOnDisk() throws {
        let store = offlineStore()
        try putWithFiles(store, "A", pages: ["a.jpg"])
        let scoped = store.dirURL(for: "x").deletingLastPathComponent()
        let fm = FileManager.default
        for leaf in ["Part", "None"] {
            try fm.createDirectory(at: store.dirURL(for: leaf), withIntermediateDirectories: true)
        }
        try Data([1, 2, 3]).write(to: store.fileURL(folder: "Part", name: "1.jpg"))
        let pages = ["1.jpg", "2.jpg", "3.jpg"]
        try JSONEncoder().encode(["Part": record("Part", pages: pages),
                                  "None": record("None", pages: pages)])
            .write(to: scoped.appendingPathComponent(OfflineStore.v1RecordsFile))

        let reloaded = offlineStore()
        XCTAssertEqual(reloaded.records["Part"]?.cachedCount, 1)
        XCTAssertEqual(reloaded.records["Part"]?.pageCount, 3)
        XCTAssertEqual(reloaded.records["Part"]?.bytes, 3)
        XCTAssertEqual(reloaded.buttonState("Part", leaves: ["Part"]), .partial)
        XCTAssertNil(reloaded.records["None"], "no page of it is here")
    }

    /// Listing and page bytes depend on which spelling was asked for. Built
    /// outside the main actor: the stub calls it on a URL loading thread.
    nonisolated private static func downloadHandler(nfcFolder: [UInt8])
        -> (URLRequest) -> StubURLProtocol.Response {
        { req in
            guard let url = req.url else { return .init(status: 400, body: Data()) }
            if url.path == "/api/v1/images" {
                var folder = ""
                for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems ?? [] where item.name == "folder" {
                    folder = item.value ?? ""
                }
                let isNFC = Array(folder.utf8) == nfcFolder
                return StubURLProtocol.json(["folder": folder,
                                             "images": isNFC ? ["c.jpg"] : ["d1.jpg", "d2.jpg"]])
            }
            let isNFC = url.absoluteString.contains("/S/%E3%82%AC/")
            return .init(status: 200, body: Data([isNFC ? 1 : 2]))
        }
    }

    func testDownloadKeepsSiblingLeavesApart() async throws {
        StubURLProtocol.handler = Self.downloadHandler(nfcFolder: Array(("S/" + nfc).utf8))
        let store = offlineStore(api: StubURLProtocol.api())
        let leaves = ["S/" + nfc, "S/" + nfd]
        store.download(path: "S", leaves: leaves)
        for _ in 0..<300 where store.records.count < 2 || store.downloading.contains("S") {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(store.records["S/" + nfc]?.names, ["c.jpg"])
        XCTAssertEqual(store.records["S/" + nfd]?.names, ["d1.jpg", "d2.jpg"])
        XCTAssertEqual(try Data(contentsOf: store.fileURL(folder: "S/" + nfc, name: "c.jpg")),
                       Data([1]))
        XCTAssertEqual(try Data(contentsOf: store.fileURL(folder: "S/" + nfd, name: "d1.jpg")),
                       Data([2]))
        XCTAssertEqual(store.buttonState("S", leaves: leaves), .complete)
    }

    // MARK: - Page names in one leaf

    /// `/api/v1/images` lists `pages` for leaf "W"; each page answers with
    /// one byte, its index in `pages` plus one, picked by the requested
    /// bytes. Built outside the main actor: the stub calls it on a URL
    /// loading thread.
    nonisolated private static func pagesHandler(_ pages: [String])
        -> (URLRequest) -> StubURLProtocol.Response {
        let encoded = pages.map { "/W/" + ImageURL.encodePath($0) }
        return { req in
            guard let url = req.url else { return .init(status: 400, body: Data()) }
            if url.path == "/api/v1/images" {
                return StubURLProtocol.json(["folder": "W", "images": pages])
            }
            let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .percentEncodedPath ?? ""
            guard let i = encoded.firstIndex(where: { path.hasSuffix($0) }) else {
                return .init(status: 404, body: Data())
            }
            return .init(status: 200, body: Data([UInt8(i + 1)]))
        }
    }

    /// APFS does not tell NFC and NFD file names apart: saved as listed,
    /// the second spelling of "ガ.jpg" found the first one's file, was
    /// counted as saved without a request, and showed the first page's
    /// image — online too, since a downloaded file is read first.
    func testDownloadKeepsCanonicallyEquivalentPageNamesApart() async throws {
        let pages = [nfc + ".jpg", nfd + ".jpg", "x.jpg"]
        StubURLProtocol.handler = Self.pagesHandler(pages)
        let api = StubURLProtocol.api()
        let store = offlineStore(api: api)
        store.download(path: "W", leaves: ["W"])
        for _ in 0..<300 where store.records["W"] == nil || store.downloading.contains("W") {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(StubURLProtocol.requests.count, 4, "one listing and three pages")
        XCTAssertEqual(store.records["W"]?.cachedCount, 3)
        let files = try FileManager.default.contentsOfDirectory(atPath: store.dirURL(for: "W").path)
        XCTAssertEqual(files.count, 3, "one file per page: \(files)")
        for (i, name) in pages.enumerated() {
            XCTAssertEqual(try Data(contentsOf: store.fileURL(folder: "W", name: name)),
                           Data([UInt8(i + 1)]), name)
            // The image pipeline's lookup (off the main actor) and the store's.
            let url = api.pageURL(folder: "W", name: name, original: false)
            XCTAssertEqual(store.fileIndex.candidateFile(for: url),
                           store.fileURL(folder: "W", name: name), name)
            XCTAssertEqual(store.localFileURL(remoteURL: url),
                           store.fileURL(folder: "W", name: name), name)
        }
        XCTAssertEqual(store.downloadedNames(leaf: "W")?.map { Array($0.utf8) },
                       pages.map { Array($0.utf8) })
        XCTAssertEqual(store.fileURL(folder: "W", name: "x.jpg"),
                       store.dirURL(for: "W").appendingPathComponent("x.jpg"),
                       "a name without a twin is saved as listed")

        // works-v2.json keeps which file each spelling went to.
        let reloaded = offlineStore()
        XCTAssertEqual(try Data(contentsOf: reloaded.fileURL(folder: "W", name: pages[1])),
                       Data([2]))
        XCTAssertEqual(try Data(contentsOf: reloaded.fileURL(folder: "W", name: pages[0])),
                       Data([1]))
    }

    /// A record from before the twins were told apart (an older build's
    /// v1, or v2 without `hashedNames`) reads every page where it was
    /// saved: as listed.
    func testRecordWithoutHashedNamesReadsPagesAsListed() throws {
        let store = offlineStore()
        let pages = [nfc + ".jpg", nfd + ".jpg"]
        try putWithFiles(store, "W", pages: pages)
        for name in pages {
            XCTAssertEqual(store.fileURL(folder: "W", name: name),
                           store.dirURL(for: "W").appendingPathComponent(name))
        }
        XCTAssertEqual(store.downloadedNames(leaf: "W")?.count, 2)
    }

    // MARK: - Library and browse

    func testLibraryKeepsBothFoldersAndTheirLeaves() async throws {
        let host = "pathid-\(UUID().uuidString.prefix(8))"
        defer {
            // Hosts of letters, digits and "-" are their own snapshot key.
            try? FileManager.default.removeItem(at: FileManager.default
                .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("tree-\(host).json"))
        }
        func leaf(_ name: String, _ pages: Int) -> [String: Any] {
            ["name": name, "type": "folder",
             "children": (0..<pages).map { ["name": "p\($0).jpg", "type": "image"] }]
        }
        let body = StubURLProtocol.json(["kind": "tree", "generation": 1, "nodes": [
            ["name": "S", "type": "folder", "children": [leaf(nfc, 1), leaf(nfd, 2)]],
        ]])
        StubURLProtocol.handler = { _ in body }
        let library = LibraryStore(api: StubURLProtocol.api(host: host))
        await library.load(refreshVisibility: false)

        let level = library.levelFolders(path: "S")
        XCTAssertEqual(level.map { Array($0.path.utf8) },
                       [Array(("S/" + nfc).utf8), Array(("S/" + nfd).utf8)])
        XCTAssertEqual(library.node(at: "S/" + nfd)?.children?.count, 2)
        XCTAssertEqual(library.leafPaths(under: "S/" + nfc).map { Array($0.utf8) },
                       [Array(("S/" + nfc).utf8)])
        XCTAssertEqual(library.leafPaths(under: "S/" + nfd).map { Array($0.utf8) },
                       [Array(("S/" + nfd).utf8)], "the memo is per spelling")
        XCTAssertEqual(library.parentPath(of: "S/" + nfd), "S")

        // Grid ids: distinct per spelling, ASCII paths read as before.
        let items = level.map { BrowseGridItem(kind: .folder, path: $0.path, node: $0.node) }
        XCTAssertNotEqual(items[0].id, items[1].id)
        XCTAssertEqual(BrowseGridItem(kind: .folder, path: "S/v1", node: items[0].node).id,
                       "folder|S/v1")
        XCTAssertNotEqual(BrowseRoute.level("S/" + nfc), BrowseRoute.level("S/" + nfd))
        XCTAssertNotEqual(ReaderPresentation.solo(path: nfc, fromStart: false, initialPage: nil),
                          ReaderPresentation.solo(path: nfd, fromStart: false, initialPage: nil))
        XCTAssertNotEqual(ReaderPresentation.solo(path: nfc, fromStart: false, initialPage: 0),
                          ReaderPresentation.solo(path: nfc, fromStart: false, initialPage: 1),
                          "a different exact return page must build a fresh reader")
    }

    func testShelfAndDownloadGroupsKeepBothWorks() {
        typealias Entry = ReadingProgressStore.Entry
        let entries: [(path: String, entry: Entry)] = [
            (nfd, Entry(page: 1, total: 4, ts: 2, title: nil, lastVisible: nil)),
            (nfc, Entry(page: 1, total: 4, ts: 1, title: nil, lastVisible: nil)),
        ]
        let shelf = ContinueShelf.select(entries, include: { _ in true }, workKey: { $0 })
        XCTAssertEqual(shelf.map { Array($0.path.utf8) }, [Array(nfd.utf8), Array(nfc.utf8)])

        let records: ServerPathMap<OfflineStore.LeafRecord> = [
            nfc: record(nfc, pages: ["c.jpg"]),
            nfd: record(nfd, pages: ["d.jpg"]),
        ]
        let groups = DownloadGroup.build(records: records, inFlight: [], workKey: { $0 })
        XCTAssertEqual(groups.count, 2)
        XCTAssertEqual(Set(groups.map(\.id)).count, 2, "list ids are distinct too")
    }

    // MARK: - Page shapes

    func testAspectRatiosStaySeparate() throws {
        let file = root.appendingPathComponent("ratios.json")
        let store = AspectRatioStore(fileURL: nil)
        let a = try XCTUnwrap(URL(string: "https://x.example/view/S/%E3%82%AC/p.jpg"))
        let b = try XCTUnwrap(URL(string: "https://x.example/image/S/%E3%82%AB%E3%82%99/p.jpg"))
        store.record(0.5, for: a)
        store.record(1.5, for: b)
        XCTAssertEqual(store.ratio(for: a), 0.5)
        XCTAssertEqual(store.ratio(for: b), 1.5)

        // Through the (unchanged) file format.
        let writer = AspectRatioStore(fileURL: file)
        writer.loadNow()
        writer.record(0.5, for: a)
        writer.record(1.5, for: b)
        writer.saveNow()
        let reader = AspectRatioStore(fileURL: file)
        reader.loadNow()
        XCTAssertEqual(reader.ratio(for: a), 0.5)
        XCTAssertEqual(reader.ratio(for: b), 1.5)
    }

    // MARK: - Reader

    func testReaderOpensAndResumesTheTappedSpelling() async throws {
        let suite = "ServerPathIdentityTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let progress = ReadingProgressStore(scopeProvider: { Self.scope })
        let offline = offlineStore()
        let pipeline = ImagePipeline(diskRoot: root.appendingPathComponent("images"),
                                     memoryLimitBytes: 4 * 1024 * 1024, aspectRatioFile: nil)
        func leaf(_ name: String, _ pages: Int) -> TreeNode {
            TreeNode(name: name, type: "folder", children: (0..<pages).map {
                TreeNode(name: "p\($0).jpg", type: "image")
            })
        }
        func open(_ path: String, tree: [TreeNode]) async -> ReaderSession {
            let session = ReaderSession(
                path: path,
                deps: .init(api: StubURLProtocol.api(), tree: tree, progress: progress,
                            offline: offline, originalImages: false, external: nil,
                            pipeline: pipeline),
                prefs: ReaderPreferences(defaults: defaults), startFromBeginning: false)
            await session.load(viewport: CGSize(width: 390, height: 844))
            return session
        }

        // Sibling chapters (depth >= 2): the NFD chapter's own saved page.
        let series = [TreeNode(name: "Lib", type: "folder", children: [
            TreeNode(name: "S", type: "folder", children: [leaf(nfc, 3), leaf(nfd, 4)]),
        ])]
        progress.mergeRemote(path: "Lib/S/" + nfc, page: 1, total: 3, ts: 1)
        progress.mergeRemote(path: "Lib/S/" + nfd, page: 2, total: 4, ts: 2)
        let chaptered = await open("Lib/S/" + nfd, tree: series)
        defer { chaptered.close() }
        let work = try XCTUnwrap(chaptered.work)
        XCTAssertEqual(work.chapterInfo(at: chaptered.currentIdx).chapterIdx, 1)
        XCTAssertEqual(work.chapterInfo(at: chaptered.currentIdx).localIdx, 2)

        // Top-level works: the tapped spelling's pages.
        let top = [leaf(nfc, 3), leaf(nfd, 4)]
        let solo = await open(nfd, tree: top)
        defer { solo.close() }
        XCTAssertEqual(solo.work?.realCount, 4)
    }
}
