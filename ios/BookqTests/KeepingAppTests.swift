import BookqCore
import SwiftUI
import XCTest
@testable import Bookq

/// The app itself on a device the test sets, signed in on a stubbed server
/// (`KeepingHarness.serve`). `book` was read, so it is wanted.
@MainActor
final class KeepingApp {
    static let server = "http://127.0.0.1:9"
    nonisolated static let me = "keeping@bookq.test"
    static var scope: String { "127.0.0.1|\(me)" }

    let model: AppModel
    let device = StubDevice()
    let transfers = StubTransfers()
    /// Where the volumes of the account are.
    private let folder: URL
    private let hiddenLists: URL

    /// `owed`: the downloads that ran when the system ended the app.
    /// `hidden`: nil while it is not known. `hasShelf`: the last launch saw
    /// the volumes. `answer`: what the server says instead.
    init(_ volumes: [(path: String, pages: Int)], isOnScreen: Bool = true,
         owed: [String] = [], hidden: [String]? = [], hasShelf: Bool = false,
         refreshToken: String = "",
         answer: (@Sendable (URLRequest) -> StubURLProtocol.Response)? = nil) async throws {
        KeepingHarness.serve(volumes)
        if hasShelf { await LibraryStore(api: StubURLProtocol.api(host: "127.0.0.1")).load() }
        StubURLProtocol.requests = []
        if let answer { StubURLProtocol.asyncHandler = { answer($0) } }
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
        model = AppModel(network: network, visibilityCache: hiddenLists,
                         auth: AuthManager(session: StubURLProtocol.session()), device: device,
                         transfers: transfers, isOnScreen: isOnScreen)
        model.config.serverURLString = Self.server
        seedSignIn(refreshToken: refreshToken)
        ReadingProgressStore(scopeProvider: { scope })
            .mergeRemote(path: "book", page: 0, total: 2, ts: 1000)
        if let hidden { hide(hidden, revision: 1) }
        model.configureAPI()
        await model.boot()
        XCTAssertEqual(model.phase, .ready)
        XCTAssertFalse(model.online.isOnline)
    }

    nonisolated static func accessToken(_ signature: String = "sig") -> String {
        let payload = Data(#"{"sub":"\#(me)","name":"T","exp":4102444800}"#.utf8)
            .base64EncodedString().replacingOccurrences(of: "=", with: "")
        return "e30.\(payload).\(signature)"
    }

    func seedSignIn(refreshToken: String = "") {
        model.auth.testSeed(TokenPair(.init(
            access_token: Self.accessToken(), token_type: "Bearer",
            expires_in: 3600, refresh_token: refreshToken)), origin: model.config.baseURL)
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
                       hidden: [String]? = [], hasShelf: Bool = false,
                       refreshToken: String = "") async throws -> KeepingApp {
        let app = try await KeepingApp(Self.volumes, isOnScreen: isOnScreen, owed: owed,
                                       hidden: hidden, hasShelf: hasShelf,
                                       refreshToken: refreshToken)
        addTeardownBlock { @MainActor in app.end() }
        return app
    }

    // MARK: - On the screen

    /// Started for the transfers, then found the server, then opened.
    func testALaunchForTheTransfersStartsNothing() async throws {
        let app = try await start(isOnScreen: false, owed: ["mine"], hasShelf: true)
        var replies = 0
        app.model.courier?.woken { replies += 1 }
        app.model.online.reportSuccess()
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

    /// The sign-in has run out by the time the transfers end. Renewing it in
    /// a launch that is stopped before the answer comes would lose it.
    func testALaunchForTheTransfersKeepsTheSignIn() async throws {
        for isTaken in [true, false] {
            let app = try await KeepingApp(Self.volumes, isOnScreen: false, refreshToken: "r1",
                                           answer: Self.signInRanOut(isTaken: isTaken))
            defer { app.end() }
            var replies = 0
            app.model.courier?.woken { replies += 1 }
            app.transfers.receiver?.transfersDelivered()
            app.model.appPhaseChanged(.background)
            await settle()
            XCTAssertEqual(replies, 1)
            XCTAssertEqual(StubURLProtocol.requests.map { $0.request.url!.path }, [])
            XCTAssertEqual(app.model.phase, .ready)

            // Opened after all: it asks at once, and once.
            app.model.appPhaseChanged(.inactive)
            app.model.appPhaseChanged(.active)
            let isAsked = await eventually { StubURLProtocol.hits(path: "api/v1/auth/token") == 1 }
            XCTAssertTrue(isAsked)
            let isKnown = await eventually { app.model.phase == (isTaken ? .ready : .login) }
            XCTAssertTrue(isKnown)
            let isRepeated = await eventually {
                StubURLProtocol.hits(path: "api/v1/version") == (isTaken ? 2 : 1)
            }
            XCTAssertTrue(isRepeated)
            await settle()
            XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/version"), isTaken ? 2 : 1)
            XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/auth/token"), 1)
            XCTAssertEqual(app.model.auth.user?.email, isTaken ? KeepingApp.me : nil)
        }
    }

    /// The system can connect the window as well, behind the screen. What it
    /// shows then asks like at any launch: the shelf (`MainTabView`), its
    /// covers, and the book that was being read.
    func testAWindowBehindTheScreenKeepsTheSignIn() async throws {
        for isTaken in [true, false] {
            let app = try await KeepingApp(Self.volumes, isOnScreen: false, refreshToken: "r1",
                                           answer: Self.signInRanOut(isTaken: isTaken))
            defer { app.end() }
            let api = try XCTUnwrap(app.model.api)
            app.model.online.start()
            app.model.onlineRecovered()
            let book = Task { try await api.imageListing(folder: "book") }
            let page = Task {
                try await api.imageData(url: api.pageURL(folder: "book", name: "p0.jpg",
                                                        original: false))
            }
            let givenUp = Task { try await api.imageListing(folder: "mine") }
            await settle()
            XCTAssertEqual(StubURLProtocol.requests.map { $0.request.url!.path }, [])
            XCTAssertEqual(app.model.phase, .ready)
            XCTAssertNil(app.model.library?.error)
            givenUp.cancel()
            do {
                _ = try await givenUp.value
                XCTFail("it was cancelled")
            } catch {
                XCTAssertEqual((error as? URLError)?.code, .cancelled)
            }

            // Opened after all: everything goes out by itself.
            app.model.appPhaseChanged(.inactive)
            if isTaken {
                let names = try await book.value.images, bytes = try await page.value
                XCTAssertEqual(names, KeepingHarness.names(2))
                XCTAssertEqual(bytes.count, 10)
                let isThere = await eventually {
                    app.model.online.isOnline && app.model.library?.tree.count == 2
                }
                XCTAssertTrue(isThere, "\(app.model.online.state)")
                XCTAssertNil(app.model.library?.error)
                // The last that `onlineRecovered` asks for.
                let isOver = await eventually {
                    StubURLProtocol.hits(path: "api/v1/reading-positions") > 0
                }
                XCTAssertTrue(isOver)
            }
            let isKnown = await eventually { app.model.phase == (isTaken ? .ready : .login) }
            XCTAssertTrue(isKnown)
            XCTAssertEqual(app.model.auth.user?.email, isTaken ? KeepingApp.me : nil)
            // A sign-in is good for one renewal.
            XCTAssertEqual(renewals.filter { $0 == "r1" }.count, 1)
            _ = await (book.result, page.result)
            await settle()
        }
    }

    /// Half of the book being read is on the device, and the shelf does not
    /// know its pages. The half must not pass for all of it because nobody
    /// could be asked behind the screen.
    func testABookOpenedBehindTheScreenIsWhole() async throws {
        let app = try await KeepingApp([(path: "book", pages: 0)], isOnScreen: false,
                                       hasShelf: true,
                                       answer: KeepingHarness.answers(Self.volumes))
        addTeardownBlock { @MainActor in app.end() }
        let offline = app.model.offline, names = KeepingHarness.names(2)
        try FileManager.default.createDirectory(at: offline.dirURL(for: "book"),
                                                withIntermediateDirectories: true)
        try Data(count: 10).write(to: offline.fileURL(folder: "book", name: names[0]))
        offline.testPut(.init(folder: "book", pageCount: 2, cachedCount: 1, bytes: 10,
                              thumb: names[0], names: names, addedAt: 1, lastReadAt: 1))
        let suite = "keeping-app-\(UUID().uuidString)"
        let prefs = ReaderPreferences(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let session = ReaderSession(path: "book", deps: .init(model: app.model), prefs: prefs)
        addTeardownBlock { @MainActor in
            session.close()
            UserDefaults().removePersistentDomain(forName: suite)
        }
        let load = Task { await session.load(viewport: CGSize(width: 390, height: 844)) }
        // Longer than `ReaderSession.offlineListingCap`.
        await settle(4.5)
        XCTAssertEqual(session.loadState, .loading)
        XCTAssertEqual(StubURLProtocol.requests.count, 0)

        app.model.appPhaseChanged(.active)
        await load.value
        XCTAssertEqual(session.loadState, .ready)
        XCTAssertEqual(session.work?.images.map(\.name), names)
        // The image pipeline is everybody's: what the reader has asked it for
        // must be over before the next test.
        session.close()
        await settle()
    }

    // MARK: - Behind the screen

    /// The app leaves the screen, and is done with it.
    private func leave(_ app: KeepingApp, line: UInt = #line) async {
        app.model.appPhaseChanged(.background)
        let isQuiet = await eventually { !app.model.screenGate.isOpen }
        XCTAssertTrue(isQuiet, line: line)
    }

    /// Hours later the line is there and the sign-in has run out.
    private func signInRunsOut() {
        let answer = Self.signInRanOut(isTaken: true)
        StubURLProtocol.isUnanswered = nil
        StubURLProtocol.asyncHandler = { answer($0) }
        StubURLProtocol.requests = []
    }

    private var paths: [String] { StubURLProtocol.requests.map { $0.request.url!.path } }

    /// The app stays in memory, and the system wakes it when the transfers
    /// are over. What was to be tried again long ago is due then, maybe
    /// before the app hears of the transfers.
    func testARetryDueBehindTheScreenKeepsTheSignIn() async throws {
        let app = try await start(refreshToken: "r1")
        let sync = try XCTUnwrap(app.model.progress.sync), due = AsyncGate()
        sync.sleep = { _ in await due.wait() }
        StubURLProtocol.isUnanswered = { $0.httpMethod == "PUT" }
        app.model.progress.record(path: "mine", page: 1, total: 3)
        await leave(app)
        sync.flush()
        XCTAssertTrue(sync.isSending)
        await settle()
        XCTAssertFalse(paths.contains("/api/v1/reading-positions"), "that was too late")
        app.model.appPhaseChanged(.active)
        let isTried = await eventually {
            self.paths.contains("/api/v1/reading-positions") && !sync.isSending
        }
        XCTAssertTrue(isTried)
        await leave(app)

        signInRunsOut()
        due.resume()
        let pair = Task { await app.model.pair.renewToken?() }
        await settle()
        XCTAssertTrue(sync.isSending, "it was due")
        var replies = 0
        app.model.courier?.woken { replies += 1 }
        app.transfers.receiver?.transfersDelivered()
        XCTAssertEqual(replies, 1)
        await settle()
        XCTAssertEqual(paths, [])

        // Opened at last: it goes out by itself, and the sign-in holds.
        app.model.appPhaseChanged(.inactive)
        let isSaved = await eventually { app.model.progress.entries["mine"]?.unsent != true }
        XCTAssertTrue(isSaved)
        await pair.value
        XCTAssertEqual(app.model.auth.user?.email, KeepingApp.me)
        XCTAssertEqual(renewals.filter { $0 == "r1" }.count, 1)
    }

    /// The answer to a request from before can come after the app has left.
    func testALateAnswerBehindTheScreenKeepsTheSignIn() async throws {
        let app = try await start(refreshToken: "r1")
        let api = try XCTUnwrap(app.model.api), late = AsyncGate()
        signInRunsOut()
        let answer = Self.signInRanOut(isTaken: true)
        StubURLProtocol.asyncHandler = { request in
            if request.url!.path == "/api/v1/images" { await late.wait() }
            return answer(request)
        }
        let listing = Task { try await api.imageListing(folder: "book") }
        let isOut = await eventually { StubURLProtocol.hits(path: "api/v1/images") == 1 }
        XCTAssertTrue(isOut)
        await leave(app)
        late.resume()
        await settle()
        XCTAssertEqual(paths, ["/api/v1/images"])

        app.model.appPhaseChanged(.active)
        let names = try await listing.value.images
        XCTAssertEqual(names, KeepingHarness.names(2))
        XCTAssertEqual(renewals, ["r1"])
    }

    /// What the app sends as it leaves still goes, with a new sign-in when it
    /// takes one: the page being read, and a note of a moment ago.
    func testWhatIsSentOnLeavingStillGoes() async throws {
        for what in ["page", "note"] {
            let app = try await start(refreshToken: "r1")
            signInRunsOut()
            let answer = Self.signInRanOut(isTaken: true)
            StubURLProtocol.asyncHandler = { request in
                // Longer than the app takes to leave.
                if ["/api/v1/reading-positions", "/api/v1/reader-state"].contains(request.url!.path) {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
                return answer(request)
            }
            if what == "page" { app.model.progress.record(path: "mine", page: 1, total: 3) }
            if what == "note" {
                app.model.notes.sync?.sleep = { _ in try await Task.sleep(nanoseconds: 300_000_000) }
                let page = PageRef(name: "p0.jpg", folder: "mine")
                app.model.notes.set([(PageNote.bookmark.key(for: page), .object([:]))])
            }
            app.model.appPhaseChanged(.background)
            // The reader hears of it on its own.
            if what == "page" { app.model.progress.sync?.flush() }
            let isQuiet = await eventually { !app.model.screenGate.isOpen }
            XCTAssertTrue(isQuiet, what)
            XCTAssertEqual(renewals, ["r1"], what)
            if what == "page" {
                XCTAssertNotEqual(app.model.progress.entries["mine"]?.unsent, true)
            } else {
                XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/reader-state"), 3,
                               "refused, asked again and sent")
            }
            app.end()
        }
    }

    /// The control centre does not make the app leave. Opened and closed
    /// again before it was active, it has left all the same.
    func testTheAppIsHereUntilItIsBehindTheScreen() async throws {
        let app = try await start(isOnScreen: false)
        let api = try XCTUnwrap(app.model.api)
        func check(asks: Bool, line: UInt = #line) async {
            StubURLProtocol.requests = []
            let listing = Task { try await api.imageListing(folder: "book") }
            defer { listing.cancel() }
            if !asks { await settle() }
            let isAsked = await eventually(within: asks ? 5 : 0) { paths.contains("/api/v1/images") }
            XCTAssertEqual(isAsked, asks, line: line)
        }
        app.model.appPhaseChanged(.inactive)
        await leave(app)
        await check(asks: false)
        app.model.appPhaseChanged(.inactive)
        app.model.appPhaseChanged(.active)
        app.model.appPhaseChanged(.inactive)
        await settle()
        await check(asks: true)
        // Back before it was done with leaving, and gone again.
        app.model.appPhaseChanged(.background)
        app.model.appPhaseChanged(.inactive)
        await settle()
        await check(asks: true)
        await leave(app)
        await check(asks: false)
    }

    /// The refresh tokens that were used.
    private var renewals: [String] {
        StubURLProtocol.requests.compactMap {
            StubURLProtocol.decodedBody($0)?["refresh_token"] as? String
        }
    }

    /// The access token is no longer good. `isTaken`: the server renews it.
    private static func signInRanOut(isTaken: Bool)
        -> @Sendable (URLRequest) -> StubURLProtocol.Response {
        let new = KeepingApp.accessToken("new"), others = KeepingHarness.answers(volumes)
        return { request in
            switch request.url!.path {
            case "/api/v1/auth/token":
                return isTaken ? StubURLProtocol.json([
                    "access_token": new, "token_type": "Bearer", "expires_in": 3600,
                    "refresh_token": "r2"]) : .init(status: 400, body: Data())
            case "/api/v1/health":
                return others(request)
            case _ where request.value(forHTTPHeaderField: "Authorization") != "Bearer \(new)":
                return .init(status: 401, body: Data())
            case "/api/v1/version":
                return StubURLProtocol.json(["version": "test", "api": "v1"])
            case "/api/v1/reading-positions" where request.httpMethod == "PUT":
                return StubURLProtocol.json(["status": "ok"])
            case "/api/v1/reader-state":
                return StubURLProtocol.json(["rev": 1, "items": [Any]()])
            default:
                return others(request)
            }
        }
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

        // With a window, but behind the screen.
        bench.model.appPhaseChanged(.background)
        await settle()
        XCTAssertEqual(exchange.lines.count, lines, "nobody reads")
        // The server is asked a moment before the app is in front.
        let probes = StubURLProtocol.hits(path: "api/v1/version")
        bench.model.appPhaseChanged(.inactive)
        let isAsked = await eventually { StubURLProtocol.hits(path: "api/v1/version") > probes }
        XCTAssertTrue(isAsked)
        await settle()
        XCTAssertEqual(exchange.lines.count, lines, "not in front yet")
        XCTAssertNotNil(bench.savedSeat)

        bench.model.appPhaseChanged(.active)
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

    /// The server is well, but answers this with 503 whenever it is asked.
    /// That looks like a line that broke, but not forever.
    func testADownloadTheServerNeverAnswersIsGivenUp() async throws {
        let app = try await start(owed: ["mine"])
        let answer = KeepingHarness.answers(Self.volumes)
        StubURLProtocol.asyncHandler = { request in
            request.url!.path == "/api/v1/images" ? .init(status: 503, body: Data()) : answer(request)
        }
        var told = 0
        app.model.offline.mayTell = { _ in
            told += 1
            return true
        }
        app.model.online.reportSuccess()
        let isTold = await eventually { told > 0 }
        XCTAssertTrue(isTold)
        await settle()
        XCTAssertEqual(told, 1)
        XCTAssertEqual(app.model.offline.toast, "DL失敗")
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/images"), 3)
        XCTAssertEqual(app.owed, [])
        XCTAssertTrue(app.model.online.isOnline)
    }

    /// The courier waits for the answer to any renewal, whoever asked.
    func testTheCourierKnowsOfEveryRenewal() async throws {
        let app = try await start()
        app.model.auth.testSeed(TokenPair(.init(
            access_token: "e30.e30.sig", token_type: "Bearer", expires_in: 3600,
            refresh_token: "r1")), origin: app.model.config.baseURL)
        let answer = AsyncGate(), others = KeepingHarness.answers(Self.volumes)
        StubURLProtocol.asyncHandler = { request in
            if request.url!.path == "/api/v1/auth/token" { await answer.wait() }
            return others(request)
        }
        XCTAssertEqual(app.model.courier?.isRenewing, false)
        async let renewed = app.model.auth.refreshAccessToken()
        let isOut = await eventually { StubURLProtocol.hits(path: "api/v1/auth/token") == 1 }
        XCTAssertTrue(isOut)
        XCTAssertEqual(app.model.courier?.isRenewing, true)
        answer.resume()
        _ = await renewed
        XCTAssertEqual(app.model.courier?.isRenewing, false)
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

    /// Nor is it told that one which was taken up again is given up.
    func testGivingUpAHiddenDownloadIsNotTold() async throws {
        for isHidden in [true, false] {
            let app = try await start(owed: ["mine"], hidden: ["mine"])
            let answer = AsyncGate(), others = KeepingHarness.answers(Self.volumes)
            StubURLProtocol.asyncHandler = { request in
                guard request.url!.path == "/api/v1/images" else { return others(request) }
                await answer.wait()
                return .init(status: 404, body: Data())
            }
            app.model.visibility.showAll = true
            app.model.online.reportSuccess()
            let isResumed = await eventually { StubURLProtocol.hits(path: "api/v1/images") == 1 }
            XCTAssertTrue(isResumed)
            if isHidden { app.model.visibility.showAll = false }
            answer.resume()
            let isGivenUp = await eventually {
                app.owed.isEmpty && app.model.offline.downloading.isEmpty
            }
            XCTAssertTrue(isGivenUp)
            await settle()
            XCTAssertEqual(app.model.offline.toast, isHidden ? nil : "DL失敗")
            XCTAssertNil(app.model.notice)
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
            XCTAssertTrue(app.model.screenGate.isOpen, "\(goes): it still hands over")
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
            XCTAssertFalse(app.model.screenGate.isOpen, goes)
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

    // MARK: - With a reader open

    /// Out of reach, a volume that was kept opens like one the server sends:
    /// a long page in pieces, and every page on the paper chosen now, all of
    /// it made from the pages on the device.
    func testLongPagesAndPaperComeFromTheDevice() async throws {
        let app = try await start()
        let long = Self.bands(CGSize(width: 400, height: 6000))
        let plain = Self.bands(CGSize(width: 400, height: 600))
        let answer = KeepingHarness.answers(Self.volumes)
        StubURLProtocol.asyncHandler = { request in
            switch request.url!.path {
            case "/view/book/p0.jpg": return .init(status: 200, body: long)
            case "/view/book/p1.jpg": return .init(status: 200, body: plain)
            default: return answer(request)
            }
        }
        app.model.online.reportSuccess()
        await app.model.library?.load()
        let isKept = await eventually { app.has("book") }
        XCTAssertTrue(isKept)
        XCTAssertEqual(app.model.offline.records["book"]?.isAutomatic, true)

        KeepingHarness.serve(Self.volumes, isReachable: false)
        _ = await app.model.online.reportFail()?.value
        XCTAssertFalse(app.model.online.isOnline)
        StubURLProtocol.requests = []
        let suite = "keeping-app-\(UUID().uuidString)"
        let prefs = ReaderPreferences(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        prefs.paper = .night
        let session = ReaderSession(path: "book", deps: .init(model: app.model), prefs: prefs)
        let controller = ReaderPagerController(session: session, onClose: {})
        addTeardownBlock { @MainActor in
            controller.teardown()
            session.close()
            UserDefaults().removePersistentDomain(forName: suite)
        }
        session.setDisplayScale(2)
        controller.loadViewIfNeeded()
        await session.load(viewport: CGSize(width: 390, height: 844))
        XCTAssertEqual(session.loadState, .ready)
        controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        controller.view.layoutIfNeeded()

        /// The pictures of page `idx` on the screen, and where on the page
        /// the middle of each is (0 to 1).
        func pictures(_ idx: Int) -> [(view: PageImageView, height: CGFloat)] {
            if idx == 0 {
                guard let strip = controller.currentStripView, let content = strip.content
                else { return [] }
                return strip.pieces.map {
                    ($1, (CGFloat($0) + 0.5) / CGFloat(content.layout.pieceCount))
                }
            }
            let url = session.pageURL(idx)
            return controller.pagerScrollView.subviews.compactMap { $0 as? SpreadView }
                .flatMap(\.subviews).compactMap { $0 as? PageImageView }
                .filter { $0.request?.url == url }.map { ($0, 0.5) }
        }
        for (paper, tone, idx) in [(ReaderPaper.night, Tone.night, 0), (.cream, .cream, 0),
                                   (.cream, .cream, 1), (.white, .white, 1)] {
            let what = "page \(idx) on \(paper)"
            session.goTo(page: idx, animated: false)
            session.setPaper(paper)
            let isShown = await eventually(within: 30) {
                let all = pictures(idx)
                return !all.isEmpty && all.allSatisfy {
                    $0.view.showsOwnImage && $0.view.shownTone == tone && !$0.view.isLoading
                }
            }
            XCTAssertTrue(isShown, what)
            for picture in pictures(idx) {
                let ink = Int((Self.gray(at: picture.height) * 255).rounded())
                let shown = try XCTUnwrap(Self.gray(of: picture.view.displayedImage), what)
                XCTAssertEqual(shown, CGFloat(tone.tables.red[ink]) / 255, accuracy: 0.03, what)
            }
        }
        XCTAssertEqual(session.work?.longStrips, [0])
        XCTAssertEqual(KeepingHarness.hits("book"), 0, "the server was asked for a page")
    }

    /// A different grey for each tenth of the page.
    private static func gray(at height: CGFloat) -> CGFloat {
        (0.5 + min((height * 10).rounded(.down), 9)) / 10
    }

    private static func bands(_ size: CGSize) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format)
            .jpegData(withCompressionQuality: 0.8) { context in
                for band in 0..<10 {
                    UIColor(white: gray(at: (CGFloat(band) + 0.5) / 10), alpha: 1).setFill()
                    context.fill(CGRect(x: 0, y: size.height * CGFloat(band) / 10,
                                        width: size.width, height: size.height / 10))
                }
            }
    }

    /// The red of the pixel in the middle.
    private static func gray(of image: UIImage?) -> CGFloat? {
        guard let picture = image?.cgImage,
              let part = picture.cropping(to: CGRect(x: picture.width / 2, y: picture.height / 2,
                                                     width: 1, height: 1)) else { return nil }
        var pixel: [UInt8] = [0, 0, 0, 0]
        guard let context = CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.draw(part, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return CGFloat(pixel[0]) / 255
    }

    /// The reader has fallen asleep over the book: the app goes dark and
    /// keeps on fetching, the device turns its screen off, and then the
    /// system fetches until somebody is back.
    func testAReaderFallingAsleepStopsNothing() async throws {
        let app = try await start()
        let first = AsyncGate(), second = AsyncGate()
        KeepingHarness.serve(Self.volumes, hold: { page in
            if page == "mine/p0.jpg" { await first.wait() }
            if page == "mine/p1.jpg" { await second.wait() }
        })
        app.model.progress.mergeRemote(path: "mine", page: 0, total: 3, ts: 2000)
        app.model.online.reportSuccess()
        await app.model.library?.load()
        let isUnderway = await eventually { KeepingHarness.hits("mine", "p0") == 1 }
        XCTAssertTrue(isUnderway)

        let clock = ManualClock()
        let vigil = Vigil(patience: 300, sleep: { try await clock.sleep($0) },
                          idleTimer: IdleTimer(isDisabled: { false }, disable: { _ in }))
        let session = ReaderSession(path: "mine", deps: .init(model: app.model, vigil: vigil),
                                    prefs: .shared)
        addTeardownBlock { @MainActor in session.close() }
        app.model.setReaderPresented(true)
        session.activate()
        let isWatched = await eventually { clock.sleeping == 1 }
        XCTAssertTrue(isWatched)
        clock.advance(by: 300)
        let isDark = await eventually { vigil.isAsleep }
        XCTAssertTrue(isDark)
        first.resume()
        let goesOn = await eventually { KeepingHarness.hits("mine", "p1") == 1 }
        XCTAssertTrue(goesOn, "nothing is fetched in the dark")
        // Then the app has nothing left to fetch by itself.
        app.device.isExpensive = true
        second.resume()
        let isIdle = await eventually { app.model.autoKeeper?.isFetching == false }
        XCTAssertTrue(isIdle)
        XCTAssertEqual(app.model.offline.records["mine"]?.cachedCount, 2)

        vigil.sceneChanged(to: .background)
        app.model.appPhaseChanged(.background)
        let rest = ["mine/p2.jpg", "book/p0.jpg", "book/p1.jpg"]
        let isHandedOver = await eventually { app.transfers.active.map(\.page) == rest }
        XCTAssertTrue(isHandedOver, "\(app.transfers.pages)")
        XCTAssertTrue(vigil.isAsleep)
        try app.transfers.end(0, status: 200)
        XCTAssertTrue(app.has("mine"))

        app.device.isExpensive = false
        vigil.sceneChanged(to: .active)
        app.model.appPhaseChanged(.active)
        XCTAssertFalse(vigil.isAsleep)
        let isWhole = await eventually { app.has("book") }
        XCTAssertTrue(isWhole)
        XCTAssertEqual(app.transfers.active.count, 0)
        XCTAssertEqual(KeepingHarness.hits("mine", "p2"), 0, "it was here already")
    }

    // MARK: - Another server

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

    /// It stays open from chapter to chapter: the one on screen and the one
    /// before are being read, the others not.
    func testTheSharedReaderLeavesChaptersBehind() async throws {
        let chapters = (1...3).map { "作品A/第\($0)話" }
        let tree = StubURLProtocol.json([
            "kind": "tree", "generation": 1,
            "nodes": KeepingHarness.nodes(chapters.map { ($0, 4) })])
        let png = PairBench.pagePNG
        StubURLProtocol.handler = { request in
            request.url?.path == "/api/v1/tree" ? tree
                : PairBench.answer(request, hidden: [], page: 200, png: png)
        }
        let bench = await PairBench.open()
        let offline = bench.model.offline
        let folder = offline.directory
        addTeardownBlock { @MainActor in
            bench.tearDown()
            try? FileManager.default.removeItem(at: folder)
        }
        let keeper = try XCTUnwrap(bench.model.autoKeeper)
        await bench.model.library?.load()
        for chapter in chapters {
            offline.testPut(.init(
                folder: chapter, pageCount: 4, cachedCount: 4, bytes: 1_000_000_000, thumb: nil,
                names: ["p0.jpg"], addedAt: 1, lastReadAt: 1, automatic: true))
        }
        try await bench.startReading(as: .follower, .init(folder: chapters[0]))
        // There and back again leaves none.
        for (epoch, n) in [1, 0, 1, 2].enumerated() {
            await bench.share(.init(folder: chapters[n], epoch: epoch + 2))
            let isThere = await eventually {
                bench.pair.projection?.chapterFolder == chapters[n]
            }
            XCTAssertTrue(isThere, chapters[n])
            await settle(0.05)
        }
        offline.testPut(.init(
            folder: "other", pageCount: 4, cachedCount: 4, bytes: 2_000_000_000, thumb: nil,
            names: ["p0.jpg"], addedAt: 1, lastReadAt: .max, automatic: true))
        keeper.replan()
        let isGone = await eventually { offline.records[chapters[0]] == nil }
        XCTAssertTrue(isGone, "it was left two chapters ago")
        await settle()
        XCTAssertNotNil(offline.records[chapters[1]])
        XCTAssertNotNil(offline.records[chapters[2]])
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
