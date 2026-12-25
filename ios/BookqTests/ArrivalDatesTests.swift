import BookqCore
import XCTest
@testable import Bookq

/// `ArrivalDates`: when it asks for `/api/v1/works`, and what it answers
/// from meanwhile.
@MainActor
final class ArrivalDatesTests: XCTestCase {
    private var root: URL!
    private var host: String!
    private var scope = "unit.test|a@b"
    private var sort = BrowseSort.title
    private var visibility: VisibilityStore!

    override func setUp() async throws {
        StubURLProtocol.reset()
        let id = UUID().uuidString
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("arrivals-\(id)", isDirectory: true)
        host = "arrivals-\(id.prefix(8)).test"
        scope = "unit.test|a@b"
        sort = .title
        visibility = VisibilityStore(apiProvider: { nil },
                                     cacheDir: root.appendingPathComponent("visibility"))
        visibility.testApply(owner: "o", revision: 1, roots: ["A"])
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(LibraryStore.snapshotFileName(host: host)))
        StubURLProtocol.reset()
    }

    /// The parts of one run of the app, put together as `AppModel` does.
    private func launch() -> (library: LibraryStore, arrivals: ArrivalDates) {
        let api = StubURLProtocol.api(host: host)
        let library = LibraryStore(api: api)
        library.visibility = visibility
        let arrivals = ArrivalDates(
            apiProvider: { api },
            works: KeptWorks(scopeProvider: { self.scope }, root: root),
            isWanted: { self.sort == .added },
            isListed: { [weak library] in library?.isListed($0) ?? false },
            showAll: visibility.$showAll)
        library.arrivals = arrivals
        return (library, arrivals)
    }

    private func choose(_ sort: BrowseSort, in arrivals: ArrivalDates) {
        self.sort = sort
        if sort == .added { arrivals.chosen() }
    }

    // MARK: - A server

    /// One work per folder, with the time its book came in.
    private func works(_ added: [String: Int], tag: String) -> StubURLProtocol.Response {
        StubURLProtocol.json(["works": added.map { path, time in
            ["id": path, "title": path, "books": [
                ["path": "\(path)/1", "label": "1", "kind": "volume", "pages": 1, "added": time]]]
        }], headers: ["ETag": tag])
    }

    private func tree(_ generation: Int) -> StubURLProtocol.Response {
        StubURLProtocol.json(["kind": "tree", "generation": generation, "nodes": ["A", "B"].map {
            ["name": $0, "type": "folder", "children": [["name": "1.jpg", "type": "image"]]]
        }])
    }

    private let unchanged = StubURLProtocol.Response(status: 304, body: Data())

    private func serve(tree: StubURLProtocol.Response, works: StubURLProtocol.Response,
                       hidden: StubURLProtocol.Response? = nil) {
        StubURLProtocol.handler = { request in
            func answer(_ full: StubURLProtocol.Response) -> StubURLProtocol.Response {
                request.value(forHTTPHeaderField: "If-None-Match") == full.headers["ETag"]
                    ? .init(status: 304, body: Data()) : full
            }
            switch request.url?.path {
            case "/api/v1/tree": return tree
            case "/api/v1/works" where request.url?.query == nil: return answer(works)
            case "/api/v1/works": return hidden.map(answer) ?? .init(status: 404, body: Data())
            default: return .init(status: 404, body: Data("{}".utf8))
            }
        }
    }

    private func asked(hidden: Bool = false) -> [URLRequest] {
        StubURLProtocol.requests.map(\.request).filter {
            $0.url?.path == "/api/v1/works" && ($0.url?.query == "hidden=only") == hidden
        }
    }

    // MARK: - When it asks

    func testWorksAreReadOnlyForTheArrivalOrder() async {
        serve(tree: tree(1), works: works(["B": 50], tag: "w1"))
        let (library, arrivals) = launch()
        for sort in [BrowseSort.title, .read] {
            choose(sort, in: arrivals)
            for _ in 0..<3 { await library.load(force: true) }
        }
        await settle()
        XCTAssertEqual(asked().count, 0)

        choose(.added, in: arrivals)
        let read = await eventually { arrivals.lookup()("B") == 50 }
        XCTAssertTrue(read)
        XCTAssertEqual(asked().count, 1)

        serve(tree: unchanged, works: works(["B": 50], tag: "w1"))
        await library.load()
        await settle()
        XCTAssertEqual(asked().count, 1, "the tree is the same")

        serve(tree: tree(2), works: works(["B": 50], tag: "w1"))
        await library.load()
        let again = await eventually { self.asked().count == 2 }
        XCTAssertTrue(again)
        XCTAssertEqual(asked().last?.value(forHTTPHeaderField: "If-None-Match"), "w1")
        await settle()
        XCTAssertEqual(asked().count, 2)
        XCTAssertEqual(arrivals.lookup()("B"), 50, "a 304 changes nothing")

        // The next run of the app, with the order still chosen.
        StubURLProtocol.requests = []
        let next = launch()
        await next.library.load()
        let first = await eventually { self.asked().count == 1 }
        XCTAssertTrue(first)
        await settle()
        XCTAssertEqual(asked().count, 1)
        XCTAssertEqual(asked(hidden: true).count, 0)
    }

    /// A new tree that comes in while the list is on its way: that answer
    /// may be from before the change, so the list is read once more.
    func testANewTreeDuringARequestIsReadForAfterwards() async {
        let gate = AsyncGate()
        let tree = tree(1), old = works(["B": 50], tag: "w1")
        StubURLProtocol.asyncHandler = { request in
            guard request.url?.path == "/api/v1/works" else { return tree }
            await gate.wait()
            return old
        }
        sort = .added
        let (library, arrivals) = launch()
        await library.load(force: true)
        let out = await eventually { self.asked().count == 1 }
        XCTAssertTrue(out)
        await library.load(force: true)
        await library.load(force: true)
        await settle()
        XCTAssertEqual(asked().count, 1, "one at a time")

        StubURLProtocol.asyncHandler = nil
        serve(tree: tree, works: works(["B": 70], tag: "w2"))
        gate.resume()
        let newer = await eventually { arrivals.lookup()("B") == 70 }
        XCTAssertTrue(newer)
        await settle()
        XCTAssertEqual(asked().count, 2)
    }

    // MARK: - Hidden works

    func testHiddenWorksHaveDatesWhileAllAreShown() async {
        serve(tree: tree(1), works: works(["B": 50], tag: "w1"), hidden: works(["A": 90], tag: "h1"))
        let (library, arrivals) = launch()
        await library.load()
        choose(.added, in: arrivals)
        let read = await eventually { arrivals.lookup()("B") == 50 }
        XCTAssertTrue(read)
        await settle()
        XCTAssertEqual(asked(hidden: true).count, 0)
        XCTAssertNil(arrivals.lookup()("A"))
        XCTAssertEqual(library.levelItems(path: "", sort: .added).map(\.path), ["B"])

        visibility.showAll = true
        let shown = await eventually { arrivals.lookup()("A") == 90 }
        XCTAssertTrue(shown)
        await settle()
        XCTAssertEqual(asked(hidden: true).count, 1)
        XCTAssertEqual(asked().count, 1, "only the hidden ones were missing")
        XCTAssertEqual(arrivals.lookup()("B"), 50)
        XCTAssertEqual(library.levelItems(path: "", sort: .added).map(\.path), ["A", "B"])

        visibility.showAll = false
        XCTAssertNil(arrivals.lookup()("A"))
        XCTAssertEqual(library.levelItems(path: "", sort: .added).map(\.path), ["B"])

        // Nothing of the hidden list stays on the device.
        let kept = KeptWorks(scopeProvider: { self.scope }, root: root)
        let listing = await kept.listing()
        XCTAssertEqual(listing?.works.map(\.id), ["B"])

        // Shown again by the reader: it stands where it belongs, without
        // waiting for the next new tree.
        visibility.testApply(owner: "o", revision: 2, roots: [])
        XCTAssertEqual(library.levelItems(path: "", sort: .added).map(\.path), ["A", "B"])
    }

    // MARK: - Without the server

    func testSavedDatesServeWithoutTheServer() async {
        serve(tree: tree(1), works: works(["B": 50], tag: "w1"))
        sort = .added
        let first = launch()
        await first.library.load()
        let read = await eventually { first.arrivals.lookup()("B") == 50 }
        XCTAssertTrue(read)

        StubURLProtocol.requests = []
        StubURLProtocol.failWith = .notConnectedToInternet
        let (library, arrivals) = launch()
        await library.load()
        let saved = await eventually { arrivals.lookup()("B") == 50 }
        XCTAssertTrue(saved)
        // Chosen once more while there is no server to ask.
        arrivals.chosen()
        let failed = await eventually { self.asked().count == 1 }
        XCTAssertTrue(failed)
        await settle()
        XCTAssertEqual(asked().count, 1, "not again before the server answers")
        XCTAssertEqual(arrivals.lookup()("B"), 50)

        StubURLProtocol.requests = []
        StubURLProtocol.failWith = nil
        serve(tree: unchanged, works: works(["B": 60], tag: "w2"))
        await library.load()
        let newer = await eventually { arrivals.lookup()("B") == 60 }
        XCTAssertTrue(newer)
        await library.load()
        await settle()
        XCTAssertEqual(asked().count, 1)

        StubURLProtocol.failWith = .notConnectedToInternet
        scope = "unit.test|b@b"
        XCTAssertNil(arrivals.lookup()("B"), "the account changed under it")
        let other = launch()
        await other.library.load()
        await settle()
        XCTAssertNil(other.arrivals.lookup()("B"))
    }

    /// While the library's drive is away the server says 0 for every time.
    func testTimesTheServerCannotTellDoNotReplaceKnownOnes() async {
        serve(tree: tree(1), works: works(["B": 50], tag: "w1"), hidden: works(["A": 90], tag: "h1"))
        sort = .added
        let (library, arrivals) = launch()
        visibility.showAll = true
        await library.load()
        let read = await eventually { arrivals.lookup()("B") == 50 && arrivals.lookup()("A") == 90 }
        XCTAssertTrue(read)
        await settle()

        StubURLProtocol.requests = []
        serve(tree: tree(2), works: works(["B": 0], tag: "w2"), hidden: works(["A": 0], tag: "h2"))
        await library.load()
        let again = await eventually { self.asked().count == 1 && self.asked(hidden: true).count == 1 }
        XCTAssertTrue(again)
        await settle()
        XCTAssertEqual(arrivals.lookup()("B"), 50)
        XCTAssertEqual(arrivals.lookup()("A"), 90)
        let kept = await KeptWorks(scopeProvider: { self.scope }, root: root).listing()
        XCTAssertEqual(kept?.arrivals["B"], 50)

        // Nothing is hidden any more: that is an answer.
        serve(tree: tree(3), works: works(["B": 50], tag: "w3"), hidden: works([:], tag: "h3"))
        await library.load()
        let gone = await eventually { arrivals.lookup()("A") == nil }
        XCTAssertTrue(gone)
    }

    /// Outside 全表示モード the hidden list grows old: what it told about a
    /// work that was unhidden gives way to the regular list.
    func testAnUnhiddenWorkFollowsTheRegularList() async {
        serve(tree: tree(1), works: works(["B": 50], tag: "w1"), hidden: works(["A": 90], tag: "h1"))
        sort = .added
        let (library, arrivals) = launch()
        visibility.showAll = true
        await library.load()
        let read = await eventually { arrivals.lookup()("B") == 50 && arrivals.lookup()("A") == 90 }
        XCTAssertTrue(read)
        visibility.testApply(owner: "o", revision: 2, roots: [])
        visibility.showAll = false
        XCTAssertEqual(arrivals.lookup()("A"), 90)

        // Its newest volume is gone.
        serve(tree: tree(2), works: works(["B": 50, "A": 10], tag: "w2"))
        await library.load()
        let newer = await eventually { arrivals.lookup()("A") == 10 }
        XCTAssertTrue(newer)
        XCTAssertEqual(library.levelItems(path: "", sort: .added).map(\.path), ["B", "A"])
    }
}
