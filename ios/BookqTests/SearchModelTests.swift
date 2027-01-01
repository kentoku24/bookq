import XCTest
import BookqCore
@testable import Bookq

/// SearchModel — search/facets.js parity: generation guard drops stale
/// results, empty query exits search mode, filters ride the wire,
/// clear() resets, facets gen guard.
@MainActor
final class SearchModelTests: XCTestCase {
    private var api: BookqAPI!
    private var model: SearchModel!
    private var showAll = false

    override func setUp() async throws {
        StubURLProtocol.reset()
        api = StubURLProtocol.api()
        model = SearchModel(apiProvider: { self.api },
                            showAll: { self.showAll })
    }

    /// nonisolated — the URLProtocol handler runs off-actor.
    nonisolated private func result(_ name: String) -> [String: Any] {
        ["folder_path": "lib/\(name)", "folder_name": name,
         "title_jp": "", "title_en": name, "artist": [], "tags": [],
         "source": "", "has_metadata": false, "total_pages": 3]
    }

    nonisolated private func searchBody(_ names: [String]) -> [String: Any] {
        ["query": "q", "total": names.count,
         "results": names.map(result)]
    }

    /// Query → debounce → results populate + active.
    func testSearchPopulates() async {
        StubURLProtocol.handler = { req in
            req.url!.path == "/api/v1/search"
                ? StubURLProtocol.json(self.searchBody(["x"]))
                : StubURLProtocol.json([:])
        }
        await model.search("hello")
        XCTAssertTrue(model.active)
        XCTAssertEqual(model.results.count, 1)
        XCTAssertEqual(model.results.first?.folder_name, "x")
    }

    /// Empty/whitespace query exits search mode and clears results.
    func testEmptyQueryExitsSearchMode() async {
        StubURLProtocol.handler = { _ in
            StubURLProtocol.json(self.searchBody(["x"]))
        }
        await model.search("hello")
        XCTAssertTrue(model.active)
        await model.search("   ")
        XCTAssertFalse(model.active)
        XCTAssertTrue(model.results.isEmpty)
    }

    /// Older in-flight results are dropped when a newer search supersedes.
    /// Gate the second search on the first request landing, or task start
    /// order can hand "r1" to the newer generation.
    func testStaleResultDiscarded() async {
        var calls = 0
        StubURLProtocol.handler = { _ in
            calls += 1
            return StubURLProtocol.json(self.searchBody(["r\(calls)"]))
        }
        let first = Task { @MainActor in await self.model.search("a") }
        for _ in 0..<100 where StubURLProtocol.hits(path: "api/v1/search") < 1 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let second = Task { @MainActor in await self.model.search("b") }
        _ = await (first.value, second.value)
        XCTAssertEqual(model.results.first?.folder_name, "r2")
    }

    /// artist/tag filters + include_hidden flag reach the wire.
    func testFiltersOnWire() async throws {
        var seenQ: String?
        StubURLProtocol.handler = { req in
            seenQ = req.url?.query
            return StubURLProtocol.json(self.searchBody([]))
        }
        model.artists = ["Alice", "Bob"]
        model.tags = ["tag1"]
        showAll = true
        await model.search("x")
        let q = try XCTUnwrap(seenQ, "query never observed")
        XCTAssertTrue(q.contains("q=x"))
        XCTAssertTrue(q.contains("artist=Alice%2CBob") || q.contains("artist=Alice,Bob"))
        XCTAssertTrue(q.contains("tag=tag1"))
        XCTAssertTrue(q.contains("include_hidden=1"))
    }

    /// clear() resets query/results/active and cancels pending debounce.
    func testClearResets() async {
        StubURLProtocol.handler = { _ in
            StubURLProtocol.json(self.searchBody(["x"]))
        }
        await model.search("hello")
        model.clear()
        XCTAssertFalse(model.active)
        XCTAssertTrue(model.results.isEmpty)
        XCTAssertEqual(model.query, "")
    }

    /// toggleArtist/toggleTag/resetFilters drive the filter sets.
    func testFilterToggles() {
        model.toggleArtist("A")
        model.toggleArtist("A")
        XCTAssertTrue(model.artists.isEmpty)
        model.toggleTag("t")
        model.toggleArtist("B")
        model.resetFilters()
        XCTAssertTrue(model.tags.isEmpty && model.artists.isEmpty)
    }

    // MARK: - Local folder-name matches (spec 7.4)

    private func folder(_ path: String) -> FolderMatch {
        FolderMatch(path: path,
                    node: TreeNode(name: String(path.split(separator: "/").last ?? ""),
                                   type: "folder"),
                    chain: [])
    }

    /// Offline: local matches alone engage search mode — and the server
    /// is never asked (it could only time out).
    func testLocalMatchesEngageSearchOffline() async {
        let offlineModel = SearchModel(
            apiProvider: { self.api },
            localMatcher: { q, _, _ in [self.folder("Series/\(q)")] },
            isOnline: { false })
        await offlineModel.search("vol")
        XCTAssertTrue(offlineModel.active)
        XCTAssertEqual(offlineModel.localMatches.map(\.path), ["Series/vol"])
        XCTAssertTrue(offlineModel.results.isEmpty)
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/search"), 0)
    }

    /// Online: both sources fill; an empty query clears both.
    func testLocalAndServerResultsTogether() async {
        StubURLProtocol.handler = { _ in
            StubURLProtocol.json(self.searchBody(["x"]))
        }
        let both = SearchModel(apiProvider: { self.api },
                               localMatcher: { _, _, _ in [self.folder("Series/vol1")] })
        await both.search("vol")
        XCTAssertEqual(both.results.count, 1)
        XCTAssertEqual(both.localMatches.count, 1)
        await both.search("")
        XCTAssertFalse(both.active)
        XCTAssertTrue(both.localMatches.isEmpty)
        XCTAssertTrue(both.results.isEmpty)
    }

    /// A failed server call for a NEW query drops the older query's
    /// results (they would sit beside the new local matches as if they
    /// answered it); for the SAME query the web keeps them.
    func testFailedServerSearchDropsOnlyStaleResults() async {
        StubURLProtocol.handler = { _ in
            StubURLProtocol.json(self.searchBody(["x"]))
        }
        await model.search("a")
        XCTAssertEqual(model.results.count, 1)
        StubURLProtocol.handler = { _ in
            StubURLProtocol.Response(status: 500, body: Data())
        }
        await model.search("a")
        XCTAssertEqual(model.results.count, 1, "same query keeps prior results")
        await model.search("b")
        XCTAssertTrue(model.results.isEmpty, "new query drops stale results")
        XCTAssertTrue(model.active, "search mode stays engaged")
    }

    /// An offline search clears `searching` itself: an older search still
    /// waiting on the server has a stale generation and never clears it,
    /// and the screen sat on 「検索中…」 instead of the offline notice.
    func testOfflineSearchEndsTheSearchingAnOlderOneLeft() async {
        var online = true
        StubURLProtocol.handler = { _ in
            Thread.sleep(forTimeInterval: 1.0)
            return StubURLProtocol.json(self.searchBody(["x"]))
        }
        let m = SearchModel(apiProvider: { self.api }, isOnline: { online })
        let older = Task { await m.search("a") }
        for _ in 0..<200 where !m.searching {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(m.searching)
        online = false
        await m.search("b")
        XCTAssertFalse(m.searching)
        XCTAssertEqual(m.serverStatus, .skipped)
        await older.value
        XCTAssertFalse(m.searching)
    }

    /// The artist/tag chips reach the folder-name matcher with the query,
    /// so it can judge them before its match limit.
    func testChipsReachTheFolderMatcher() async {
        var seen: [(String, Set<String>, Set<String>)] = []
        let local = SearchModel(apiProvider: { nil }, localMatcher: { q, artists, tags in
            seen.append((q, artists, tags))
            return []
        })
        local.artists = ["hokusai"]
        local.tags = ["landscape"]
        await local.search("x")
        XCTAssertEqual(seen.last?.0, "x")
        XCTAssertEqual(seen.last?.1, ["hokusai"])
        XCTAssertEqual(seen.last?.2, ["landscape"])
    }

    /// The results screen tells a failed or skipped works search from one
    /// that found nothing: all three left the results empty, and the
    /// screen said 「一致する結果がありません」 for each.
    func testServerStatusTellsFailureAndOfflineFromNoMatch() async {
        StubURLProtocol.handler = { _ in StubURLProtocol.json(self.searchBody([])) }
        await model.search("a")
        XCTAssertEqual(model.serverStatus, .ok, "searched, nothing found")
        StubURLProtocol.handler = { _ in StubURLProtocol.Response(status: 500, body: Data()) }
        await model.search("b")
        XCTAssertEqual(model.serverStatus, .failed)
        let offline = SearchModel(apiProvider: { self.api }, isOnline: { false })
        await offline.search("c")
        XCTAssertEqual(offline.serverStatus, .skipped, "offline: folder names only")
        XCTAssertFalse(offline.searching, "an offline search is done at once")
        await offline.search("")
        XCTAssertEqual(offline.serverStatus, .idle)
    }

    /// Readings are for the folder names on the device; the server gets
    /// what was typed and decides the order of its works.
    func testServerQueryAndOrderAreUntouched() async {
        StubURLProtocol.handler = { _ in StubURLProtocol.json(self.searchBody(["わ", "あ"])) }
        await model.search("しおかぜ")
        let sent = StubURLProtocol.last(path: "api/v1/search")?.request.url
            .flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        XCTAssertEqual(sent?.queryItems?.first { $0.name == "q" }?.value, "しおかぜ")
        XCTAssertEqual(model.results.map(\.folder_name), ["わ", "あ"])
    }

    /// The names are still being read when the query is typed: the match
    /// comes in as soon as that is done.
    func testReadingMatchesArriveWithTheIndex() async {
        let host = "search-\(UUID().uuidString.prefix(8)).test"
        addTeardownBlock {
            try? FileManager.default.removeItem(at: FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent(LibraryStore.snapshotFileName(host: host)))
        }
        StubURLProtocol.handler = { _ in
            StubURLProtocol.json(["kind": "tree", "generation": 1, "nodes": [
                ["name": "潮風の町", "type": "folder", "children": [["name": "1.jpg", "type": "image"]]],
                ["name": "灯台", "type": "folder", "children": [["name": "1.jpg", "type": "image"]]]]])
        }
        let gate = AsyncGate()
        let library = LibraryStore(api: StubURLProtocol.api(host: host), titles: TitleReadings { names in
            await gate.wait()
            return TitleIndex(names)
        })
        await library.load()
        let local = SearchModel(apiProvider: { nil },
                                localMatcher: { q, _, _ in library.folderMatches(q) })
        library.titles.changed = { local.matchFoldersAgain() }
        await local.search("しおかぜ")
        await settle()
        XCTAssertTrue(local.active)
        XCTAssertEqual(local.localMatches.count, 0)

        gate.resume()
        let arrived = await eventually { !local.localMatches.isEmpty }
        XCTAssertTrue(arrived)
        XCTAssertEqual(local.localMatches.map(\.path), ["潮風の町"])

        // Nothing comes back into a search that was left.
        local.clear()
        local.matchFoldersAgain()
        XCTAssertTrue(local.localMatches.isEmpty)
    }

    /// clear() also empties the local matches.
    func testClearDropsLocalMatches() async {
        let local = SearchModel(apiProvider: { nil },
                                localMatcher: { _, _, _ in [self.folder("Other")] })
        await local.search("oth")
        XCTAssertEqual(local.localMatches.count, 1)
        local.clear()
        XCTAssertTrue(local.localMatches.isEmpty)
        XCTAssertFalse(local.active)
    }

    /// loadFacets populates; stale facet responses are discarded.
    func testFacetsGenGuard() async {
        var calls = 0
        StubURLProtocol.handler = { req in
            calls += 1
            return StubURLProtocol.json(
                ["artists": ["a\(calls)"], "tags": ["t\(calls)"]])
        }
        let f1 = Task { @MainActor in await self.model.loadFacets() }
        for _ in 0..<100
            where StubURLProtocol.hits(path: "api/v1/facets") < 1 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let f2 = Task { @MainActor in await self.model.loadFacets() }
        _ = await (f1.value, f2.value)
        XCTAssertEqual(model.facets?.artists, ["a2"])
    }
}
