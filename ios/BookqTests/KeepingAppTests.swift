import BookqCore
import SwiftUI
import XCTest
@testable import Bookq

/// The app itself on a device the test sets, signed in on a stubbed server
/// (`KeepingHarness.serve`). `book` was read, so it is wanted.
@MainActor
final class KeepingApp {
    static let server = "http://127.0.0.1:9"
    static let me = "keeping@bookq.test"
    static var scope: String { "127.0.0.1|\(me)" }

    let model: AppModel
    let device = StubDevice()
    let transfers = StubTransfers()
    /// Where the volumes of the account are.
    private let folder: URL
    private let hiddenLists: URL

    /// `owed`: the downloads that ran when the system ended the app.
    /// `hidden`: nil while it is not known.
    init(_ volumes: [(path: String, pages: Int)], isOnScreen: Bool = true,
         owed: [String] = [], hidden: [String]? = []) async throws {
        KeepingHarness.serve(volumes)
        let network = URLSessionConfiguration.ephemeral
        network.protocolClasses = [StubURLProtocol.self]
        hiddenLists = FileManager.default.temporaryDirectory
            .appendingPathComponent("keeping-app-\(UUID().uuidString)")
        let scope = Self.scope
        folder = OfflineStore(apiProvider: { nil }, scopeProvider: { scope }).directory
        // A run that was cut short leaves its pages: they would not be asked
        // for again.
        try? FileManager.default.removeItem(at: folder)
        if !owed.isEmpty {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let order = Courier.Order(scope: scope,
                                      downloads: owed.map { .init(path: $0, leaves: [$0]) })
            try JSONEncoder().encode(order)
                .write(to: folder.appendingPathComponent(Courier.orderFile))
        }
        for key in ["serverURL", AppConfig.keptGigabytesKey] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        model = AppModel(network: network, visibilityCache: hiddenLists, device: device,
                         transfers: transfers, isOnScreen: isOnScreen)
        model.config.serverURLString = Self.server
        seedSignIn()
        ReadingProgressStore(scopeProvider: { scope })
            .mergeRemote(path: "book", page: 0, total: 2, ts: 1000)
        if let hidden { hide(hidden, revision: 1) }
        model.configureAPI()
        await model.boot()
        XCTAssertEqual(model.phase, .ready)
        XCTAssertFalse(model.online.isOnline)
    }

    func seedSignIn() {
        let payload = Data(#"{"sub":"\#(Self.me)","name":"T","exp":4102444800}"#.utf8)
            .base64EncodedString().replacingOccurrences(of: "=", with: "")
        model.auth.testSeed(TokenPair(.init(
            access_token: "e30.\(payload).sig", token_type: "Bearer",
            expires_in: 3600, refresh_token: "")), origin: model.config.baseURL)
    }

    /// The server says that these works are hidden.
    func hide(_ roots: [String], revision: Int) {
        model.visibility.testApply(owner: "o", revision: revision, roots: roots)
    }

    func has(_ leaf: String) -> Bool { model.offline.isFullyDownloaded(leaf: leaf) }

    /// The downloads that are still to be taken up, as the next launch would
    /// find them.
    var owed: [String] {
        (try? Data(contentsOf: folder.appendingPathComponent(Courier.orderFile)))
            .flatMap { try? JSONDecoder().decode(Courier.Order.self, from: $0) }?
            .downloads.map(\.path) ?? []
    }

    var hasNote: Bool {
        FileManager.default.fileExists(
            atPath: folder.appendingPathComponent(Courier.orderFile).path)
    }

    func end() {
        for path in model.offline.downloading { model.offline.stop(path: path) }
        model.autoKeeper?.stop()
        model.library?.stopPolling()
        model.auth.logout()
        for key in ["serverURL", AppConfig.keptGigabytesKey,
                    ReadingProgressStore.storageKey(scope: Self.scope)] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        try? FileManager.default.removeItem(at: hiddenLists)
        try? FileManager.default.removeItem(at: folder)
        LibraryStore.removeSnapshot(host: "127.0.0.1")
    }
}

/// What `AppModel` tells the keeper and the courier, and when.
@MainActor
final class KeepingAppTests: XCTestCase {
    private static let volumes = [(path: "book", pages: 2), (path: "mine", pages: 3)]

    override func setUp() async throws { StubURLProtocol.reset() }
    override func tearDown() async throws { StubURLProtocol.reset() }

    private func start(isOnScreen: Bool = true, owed: [String] = [],
                       hidden: [String]? = []) async throws -> KeepingApp {
        StubURLProtocol.requests = []
        let app = try await KeepingApp(Self.volumes, isOnScreen: isOnScreen, owed: owed,
                                       hidden: hidden)
        addTeardownBlock { @MainActor in app.end() }
        return app
    }

    // MARK: - On the screen

    /// Started for the transfers, then found the server, then opened.
    func testALaunchForTheTransfersStartsNothing() async throws {
        let app = try await start(isOnScreen: false, owed: ["mine"])
        var replies = 0
        app.model.courier?.woken { replies += 1 }
        app.model.online.reportSuccess()
        await app.model.library?.load()
        await settle()
        XCTAssertEqual(app.model.autoKeeper?.targets, ["book"])
        XCTAssertEqual(KeepingHarness.hits(""), 0)
        XCTAssertEqual(app.owed, ["mine"])
        app.transfers.receiver?.transfersDelivered()
        XCTAssertEqual(replies, 1)

        app.model.appPhaseChanged(.active)
        let isThere = await eventually { app.has("mine") && app.has("book") }
        XCTAssertTrue(isThere)
        let isOver = await eventually { app.model.offline.downloading.isEmpty }
        XCTAssertTrue(isOver)
        XCTAssertEqual(app.owed, [])
        XCTAssertEqual(KeepingHarness.hits(""), 5)
    }

    /// The seat of the last launch waits as well, and is taken up once.
    func testASavedPairWaitsForTheScreen() async throws {
        PairBench.stubHTTP()
        let bench = await PairBench.open()
        addTeardownBlock { @MainActor in bench.tearDown() }
        let exchange = bench.exchange
        try await bench.startReading(as: .leader)
        await bench.relaunch(isOnScreen: false)
        let lines = exchange.lines.count
        bench.model.online.reportSuccess()
        bench.model.onlineRecovered()
        await settle()
        XCTAssertEqual(exchange.lines.count, lines, "nobody reads")
        XCTAssertNotNil(bench.savedSeat)

        bench.model.appPhaseChanged(.active)
        bench.model.scenePhaseChanged(.active)
        try await bench.acceptResume()
        let isBack = await eventually { bench.pair.projection?.ref?.name == "p1.png" }
        XCTAssertTrue(isBack)
        bench.model.onlineRecovered()
        bench.model.appPhaseChanged(.active)
        await settle()
        XCTAssertEqual(exchange.lines.count, lines + 1)
        XCTAssertEqual(exchange.heard("RESUME").count, 1)
    }

    // MARK: - The user's downloads

    func testADownloadGoesOnOnceTheServerIsFound() async throws {
        let app = try await start(owed: ["mine"])
        await settle()
        XCTAssertEqual(KeepingHarness.hits(""), 0)
        XCTAssertEqual(app.owed, ["mine"])
        app.model.online.reportSuccess()
        let isThere = await eventually { app.has("mine") }
        XCTAssertTrue(isThere)
        XCTAssertEqual(app.model.offline.records["mine"]?.isAutomatic, false)
        XCTAssertEqual(KeepingHarness.hits("mine"), 3)
    }

    /// The server no longer has the work: it is asked once, not for ever.
    func testADownloadThatCannotGoOnIsGivenUp() async throws {
        let app = try await start(owed: ["gone"])
        app.model.online.reportSuccess()
        let isTold = await eventually { app.model.offline.toast == "DL失敗" }
        XCTAssertTrue(isTold)
        await settle()
        XCTAssertEqual(StubURLProtocol.requests.filter {
            $0.request.url?.path == "/api/v1/images"
        }.count, 1)
        XCTAssertEqual(app.owed, [])
    }

    func testAHiddenDownloadWaitsUntilItIsShown() async throws {
        let app = try await start(owed: ["mine"], hidden: nil)
        app.model.online.reportSuccess()
        await settle()
        XCTAssertEqual(KeepingHarness.hits("mine"), 0, "nobody knows yet")
        XCTAssertEqual(app.owed, ["mine"])
        app.hide(["mine"], revision: 1)
        await settle()
        XCTAssertEqual(KeepingHarness.hits("mine"), 0)
        XCTAssertEqual(app.owed, ["mine"])
        XCTAssertNil(app.model.offline.toast)
        app.hide([], revision: 2)
        let isThere = await eventually { app.has("mine") }
        XCTAssertTrue(isThere)
        XCTAssertEqual(app.model.offline.toast, "DL完了")

        // 全表示モード shows it as well.
        let all = try await start(owed: ["mine"], hidden: ["mine"])
        all.model.online.reportSuccess()
        await settle()
        XCTAssertEqual(KeepingHarness.hits("mine"), 0)
        all.model.visibility.showAll = true
        all.hide(["mine"], revision: 2)
        let isShown = await eventually { all.has("mine") }
        XCTAssertTrue(isShown)
    }

    /// A download goes on when its work is hidden, but how it ends would tell
    /// that there is something.
    func testTheEndOfAHiddenDownloadIsNotTold() async throws {
        for (status, words) in [(200, "DL完了"), (404, "DL失敗")] {
            for (isHidden, showsAll) in [(false, false), (true, false), (true, true)] {
                let what = "\(status), hidden: \(isHidden), 全表示: \(showsAll)"
                let app = try await start()
                app.device.isExpensive = true
                let answer = AsyncGate()
                KeepingHarness.serve(Self.volumes, status: { $0 == "mine/p2.jpg" ? status : 200 },
                                     hold: { if $0 == "mine/p2.jpg" { await answer.wait() } })
                app.model.online.reportSuccess()
                app.model.offline.download(path: "mine", leaves: ["mine"])
                let isUnderway = await eventually { KeepingHarness.hits("mine", "p2") == 1 }
                XCTAssertTrue(isUnderway, what)
                app.model.visibility.showAll = showsAll
                if isHidden { app.hide(["mine"], revision: 2) }
                answer.resume()
                let isOver = await eventually { app.model.offline.downloading.isEmpty }
                XCTAssertTrue(isOver, what)
                XCTAssertEqual(app.model.offline.toast, isHidden && !showsAll ? nil : words, what)
                XCTAssertNil(app.model.notice, what)
            }
        }
    }

    // MARK: - Room, servers and readers

    func testChoosingLessRoomRemovesAtOnce() async throws {
        let app = try await start()
        app.device.isExpensive = true
        await app.model.library?.load()
        for (leaf, readAt) in [("x", 200), ("y", 100)] {
            app.model.offline.testPut(.init(
                folder: leaf, pageCount: 1, cachedCount: 1, bytes: 900_000_000, thumb: nil,
                names: ["p0.jpg"], addedAt: 1, lastReadAt: Int64(readAt), automatic: true))
        }
        app.model.autoKeeper?.replan()
        await settle()
        XCTAssertEqual(app.model.offline.records.count, 2, "4 GB hold both")
        app.model.chooseKeptGigabytes(1)
        let isGone = await eventually { app.model.offline.records.count == 1 }
        XCTAssertTrue(isGone)
        XCTAssertNotNil(app.model.offline.records["x"], "read last")
    }

    /// The keeper waits after a failure; these end the pause.
    func testNewsFromTheAppEndsThePause() async throws {
        let news: [(String, (AppModel) -> Void)] = [
            ("more room", { $0.chooseKeptGigabytes(8) }),
            ("the reader is gone", {
                $0.setReaderPresented(true)
                $0.setReaderPresented(false)
            }),
            ("the app is looked at", { $0.appPhaseChanged(.active) }),
        ]
        for (what, happen) in news {
            let app = try await start()
            KeepingHarness.serve(Self.volumes, status: { _ in 503 })
            await app.model.library?.load()
            let keeper = try XCTUnwrap(app.model.autoKeeper)
            let hasFailed = await eventually {
                KeepingHarness.hits("book") == 2 && !keeper.isFetching
            }
            XCTAssertTrue(hasFailed, what)
            KeepingHarness.serve(Self.volumes)
            keeper.replan()
            await settle()
            XCTAssertEqual(KeepingHarness.hits("book"), 2, "\(what): it did not wait")
            happen(app.model)
            let came = await eventually { app.has("book") }
            XCTAssertTrue(came, what)
        }
    }

    /// Nor does what was under way when the account goes.
    func testNoNoteOutlivesTheAccount() async throws {
        for goes in ["sign-out", "server switch", "expiry"] {
            let app = try await start()
            app.device.isExpensive = true
            let answer = AsyncGate()
            KeepingHarness.serve(Self.volumes, hold: { _ in await answer.wait() })
            app.model.online.reportSuccess()
            app.model.offline.download(path: "mine", leaves: ["mine"])
            let isUnderway = await eventually { KeepingHarness.hits("mine") == 1 }
            XCTAssertTrue(isUnderway, goes)
            app.model.appPhaseChanged(.background)
            XCTAssertEqual(app.owed, ["mine"], goes)
            switch goes {
            case "sign-out": app.model.logout()
            case "expiry":
                app.model.auth.logout()
                app.model.auth.onSessionExpired?()
            default:
                app.model.config.serverURLString = "http://127.0.0.1:19"
                app.model.serverURLChanged()
            }
            XCTAssertFalse(app.hasNote, goes)
            // Leaving once more, before the download has noticed.
            app.model.appPhaseChanged(.active)
            app.model.appPhaseChanged(.background)
            XCTAssertFalse(app.hasNote, goes)
            answer.resume()
            await settle()
            XCTAssertFalse(app.hasNote, goes)
            XCTAssertEqual(app.transfers.active.count, 0, goes)
        }
    }

    /// What one server could not give, the next one is asked for.
    func testAnotherServerIsAskedAfresh() async throws {
        let app = try await start()
        KeepingHarness.serve(Self.volumes, status: { $0 == "book/p0.jpg" ? 404 : 200 })
        await app.model.library?.load()
        for asked in [1, 2, 2] {
            let isAsked = await eventually { KeepingHarness.hits("book", "p0") == asked }
            XCTAssertTrue(isAsked)
            await settle()
            app.model.autoKeeper?.treeChanged()
        }
        await settle()
        XCTAssertEqual(KeepingHarness.hits("book", "p0"), 2, "it said twice that it cannot")

        KeepingHarness.serve(Self.volumes)
        app.model.config.serverURLString = "http://127.0.0.1:19"
        app.model.serverURLChanged()
        app.seedSignIn()
        app.model.didLogin()
        app.hide([], revision: 1)
        await app.model.library?.load()
        let isThere = await eventually { app.has("book") }
        XCTAssertTrue(isThere)
    }

    /// The shared reader is a reader: what is open in it stays, and opening
    /// it takes back an earlier delete.
    func testTheSharedReaderCountsAsReading() async throws {
        let leaf = PairExchange.Book().folder
        let nodes = KeepingHarness.nodes([(path: leaf, pages: 4), (path: "other", pages: 1)])
        let tree = StubURLProtocol.json(["kind": "tree", "generation": 1, "nodes": nodes])
        let png = PairBench.pagePNG
        StubURLProtocol.handler = { request in
            request.url?.path == "/api/v1/tree" ? tree
                : PairBench.answer(request, hidden: [], page: 200, png: png)
        }
        let bench = await PairBench.open()
        let model = bench.model, offline = bench.model.offline
        let folder = offline.directory
        addTeardownBlock { @MainActor in
            bench.tearDown()
            try? FileManager.default.removeItem(at: folder)
        }
        let keeper = try XCTUnwrap(model.autoKeeper)
        await model.library?.load()
        /// Two volumes nobody wants, one too many for 4 GB; the shared one
        /// was read longer ago.
        func fill() {
            for (path, readAt) in [(leaf, 1), ("other", 2)] {
                offline.testPut(.init(
                    folder: path, pageCount: 4, cachedCount: 4, bytes: 2_500_000_000, thumb: nil,
                    names: ["p0.jpg"], addedAt: 1, lastReadAt: Int64(readAt), automatic: true))
            }
            keeper.replan()
        }
        fill()
        offline.delete(path: leaf, leaves: [leaf])
        XCTAssertTrue(keeper.isDeleted(leaf))

        try await bench.startReading(as: .follower)
        XCTAssertTrue(model.showsPairedReader)
        let isOpened = await eventually { !keeper.isDeleted(leaf) }
        XCTAssertTrue(isOpened)
        fill()
        var isGone = await eventually { offline.records.count == 1 }
        XCTAssertTrue(isGone)
        XCTAssertNotNil(offline.records[leaf], "it is being read")

        model.suppressPairedReader()
        XCTAssertFalse(model.showsPairedReader)
        await settle(0.05)
        fill()
        isGone = await eventually { offline.records.count == 1 }
        XCTAssertTrue(isGone)
        XCTAssertNotNil(offline.records["other"], "the reader is closed")
    }

    /// Closing it is a reason to try again, as with any reader.
    func testClosingTheSharedReaderEndsThePause() async throws {
        let nodes = KeepingHarness.nodes([(path: PairExchange.Book().folder, pages: 4),
                                          (path: "other", pages: 2)])
        let tree = StubURLProtocol.json(["kind": "tree", "generation": 1, "nodes": nodes])
        let png = PairBench.pagePNG
        func serve(other status: Int) {
            StubURLProtocol.handler = { request in
                let path = request.url?.path ?? ""
                if path == "/api/v1/tree" { return tree }
                let page = path.hasPrefix("/view/other/") ? status : 200
                return PairBench.answer(request, hidden: [], page: page, png: png)
            }
        }
        serve(other: 503)
        let device = StubDevice()
        let bench = await PairBench.open(device: device)
        let model = bench.model
        let folder = model.offline.directory
        addTeardownBlock { @MainActor in
            bench.tearDown()
            try? FileManager.default.removeItem(at: folder)
        }
        let keeper = try XCTUnwrap(model.autoKeeper)
        model.progress.mergeRemote(path: "other", page: 0, total: 2, ts: 1000)
        await model.library?.load()
        let hasFailed = await eventually {
            KeepingHarness.hits("other") == 2 && !keeper.isFetching
        }
        XCTAssertTrue(hasFailed)
        try await bench.startReading(as: .follower)
        XCTAssertTrue(model.showsPairedReader)
        serve(other: 200)
        keeper.replan()
        await settle()
        XCTAssertEqual(KeepingHarness.hits("other"), 2, "it waits")
        model.suppressPairedReader()
        let came = await eventually { model.offline.isFullyDownloaded(leaf: "other") }
        XCTAssertTrue(came)
    }
}
