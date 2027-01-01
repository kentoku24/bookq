import XCTest
@testable import Bookq

/// AppModel session-death routing — `sessionDidExpire` drops only a live
/// Ready session to Login (Android `sessionExpired` parity). No network:
/// `didLogin()` reaches `.ready` through local state only.
@MainActor
final class AppModelTests: XCTestCase {

    /// The test host shares the simulator's standard defaults: a server
    /// URL persisted by an earlier app run (`-serverURL` is written
    /// through) would otherwise give every `AppModel()` here a live API
    /// and a background `boot()`.
    override func setUp() async throws {
        UserDefaults.standard.removeObject(forKey: "serverURL")
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "serverURL")
    }

    /// No server URL → init stays `.onboarding`; session death is a no-op.
    func testSessionDidExpireIgnoredOutsideReady() {
        let model = AppModel()
        XCTAssertEqual(model.phase, .onboarding)
        model.sessionDidExpire()
        XCTAssertEqual(model.phase, .onboarding)
    }

    /// `.ready` → `.login` on definitive session death.
    func testSessionDidExpireFlipsReadyToLogin() {
        let model = AppModel()
        model.didLogin()
        XCTAssertEqual(model.phase, .ready)
        model.sessionDidExpire()
        XCTAssertEqual(model.phase, .login)
    }

    /// The images that failed without a network are told when it is back.
    func testRecoveryRetriesFailedImages() async throws {
        let model = AppModel()
        let before = ImageRetry.shared.epoch
        model.onlineRecovered()
        for _ in 0..<200 where ImageRetry.shared.epoch == before {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertGreaterThan(ImageRetry.shared.epoch, before)
    }

    /// A pull on the shelf that did not get what was asked for says so, and
    /// one that did says nothing. The covers are asked about while online.
    func testReloadingTheLibrarySaysWhenItDidNotWork() async throws {
        let host = "app-\(UUID().uuidString).test"
        StubURLProtocol.reset()
        defer {
            StubURLProtocol.reset()
            LibraryStore.removeSnapshot(host: host)
        }
        let tree = StubURLProtocol.json(["kind": "tree", "nodes": [Any](), "generation": 1])
        func reloaded(rescan: Int?, isOnline: Bool = true) async -> (AppModel, asks: Int) {
            StubURLProtocol.isUnanswered = {
                rescan == nil && $0.url?.path == "/api/v1/index/refresh"
            }
            let asks = ImageRetry.shared.asks
            StubURLProtocol.asyncHandler = {
                guard $0.url?.path == "/api/v1/tree" else {
                    return StubURLProtocol.json([:], status: rescan ?? 0)
                }
                // Asked about by the names of the old tree, a cover made of
                // several gets a hole where one of them is gone.
                let asksSoFar = await ImageRetry.shared.asks
                XCTAssertEqual(asksSoFar, asks, "before the new tree")
                return tree
            }
            let model = AppModel()
            model.library = LibraryStore(api: StubURLProtocol.api(host: host))
            if isOnline { model.online.reportSuccess() }
            await model.reloadLibrary()
            return (model, ImageRetry.shared.asks - asks)
        }
        var (model, asks) = await reloaded(rescan: 200)
        XCTAssertNil(model.notice)
        XCTAssertEqual(asks, 1)
        (model, asks) = await reloaded(rescan: 500)
        XCTAssertEqual(model.notice, "蔵書を読み直せませんでした: サーバーエラー (HTTP 500)")
        XCTAssertTrue(model.noticeIsError)
        (model, asks) = await reloaded(rescan: nil)
        XCTAssertEqual(model.notice, "まだ読み直しています。終わると棚に出ます")
        XCTAssertFalse(model.noticeIsError)
        (model, asks) = await reloaded(rescan: 200, isOnline: false)
        XCTAssertEqual(asks, 0, "there is nobody to ask about the covers")
    }

    /// Bookmarks from another device come with the connection and with every
    /// return to the front.
    func testRecoveryAndForegroundSyncTheNotes() async {
        StubURLProtocol.reset()
        StubURLProtocol.handler = { _ in StubURLProtocol.json(["rev": 0, "items": [Any]()]) }
        defer { StubURLProtocol.reset() }
        let model = AppModel()
        model.didLogin()
        XCTAssertEqual(model.phase, .ready)
        model.notes.attach(ReaderStateSync(api: StubURLProtocol.api()))
        func syncs(_ count: Int) async -> Bool {
            let arrived = await eventually { StubURLProtocol.hits(path: "api/v1/reader-state") >= count }
            await settle()
            return arrived && StubURLProtocol.hits(path: "api/v1/reader-state") == count
        }
        model.onlineRecovered()
        let recovered = await syncs(1)
        XCTAssertTrue(recovered)
        model.foregrounded()
        let foregrounded = await syncs(2)
        XCTAssertTrue(foregrounded)
        XCTAssertEqual(StubURLProtocol.last(path: "api/v1/reader-state")?.request.httpMethod, "GET")
    }

    func testUITestResetWipesNotes() {
        let suite = "AppModelTests.notes.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = ReaderNotesStore.storageKey(scope: "host|a@b.c")
        XCTAssertEqual(key, "bookq_notes_v1:host|a@b.c")
        defaults.set("x", forKey: key)
        AppModel.wipeUITestState(in: defaults)
        XCTAssertNil(defaults.object(forKey: key))
    }

    /// A volume whose file is damaged does not open and says so — but not
    /// when it is hidden: nothing may tell that it is there.
    func testOpeningABrokenVolumeIsRefused() async {
        let host = "app-\(UUID().uuidString).test"
        StubURLProtocol.reset()
        defer {
            StubURLProtocol.reset()
            LibraryStore.removeSnapshot(host: host)
        }
        StubLibrary.shelf(["S/v1.zip", "S/v2.zip"], broken: ["S/v2.zip"]).serve()
        let library = LibraryStore(api: StubURLProtocol.api(host: host))
        await library.loadAndCheck()
        // The model keeps its snapshots where the app does.
        let owner = "app-model-tests-\(UUID().uuidString)"
        let snapshots = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("visibility", isDirectory: true)
        let lastOwner = snapshots.appendingPathComponent("last-owner.txt")
        let before = try? Data(contentsOf: lastOwner)
        defer {
            try? FileManager.default.removeItem(at: snapshots.appendingPathComponent("\(owner).json"))
            try? FileManager.default.removeItem(at: lastOwner)
            try? before?.write(to: lastOwner)
        }
        let model = AppModel()
        model.library = library
        model.visibility.testApply(owner: owner, revision: 1, roots: [])
        model.openWork("S/v2.zip")
        XCTAssertNil(model.openReader)
        XCTAssertEqual(model.notice, "ファイルが壊れていて開けません")
        XCTAssertTrue(model.noticeIsError)

        func openHidden(showAll: Bool) -> AppModel {
            let model = AppModel()
            model.library = library
            model.visibility.testApply(owner: owner, revision: 2, roots: ["S"])
            model.visibility.showAll = showAll
            model.openWork("S/v2.zip")
            return model
        }
        let normal = openHidden(showAll: false)
        await settle()
        XCTAssertNil(normal.openReader)
        XCTAssertNil(normal.notice)
        let all = openHidden(showAll: true)
        XCTAssertNil(all.openReader)
        XCTAssertEqual(all.notice, "ファイルが壊れていて開けません")
    }

    /// The wiring init installs — `auth.onSessionExpired` must actually
    /// reach `sessionDidExpire` (calling the method directly can't catch
    /// a missing/broken closure).
    func testOnSessionExpiredCallbackDropsReadyToLogin() {
        let model = AppModel()
        model.didLogin()
        XCTAssertEqual(model.phase, .ready)
        model.auth.onSessionExpired?()
        XCTAssertEqual(model.phase, .login)
    }

    /// `-uitestReset` wipe — progress (all scopes), pair-sync snapshots
    /// and layout prefs go; `serverURL` (re-injected per launch) stays.
    func testUITestResetWipesPersistedKeys() {
        let suite = "AppModelTests.uitestReset.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("x", forKey: "bookq_progress_v1")
        defaults.set("x", forKey: "bookq_progress_v1:host|a@b.c")
        defaults.set("x", forKey: "bookq_progress_v2:host|a@b.c")
        defaults.set("x", forKey: "bookq.pairSync.v1.example.com")
        defaults.set(true, forKey: "originalImages")
        defaults.set("list", forKey: "browseLayout")
        defaults.set("read", forKey: "browseSort")
        defaults.set(1, forKey: "keptGigabytes")
        defaults.set("http://localhost:8080", forKey: "serverURL")
        AppModel.wipeUITestState(in: defaults)
        for key in ["bookq_progress_v1", "bookq_progress_v1:host|a@b.c",
                    "bookq_progress_v2:host|a@b.c",
                    "bookq.pairSync.v1.example.com", "originalImages",
                    "browseLayout", "browseSort", "keptGigabytes"] {
            XCTAssertNil(defaults.object(forKey: key), key)
        }
        XCTAssertEqual(defaults.string(forKey: "serverURL"),
                       "http://localhost:8080")
    }

    /// `-uitestReset` also drops every reader preference — a test that
    /// flips the reading direction must not turn the next test's tap
    /// zones around. Only the `bookq.reader.` prefix goes.
    func testUITestResetWipesReaderPreferences() {
        let suite = "AppModelTests.readerPrefs.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("ltr", forKey: "bookq.reader.direction")
        defaults.set(false, forKey: "bookq.reader.keepScreenOn")
        defaults.set("white", forKey: "bookq.reader.background")
        defaults.set("kept", forKey: "bookq.readerNotes")
        AppModel.wipeUITestState(in: defaults)
        for key in ["bookq.reader.direction", "bookq.reader.keepScreenOn",
                    "bookq.reader.background"] {
            XCTAssertNil(defaults.object(forKey: key), key)
        }
        XCTAssertEqual(defaults.string(forKey: "bookq.readerNotes"), "kept",
                       "a key outside the prefix must survive")
    }

    /// The image cache is scoped exactly like offline/progress:
    /// "host|email", port dropped, "anon" for unknown parts.
    func testImageScopeIsHostAndEmail() {
        XCTAssertEqual(
            AppModel.imageScope(baseURL: URL(string: "https://lib.example:8443"),
                                email: "a@b.c"),
            "lib.example|a@b.c")
        XCTAssertEqual(AppModel.imageScope(baseURL: nil, email: nil), "anon|anon")
    }

    /// No server → no API → nothing to configure (and no purge).
    func testSyncImageScopeWithoutAPIIsNoOp() {
        let model = AppModel()
        XCTAssertNil(model.api)
        XCTAssertFalse(model.syncImageScope())
    }

    /// spec §6: offline (the machine starts .offline) and nothing
    /// downloaded → the open is refused with a notice, no cover.
    func testOpenWorkOfflineUnreadableShowsNotice() {
        let model = AppModel()
        model.openWork("Series/vol1")
        XCTAssertNil(model.openReader)
        XCTAssertEqual(model.notice, "オフラインのため読めません")
        XCTAssertTrue(model.noticeIsError, "a refusal shows as an error")
    }

    /// The shell shows the newer of the download toast and the notice: a
    /// toast left from a download hid the refusal the user just caused.
    func testShellShowsTheNewerOfToastAndNotice() {
        let early = Date(timeIntervalSince1970: 100)
        let late = Date(timeIntervalSince1970: 200)
        XCTAssertEqual(ShellToast.shown(toast: "削除しました", toastAt: early,
                                        notice: "オフラインのため読めません",
                                        noticeAt: late)?.text,
                       "オフラインのため読めません")
        XCTAssertEqual(ShellToast.shown(toast: "削除しました", toastAt: late,
                                        notice: "オフラインのため読めません",
                                        noticeAt: early)?.text, "削除しました")
        XCTAssertEqual(ShellToast.shown(toast: nil, toastAt: .distantPast,
                                        notice: "n", noticeAt: early)?.fromNotice, true)
        XCTAssertNil(ShellToast.shown(toast: nil, toastAt: .distantPast,
                                      notice: nil, noticeAt: .distantPast))
        // Overtaken, then the newer one clears first: the older stays down.
        XCTAssertNil(ShellToast.shown(toast: "削除しました", toastAt: early,
                                      notice: nil, noticeAt: late))
        XCTAssertNil(ShellToast.shown(toast: nil, toastAt: late,
                                      notice: "オフラインのため読めません", noticeAt: early))
    }

    /// The presentation host's report is kept so a LibraryStore built
    /// later (server switch while reading) starts suspended too.
    func testReaderPresentedFlagAndSoloClose() {
        let model = AppModel()
        model.setReaderPresented(true)
        XCTAssertTrue(model.isReaderPresented)
        model.openReader = .solo(path: "Other", fromStart: false)
        model.closeSoloReader()
        XCTAssertNil(model.openReader)
        model.setReaderPresented(false)
        XCTAssertFalse(model.isReaderPresented)
    }

    /// Session death keeps the solo reader for re-presentation after
    /// re-login — as a resume, never as another "read from the start",
    /// which would reopen at page 0 and overwrite the saved position.
    func testSessionExpiryTurnsFromStartIntoResume() {
        let model = AppModel()
        model.didLogin()
        model.openReader = .solo(path: "Series/vol1", fromStart: true)
        model.sessionDidExpire()
        XCTAssertEqual(model.phase, .login)
        XCTAssertEqual(model.openReader, .solo(path: "Series/vol1", fromStart: false))
    }

    /// The shared reader that was closed by hand stays away until the shelf's
    /// pair row is tapped.
    func testReenterPairedReaderClearsSuppression() async throws {
        PairBench.stubHTTP()
        let bench = await PairBench.open()
        defer { bench.tearDown() }
        try await bench.startReading(as: .follower)
        let model = bench.model
        model.suppressPairedReader()
        XCTAssertEqual(model.pair.closedMark?.workEpoch, 1)
        XCTAssertFalse(model.showsPairedReader)
        model.reenterPairedReader()
        XCTAssertNil(model.pair.closedMark)
        XCTAssertTrue(model.showsPairedReader)
    }

    // MARK: - Order and readings of the shelf

    /// The app, before its server was asked anything, against a stubbed
    /// server with the works 潮風の町 (added 10) and 灯台 (added 50).
    private func appWithShelf() -> AppModel {
        let host = "app-\(UUID().uuidString.prefix(8).lowercased()).test"
        let sort = UserDefaults.standard.string(forKey: "browseSort")
        UserDefaults.standard.removeObject(forKey: "browseSort")
        StubURLProtocol.reset()
        let tree = StubURLProtocol.json(["kind": "tree", "generation": 1, "nodes": ["潮風の町", "灯台"].map {
            ["name": $0, "type": "folder", "children": [["name": "1.jpg", "type": "image"]]]
        }])
        let works = StubURLProtocol.json(["works": [("潮風の町", 10), ("灯台", 50)].map { path, added in
            ["id": path, "title": path, "books": [
                ["path": path, "label": path, "kind": "volume", "pages": 1, "added": added]]]
        }])
        // Called off the main actor: the answers are made up front.
        StubURLProtocol.handler = { request in
            switch request.url?.path {
            case "/api/v1/tree": return tree
            case "/api/v1/works": return works
            default: return .init(status: 404, body: Data("{}".utf8))
            }
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let files = [support.appendingPathComponent(LibraryStore.snapshotFileName(host: host)),
                     BookFactsStore.defaultRoot.appendingPathComponent(ScopedFiles.name("\(host)|anon"))]
        addTeardownBlock {
            StubURLProtocol.reset()
            UserDefaults.standard.set(sort, forKey: "browseSort")
            for file in files { try? FileManager.default.removeItem(at: file) }
        }
        let network = URLSessionConfiguration.ephemeral
        network.protocolClasses = [StubURLProtocol.self]
        let model = AppModel(network: network)
        model.config.serverURLString = "https://\(host)"
        model.visibility.testApply(owner: "o", revision: 1, roots: [])
        model.configureAPI()
        return model
    }

    /// 届いた順 from the menu to the shelf: the list is read when the order
    /// is chosen and again for a new tree, and the shelf follows it.
    func testChoosingTheArrivalOrderReadsAndUsesTheDates() async throws {
        let model = appWithShelf()
        let library = try XCTUnwrap(model.library)
        func shelf() -> [String] {
            library.levelItems(path: "", sort: model.config.sort).map(\.path)
        }
        await library.load()
        let isRead = await eventually { shelf() == ["潮風の町", "灯台"] }
        XCTAssertTrue(isRead)
        await settle()
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/works"), 0)

        model.chooseSort(.added)
        let isAsked = await eventually { StubURLProtocol.hits(path: "api/v1/works") == 1 }
        XCTAssertTrue(isAsked, "without waiting for the next tree")
        let isInOrder = await eventually { shelf() == ["灯台", "潮風の町"] }
        XCTAssertTrue(isInOrder)

        await library.load(force: true)
        let isAskedAgain = await eventually { StubURLProtocol.hits(path: "api/v1/works") == 2 }
        XCTAssertTrue(isAskedAgain)
    }

    /// A search made before the readings are there gets their matches when
    /// they are.
    func testReadingsJoinTheSearchOnScreen() async throws {
        let model = appWithShelf()
        await model.library?.load()
        let isOnline = await eventually { model.online.isOnline }
        XCTAssertTrue(isOnline)
        // The readings are made from the first look at the shelf on, which
        // is this search.
        let search = Task { await model.search.search("しおかぜ") }
        await Task.yield()
        XCTAssertEqual(model.search.localMatches.count, 0)
        let joined = await eventually { model.search.localMatches.map(\.path) == ["潮風の町"] }
        XCTAssertTrue(joined)
        await search.value
    }

    /// The device keeps the readings per account, where `-uitestReset`
    /// finds them.
    func testReadingsAreKeptForTheNextLaunch() async throws {
        let model = appWithShelf()
        await model.library?.load()
        _ = model.library?.levelItems(path: "", sort: .title)
        let scope = AppModel.imageScope(baseURL: model.config.baseURL, email: nil)
        let files = ScopedFiles(root: BookFactsStore.defaultRoot)
        let areKept = await eventually {
            files.read(TitleIndex.self, from: "readings.json", scope: scope) != nil
        }
        XCTAssertTrue(areKept)
        model.configureAPI()
        XCTAssertNotNil(model.library?.titles.index.place(of: "潮風の町"))
    }

    // MARK: - Credential scope

    /// Nothing listens on the discard port: a probe fails fast with a
    /// connection error, and no request reaches a real server.
    private static let deadServer = "http://127.0.0.1:9"

    /// Every rebuild retires the previous client — clearing the server
    /// too — and a retired client throws before touching the network.
    func testConfigureAPIRetiresPreviousClient() async throws {
        let model = AppModel()
        model.config.serverURLString = Self.deadServer
        model.configureAPI()
        let first = try XCTUnwrap(model.api)
        XCTAssertTrue(first.isCurrent)

        model.configureAPI()
        let second = try XCTUnwrap(model.api)
        XCTAssertFalse(first.isCurrent)
        XCTAssertTrue(second.isCurrent)
        do {
            _ = try await first.version()
            XCTFail("expected staleCredentialScope")
        } catch APIError.staleCredentialScope {
        } catch {
            XCTFail("expected staleCredentialScope, got \(error)")
        }

        model.config.serverURLString = ""
        model.configureAPI()
        XCTAssertNil(model.api)
        XCTAssertFalse(second.isCurrent)
    }

    /// A boot whose client was rebuilt while its probe was out (re-login,
    /// server switch) leaves phase and error to the newer client — an old
    /// server's failure or 401 must not land on the new one.
    func testStaleBootDoesNotReportError() async {
        let model = AppModel()
        model.config.serverURLString = Self.deadServer
        model.configureAPI()
        let boot = Task { await model.boot() }
        // boot() sets .ready synchronously, right before its probe awaits.
        while model.phase != .ready { await Task.yield() }
        model.configureAPI()
        await boot.value
        XCTAssertNil(model.bootError)
        XCTAssertEqual(model.phase, .ready)
    }

    /// The same boot with its client still current does report the failure
    /// (guards the test above against passing for the wrong reason).
    func testCurrentBootReportsError() async {
        let model = AppModel()
        model.config.serverURLString = Self.deadServer
        model.configureAPI()
        await model.boot()
        XCTAssertNotNil(model.bootError)
    }

    /// `-uitestReset` also clears Documents/ — offline download scopes
    /// (`works.json` + files) live there, outside UserDefaults.
    func testUITestResetWipesOfflineDownloads() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("uitest-wipe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir,
                                                withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let scope = dir.appendingPathComponent("127.0.0.1%3A8080|user")
        try FileManager.default.createDirectory(
            at: scope.appendingPathComponent("nested"),
            withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: scope.appendingPathComponent("works.json"))
        try Data("img".utf8).write(
            to: scope.appendingPathComponent("nested/p00.jpg"))
        AppModel.wipeUITestOfflineDownloads(in: dir)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(
            atPath: dir.path), [])
    }

    /// `-uitestReset`: no page facts of the previous test either.
    func testUITestResetWipesBookFacts() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("facts-\(UUID().uuidString)", isDirectory: true)
        let scope = root.appendingPathComponent("scope", isDirectory: true)
        try FileManager.default.createDirectory(at: scope, withIntermediateDirectories: true)
        try Data("[]".utf8).write(to: scope.appendingPathComponent("leaves.json"))
        AppModel.wipeUITestBookFacts(root: root)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    /// `-uitestReset` removes the library's tree snapshots — the files
    /// `LibraryStore` writes, for any host — and nothing else in
    /// Application Support.
    func testUITestResetWipesTreeSnapshots() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory
            .appendingPathComponent("uitest-tree-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let snapshots = [LibraryStore.snapshotFileName(host: "127.0.0.1"),
                         LibraryStore.snapshotFileName(host: "bookq.example.ts.net"),
                         LibraryStore.snapshotFileName(host: nil)]
        let others = ["bookq-aspect-ratios.json", "treekeeper.json", "tree-notes.txt"]
        for name in snapshots + others {
            try Data("{}".utf8).write(to: dir.appendingPathComponent(name))
        }
        // The name the store has always written: the host with every byte
        // but [A-Za-z0-9_-] escaped.
        XCTAssertEqual(snapshots[0], "tree-127%2E0%2E0%2E1.json")

        AppModel.wipeUITestTreeSnapshots(in: dir)

        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir.path).sorted(), others.sorted())
    }
}
