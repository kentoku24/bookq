import BookqCore
import Combine
import os
import SwiftUI

/// Top-level app state machine: configure server → authenticate → browse.
@MainActor
final class AppModel: ObservableObject {
    enum Phase {
        case onboarding     // no server URL yet
        case login          // server demands auth, no valid token
        case ready          // authenticated (or TEST_MODE server)
    }

    @Published private(set) var phase: Phase = .onboarding
    @Published var bootError: String?
    @Published var navPath: [BrowseRoute] = []
    @Published var tab: MainTab = .library
    /// The solo reader request — only `.solo` is ever stored here; the
    /// paired reader derives from PairStore in the presentation host.
    /// Kept across session expiry: the same account's re-login returns to
    /// `.ready` and the host re-presents the reader at its saved page.
    @Published var openReader: ReaderPresentation? {
        didSet {
            if oldValue == nil { readerOwner = currentOwner }
            if openReader == nil { readerHop = nil }
            readerVolume = nil
            isShelfUncovered = false
            pair.soloReaderIsUp = openReader != nil
        }
    }
    /// The shelf shows behind a reader that a finger takes down.
    @Published private(set) var isShelfUncovered = false
    /// Who `openReader` was opened under. Kept while it is only replaced:
    /// an expired session rewrites it after the user is gone.
    private var readerOwner: ReaderOwner?
    /// The volume the open reader has gone on to. `openReader` keeps naming
    /// the one it was opened with: another name is another reader.
    private var readerVolume: String?
    /// `matchedTransitionSource` id of the view that opened the reader
    /// (tile, shelf card, series button) — the zoom transition's anchor.
    @Published private(set) var readerZoomSource: String?
    /// How the reader being opened starts when another reader opened it
    /// (`openBook`), until its session takes it (`takeReaderHop`).
    private var readerHop: ReaderHop?
    /// Page of the shared work the server does not have (404).
    @Published private(set) var missingPairPage: String?
    /// Transient one-line feedback (offline-unreadable, showAll toggle).
    @Published private(set) var notice: String?
    /// The notice is a refusal (shown as an error, for longer).
    @Published private(set) var noticeIsError = false
    /// When `notice` was last set (see `OfflineStore.toastAt`).
    @Published private(set) var noticeAt: Date = .distantPast

    func pushLevel(_ path: String) {
        navPath.append(.level(path))
    }

    /// Replaces the browse stack with `chain` (ancestors, root first) and
    /// `path` — a search hit deep in the tree keeps a real Back path.
    func showLevel(_ path: String, chain: [String]) {
        navPath = (chain + [path]).map(BrowseRoute.level)
    }

    /// The level with the tile of `book`, whatever it was opened from: a card
    /// of 続きを読む, a search result, a download, the last launch. Nothing
    /// moves for a hidden book, which would tell where it is.
    private func showShelf(holding book: String) {
        guard let library, visibility.guardPath(book) != .hidden else { return }
        let levels = library.levels(holding: book).map(BrowseRoute.level)
        if navPath != levels {
            // At once: pushed with its slide, the level moves sideways under
            // the closing book.
            var still = Transaction()
            still.disablesAnimations = true
            withTransaction(still) { navPath = levels }
        }
        // The results stand where the top of the library is.
        if levels.isEmpty, search.active { search.clear() }
        if tab != .library { tab = .library }
    }

    /// Browse scroll positions that outlive their grid — the root's, which
    /// search replaces while a query is live. Kept by item id, per account
    /// scope (`browseScope`): another account or server reads nothing.
    private var browseScroll = BrowseScrollMemory()

    /// Same "host|email" string the image, offline and progress stores use.
    private var browseScope: String {
        Self.imageScope(baseURL: config.baseURL, email: auth.user?.email)
    }

    /// The order of every browse level, from the ⋯ menu.
    func chooseSort(_ sort: BrowseSort) {
        guard sort != config.sort else { return }
        // AppConfig is not observed by the browse views.
        objectWillChange.send()
        config.sort = sort
        if sort == .added { arrivals.chosen() }
    }

    /// How much the volumes may take that the app keeps by itself; what is
    /// too much now goes at once.
    func chooseKeptGigabytes(_ gigabytes: Int) {
        config.keptGigabytes = gigabytes
        autoKeeper?.replan(atOnce: true)
    }

    func browseAnchor(level: String) -> BrowseScrollAnchor? {
        browseScroll.anchor(level: level, scope: browseScope)
    }

    func saveBrowseAnchor(_ anchor: BrowseScrollAnchor?, level: String) {
        browseScroll.save(anchor, level: level, scope: browseScope)
    }

    let config = AppConfig()
    let auth: AuthManager
    /// Local reading positions — namespaced by host+account like
    /// `offline` so a server/account switch never exposes another
    /// identity's progress (#375). Lazy: the scope closure needs self.
    private(set) lazy var progress = ReadingProgressStore(
        scopeProvider: { [weak self] in
            let host = self?.config.baseURL?.host ?? "anon"
            return "\(host)|\(self?.auth.user?.email ?? "anon")"
        })
    /// Offline downloads — survives API rebuilds via provider closures.
    /// Records/files are namespaced by host+account so a server or user
    /// switch can never expose another scope's downloads.
    private(set) lazy var offline = OfflineStore(
        apiProvider: { [weak self] in self?.api },
        originalImages: { [weak self] in self?.config.originalImages ?? false },
        scopeProvider: { [weak self] in
            let host = self?.config.baseURL?.host ?? "anon"
            return "\(host)|\(self?.auth.user?.email ?? "anon")"
        })
    /// What the server measured on the pages of a volume, kept per
    /// host+account like the downloads.
    private(set) lazy var bookFacts = BookFactsStore(
        apiProvider: { [weak self] in self?.api },
        scopeProvider: { [weak self] in self?.browseScope ?? "anon|anon" },
        showAll: { [weak self] in self?.visibility.showAll ?? false },
        works: keptWorks)
    /// Small pictures of every page of a volume, for the reader.
    private(set) lazy var previews = PreviewStore(
        apiProvider: { [weak self] in self?.api },
        scopeProvider: { [weak self] in self?.browseScope ?? "anon|anon" },
        facts: bookFacts)
    /// The works list as last read, one copy for all who need it.
    private lazy var keptWorks = KeptWorks(
        scopeProvider: { [weak self] in self?.browseScope ?? "anon|anon" })
    /// When the books of a folder came into the library (届いた順).
    private(set) lazy var arrivals = ArrivalDates(
        apiProvider: { [weak self] in self?.api },
        works: keptWorks,
        isWanted: { [weak self] in self?.config.sort == .added },
        isListed: { [weak self] in self?.library?.isListed($0) ?? false },
        showAll: visibility.$showAll)
    /// How deep the reader was in long pages, for a book opened now. nil
    /// while nobody is signed in: there is no telling whose notes to open.
    var stripDepths: StripDepthStore? {
        auth.user.map { _ in StripDepthStore(scope: browseScope) }
    }
    /// The pictures on the 続きを読む cards.
    private(set) lazy var scenes = SceneStore(
        apiProvider: { [weak self] in self?.api },
        facts: { [weak self] in self?.bookFacts.facts(for: $0) },
        scopeProvider: { [weak self] in self?.browseScope ?? "anon|anon" })
    /// Bookmarks and whatever else the reader notes about pages.
    private(set) lazy var notes = ReaderNotesStore(
        scopeProvider: { [weak self] in self?.browseScope ?? "anon|anon" })
    /// Hidden-root state machine (browse/visibility.js equivalent).
    private(set) lazy var visibility: VisibilityStore = {
        let store = VisibilityStore(
            apiProvider: { [weak self] in self?.api },
            scopeProvider: { [weak self] in self?.browseScope ?? "anon|anon" },
            cacheDir: visibilityCache)
        store.onJudged = { [weak self] in
            self?.closeWhatIsHidden()
            self?.autoKeeper?.judged()
            self?.courier?.resumeDownloads()
        }
        return store
    }()
    /// Asks before a folder is hidden or shown again.
    private(set) lazy var visibilityPrompt = VisibilityPrompt(
        visibility: visibility, apiProvider: { [weak self] in self?.api })
    /// Global search (search/facets.js equivalent) + local folder names.
    private(set) lazy var search = SearchModel(
        apiProvider: { [weak self] in self?.api },
        showAll: { [weak self] in self?.visibility.showAll ?? false },
        localMatcher: { [weak self] q, artists, tags in
            self?.library?.folderMatches(q, artists: artists, tags: tags) ?? []
        },
        isOnline: { [weak self] in self?.online.isOnline ?? false })
    /// External-display projection (USB-C → monitor). Singleton shared
    /// with the scene delegate, which cannot receive environment objects.
    let external = ExternalDisplayStore.shared
    /// `updateOnlineStatus` — health-probe driven connectivity pill.
    private(set) lazy var online = OnlineStatusStore(
        apiProvider: { [weak self] in self?.api })
    /// Dual-reader sync (reader_sync server-ws equivalent).
    private(set) lazy var pair = PairStore(
        url: { [weak self] in self?.api?.readerSyncURL },
        token: { [weak self] in self?.auth.tokenBox.token },
        transportFactory: pairTransport,
        // By the client in use: a server switch changes `config` first, and
        // the seat to give up then is the old server's.
        persistKey: { [weak self] in
            PairStore.storageKey(scope: Self.imageScope(
                baseURL: self?.api?.baseURL, email: self?.auth.user?.email))
        },
        clock: clock)
    /// Works the leader picked for both, until they are sent.
    private lazy var pairPicks = PairPicks(
        pair: pair, clock: clock,
        mayShare: { [weak self] in await self?.maySharePairWork($0) ?? false },
        gaveUp: { [weak self] in
            self?.showNotice("ペアをつなぎ直しています。つながってから選んでください", isError: true)
        })
    /// Re-reads the judgment of the shared work while it is unknown.
    private var pairJudging: Task<Void, Never>?
    private var pairWatch: AnyCancellable?
    private let pairTransport: () -> PairTransporting
    private let clock: PairClock
    /// The volumes the device keeps without being asked, and what fetches on
    /// after the app has left the screen. From the first server on.
    private(set) var autoKeeper: AutoKeeper?
    private(set) var courier: Courier?
    /// Open while the app, all its windows together, is on the screen, and
    /// until it is done with leaving it (`Courier.leave`).
    let screenGate: ScreenGate
    /// `boot()` waits for that with its probe.
    private var isProbeDue = false
    /// The chapter the shared reader came from and the one it is in.
    private var pairedLeaves: [String] = []
    private(set) var api: BookqAPI?
    /// Published so views holding the old store re-render onto the new
    /// one after a server switch or login (configureAPI replaces it).
    @Published var library: LibraryStore?

    /// The API the image pipeline's fetch closure reads per request. The
    /// pipeline is reconfigured only when the cache scope changes (that
    /// purges decoded images); an API rebuild for the same scope just
    /// swaps the handle here.
    private let imageAPI = ImageAPIHandle()
    /// Scope `ImagePipeline.shared` was last configured with; nil after
    /// logout (the pipeline is unconfigured then).
    private var imageScope: String?
    /// A reader cover is on screen (spec 7.1 polling pause).
    private(set) var isReaderPresented = false
    /// Each on/off report, sent after `isReaderPresented` is set. Not
    /// @Published (every model observer would re-render at each open and
    /// close): the browse grids' cover prefetch, which steps aside while
    /// the reader owns the pipeline's single prefetch set, listens here to
    /// plan again once the reader is gone — the update the cover's
    /// dismissal causes can run before this report.
    let readerPresentedChanges = PassthroughSubject<Bool, Never>()
    /// Every notice as it is given: the toast is on the shelf, under an open
    /// reader.
    let notices = PassthroughSubject<Notice, Never>()
    struct Notice: Equatable {
        var text: String
        var duration: Duration
    }
    private var noticeTask: Task<Void, Never>?

    /// `boot()` has run in this process.
    private var hasBooted = false

    /// What every API session is made from; tests answer for the server.
    private let network: URLSessionConfiguration
    /// Where the hidden list is kept; nil = the app's own place.
    private let visibilityCache: URL?
    private let device: any DeviceState
    private let transfers: (any PageTransfers)?

    /// The app's own, with the system's transfers. The system can start the
    /// app only to tell about those, before there is a window.
    static let shared = AppModel(device: SystemDevice(), transfers: BackgroundTransfers(),
                                 isOnScreen: false)

    /// All injectable for tests. Without a `device` nothing is fetched
    /// unasked, without `transfers` nothing while the app is away.
    /// `isOnScreen`: false until `appPhaseChanged` says so.
    init(network: URLSessionConfiguration = .default,
         visibilityCache: URL? = nil,
         auth: AuthManager = AuthManager(),
         pairTransport: @escaping () -> PairTransporting = { PairSocket() },
         clock: PairClock = .live,
         device: (any DeviceState)? = nil,
         transfers: (any PageTransfers)? = nil,
         isOnScreen: Bool = true) {
        self.network = network
        self.visibilityCache = visibilityCache
        self.auth = auth
        self.pairTransport = pairTransport
        self.clock = clock
        self.device = device ?? UnknownDevice()
        self.transfers = transfers
        screenGate = ScreenGate(isOpen: isOnScreen)
        // Nobody reads without a window, so a saved seat waits for one.
        if !isOnScreen { pair.scenePhase(.background) }
        // `devicectl process launch -e '{"BOOKQ_SERVER_URL": "..."}'` (or a
        // `-serverURL <url>` argv pair) injects a URL that only shadows the
        // stored value for that one session — the next cold start falls
        // back to the stale one. Writing it through @AppStorage makes the
        // injected URL persist.
        let injectedURL = Self.injectedServerURL()
        if let injected = injectedURL, injected != config.serverURLString {
            print("[bookq] serverURL injected → \(injected)")
            config.serverURLString = injected
        }
        // An injected URL repoints the app without the logout every other
        // server switch performs: the stored pair is restored only when it
        // was minted by the server the app now points at.
        auth.restore(boundTo: config.baseURL, allowUnbound: injectedURL == nil)
        // Definitive session death (refresh rejected 400/401) — Android
        // AppModel.sessionExpired parity: a live Ready session drops to
        // Login; AuthManager already ran logout().
        auth.onSessionExpired = { [weak self] in self?.sessionDidExpire() }
        #if DEBUG
        // `BOOKQ_TEST_TOKEN` env or `-testToken <jwt>` argv seeds a dummy
        // pair for simulator/dev runs against BOOKQ_TEST_MODE servers,
        // which accept any Bearer — only the JWT `sub` claim is decoded
        // client-side to build AuthUser. Seeded after restore() so it
        // wins over a stale Keychain pair. Debug-only: a release build
        // must never accept an injected credential.
        if let token = Self.injectedTestToken() {
            print("[bookq] test token injected")
            auth.testSeed(TokenPair(TokenPairResponse(
                access_token: token, token_type: "Bearer",
                expires_in: 3600,
                refresh_token: Self.injectedTestRefreshToken() ?? "")),
                origin: config.baseURL)
        }
        // `-uitestReset` / `BOOKQ_UI_TEST_RESET` — UI tests set this so
        // every launch starts from clean persisted state. Local keys are
        // wiped here, before configureAPI() lazily initialises the
        // stores that read them; server-side positions are deleted in
        // boot() ahead of the first syncWithServer().
        if Self.uitestResetRequested() {
            Self.wipeUITestState()
            Self.wipeUITestOfflineDownloads()
            Self.wipeUITestImageCaches()
            Self.wipeUITestTreeSnapshots()
            Self.wipeUITestBookFacts()
            print("[bookq] uitest reset: local state wiped")
        }
        #endif
        if config.baseURL != nil {
            configureAPI()
            Task { await boot() }
        }
        // spec §6 gate: a download may only START while online — deletion
        // stays a local operation in every state.
        offline.onlineProvider = { [weak self] in self?.online.isOnline ?? false }
        offline.mayTell = { [weak self] path in
            guard let visibility = self?.visibility else { return false }
            return visibility.showAll || !visibility.isHidden(path)
        }
        previews.follow(offline)
    }

    private func startKeeping() {
        guard autoKeeper == nil else { return }
        let keeper = AutoKeeper(.init(
            api: { [weak self] in self?.api },
            library: { [weak self] in self?.library },
            offline: offline, progress: progress, visibility: visibility,
            facts: bookFacts, previews: previews, device: device,
            isReady: { [weak self] in self?.phase == .ready },
            isOnline: { [weak self] in self?.online.isOnline ?? false },
            limit: { [weak self] in self?.config.keptBytes ?? 0 },
            originalImages: { [weak self] in self?.config.originalImages ?? false }))
        autoKeeper = keeper
        offline.watcher = keeper
        courier = Courier(.init(
            api: { [weak self] in self?.api },
            offline: offline, keeper: keeper, device: device, transfers: transfers,
            time: BackgroundTime(),
            isReady: { [weak self] in self?.phase == .ready },
            isOnline: { [weak self] in self?.online.isOnline ?? false },
            isShown: { [weak self] in self?.visibility.guardPath($0) == .allow },
            refresh: { [weak self] in _ = await self?.renewSignIn() },
            isRefreshing: { [weak self] in self?.auth.isRefreshing ?? false },
            isSaving: { [weak self] in
                self?.progress.sync?.isSending == true || self?.notes.sync?.isBusy == true
            },
            shut: { [weak self] in self?.screenGate.close() },
            originalImages: { [weak self] in self?.config.originalImages ?? false }))
        if screenGate.isOpen { courier?.comeForward() }
        courier?.follow(online)
    }

    /// `BOOKQ_SERVER_URL` env var or `-serverURL <url>` argv pair, or nil.
    static func injectedServerURL() -> String? {
        if let e = ProcessInfo.processInfo.environment["BOOKQ_SERVER_URL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !e.isEmpty {
            return e
        }
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-serverURL"), i + 1 < args.count
        else { return nil }
        let v = args[i + 1].trimmingCharacters(in: .whitespacesAndNewlines)
        return v.isEmpty ? nil : v
    }

    #if DEBUG
    /// `BOOKQ_TEST_TOKEN` env var or `-testToken <jwt>` argv pair, or nil.
    static func injectedTestToken() -> String? {
        if let e = ProcessInfo.processInfo.environment["BOOKQ_TEST_TOKEN"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !e.isEmpty {
            return e
        }
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-testToken"), i + 1 < args.count
        else { return nil }
        let v = args[i + 1].trimmingCharacters(in: .whitespacesAndNewlines)
        return v.isEmpty ? nil : v
    }

    /// `-uitestReset` argv flag or `BOOKQ_UI_TEST_RESET` env var.
    static func uitestResetRequested() -> Bool {
        if let e = ProcessInfo.processInfo.environment["BOOKQ_UI_TEST_RESET"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !e.isEmpty {
            return true
        }
        return ProcessInfo.processInfo.arguments.contains("-uitestReset")
    }

    /// Removes every UserDefaults key that can leak state between UI
    /// test methods — reading positions (all account scopes), pair-sync
    /// snapshots, layout prefs, and reader preferences (a test that flips
    /// the reading direction must not turn the next test's taps around).
    /// `serverURL` is kept: it is re-injected via `-serverURL` on every
    /// test launch anyway.
    static func wipeUITestState(in defaults: UserDefaults = .standard) {
        for key in defaults.dictionaryRepresentation().keys {
            if key.hasPrefix(ReadingProgressStore.storagePrefix)
                || key.hasPrefix(ReaderNotesStore.storagePrefix)
                || key.hasPrefix("bookq.pairSync")
                || key.hasPrefix(ReaderPreferences.keyPrefix)
                || key.hasPrefix(StripDepthStore.storagePrefix)
                || key == "originalImages" || key == "browseLayout" || key == "browseSort"
                || key == AppConfig.keptGigabytesKey {
                defaults.removeObject(forKey: key)
            }
        }
    }

    /// Offline downloads live under `Documents/<scope>/` (`works.json`
    /// + image files) — file-backed, outside UserDefaults. Documents
    /// holds nothing else in this app, so its contents are wiped
    /// wholesale; per-item `try?` keeps a single failure from aborting
    /// the rest.
    static func wipeUITestOfflineDownloads(
        in directory: URL? = nil,
        fm: FileManager = .default) {
        let docs = directory ?? fm
            .urls(for: .documentDirectory, in: .userDomainMask)[0]
        for item in (try? fm.contentsOfDirectory(
            at: docs, includingPropertiesForKeys: nil)) ?? [] {
            try? fm.removeItem(at: item)
        }
    }

    /// Image-pipeline persistence: the per-scope byte cache
    /// (`Caches/BookqImages`) and the page aspect-ratio store
    /// (`Application Support/bookq-aspect-ratios.json`). Neither lives in
    /// UserDefaults or Documents, so the wipes above never reach them.
    /// Runs before `configureAPI()` first touches `ImagePipeline.shared`,
    /// so the store never reloads the wiped file.
    static func wipeUITestImageCaches(
        diskRoot: URL = ImagePipeline.defaultDiskRoot,
        aspectRatioFile: URL = ImagePipeline.defaultAspectRatioFile,
        fm: FileManager = .default) {
        try? fm.removeItem(at: diskRoot)
        try? fm.removeItem(at: aspectRatioFile)
    }

    /// The library's last-known trees (`Application Support/tree-<host>.json`,
    /// `LibraryStore`) — what the browse grid draws before the first
    /// fetch. Left behind, a test would start on the previous test's tree.
    /// Runs before `configureAPI()` creates the `LibraryStore` that reads
    /// it. Only `tree-*.json`; the rest of Application Support stays.
    static func wipeUITestTreeSnapshots(in directory: URL? = nil,
                                        fm: FileManager = .default) {
        let support = directory ?? fm.urls(for: .applicationSupportDirectory,
                                           in: .userDomainMask)[0]
        for item in (try? fm.contentsOfDirectory(at: support,
                                                 includingPropertiesForKeys: nil)) ?? []
        where item.lastPathComponent.hasPrefix(LibraryStore.snapshotFilePrefix)
            && item.pathExtension == "json" {
            try? fm.removeItem(at: item)
        }
    }

    /// Kept page facts, works lists and title readings
    /// (`Application Support/book-facts`).
    static func wipeUITestBookFacts(root: URL = BookFactsStore.defaultRoot,
                                    fm: FileManager = .default) {
        try? fm.removeItem(at: root)
    }

    /// `BOOKQ_TEST_REFRESH_TOKEN` env var or `-testRefreshToken <rt>` argv
    /// pair, or nil. Pair with `-testToken` to drive the refresh path —
    /// a TEST_MODE server only honours refresh tokens it issued, so a
    /// bogus value deterministically lands on the 401 → sessionExpired
    /// route (the in-memory store wipe a redeploy causes).
    static func injectedTestRefreshToken() -> String? {
        if let e = ProcessInfo.processInfo.environment["BOOKQ_TEST_REFRESH_TOKEN"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !e.isEmpty {
            return e
        }
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-testRefreshToken"), i + 1 < args.count
        else { return nil }
        let v = args[i + 1].trimmingCharacters(in: .whitespacesAndNewlines)
        return v.isEmpty ? nil : v
    }
    #endif

    /// (Re)build the API client after a server URL change or login.
    func configureAPI() {
        // Every rebuild starts a new credential scope: the previous client —
        // still referenced by a running request, 202 retry loop, poll or 401
        // refresh — stops attaching tokens from the shared box, which now
        // belong to the replacement server or account. Before the guard:
        // clearing the server must retire the old client too.
        let lease = auth.credentialScope.advance()
        guard let base = config.baseURL else {
            api = nil
            imageAPI.set(nil)
            library = nil
            phase = .onboarding
            return
        }
        // No shared URLCache for the authed API session — cached error
        // responses (e.g. a 404 caught during a server restart) must not be
        // replayed to later boots, and authed bodies stay off disk. Cookies
        // stay off too: native auth is Bearer-only, and a stray Set-Cookie
        // session would win over the Bearer header server-side.
        let cfg = network
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        auth.baseURLProvider = { [weak self] in self?.config.baseURL }
        let api = BookqAPI(baseURL: base,
                           session: URLSession(configuration: cfg),
                           tokenProvider: { [box = auth.tokenBox] in box.token },
                           tokenRefresher: { [weak self] in
                               await self?.refreshAccessToken(for: lease)
                           },
                           reporter: ConnectivityReporter(
                               success: { [weak self] in
                                   Task { @MainActor in self?.online.reportSuccess() }
                               },
                               unreachable: { [weak self] in
                                   Task { @MainActor in self?.online.reportFail() }
                               }),
                           lease: lease, gate: screenGate)
        self.api = api
        imageAPI.set(api)
        let library = LibraryStore(api: api, titles: TitleReadings(
            files: ScopedFiles(root: BookFactsStore.defaultRoot), scope: browseScope))
        library.visibility = visibility
        library.offline = offline
        library.online = online
        library.arrivals = arrivals
        library.onTreeChanged = { [weak self] in self?.autoKeeper?.treeChanged() }
        library.titles.changed = { [weak self] in self?.search.matchFoldersAgain() }
        library.pollingSuspended = isReaderPresented
        self.library = library
        startKeeping()
        syncImageScope()
        progress.attach(ProgressSync(api: api))
        notes.attach(ReaderStateSync(api: api))
        configurePair()
    }

    /// The API client's 401 recovery. Checked here, on the main actor
    /// where `configureAPI` runs, and in the same turn in which
    /// `AuthManager` fixes the refresh target: a client retired while its
    /// 401 hopped over must not rotate the replacement session's token.
    func refreshAccessToken(for lease: CredentialScope.Lease) async -> String? {
        await renewSignIn { lease.isCurrent }
    }

    /// Every renewal of the sign-in goes this way: none begins behind the
    /// screen (`ScreenGate`). `isWanted` is asked in the turn in which it
    /// begins.
    private func renewSignIn(isWanted: () -> Bool = { true }) async -> String? {
        while !screenGate.isOpen {
            guard (try? await screenGate.pass()) != nil else { return nil }
        }
        guard isWanted() else { return nil }
        return await auth.refreshAccessToken()
    }

    /// The image cache scope — the same "host|email" string the offline
    /// and progress stores use, so a server or account switch never
    /// serves another scope's cached pages.
    static func imageScope(baseURL: URL?, email: String?) -> String {
        "\(baseURL?.host ?? "anon")|\(email ?? "anon")"
    }

    /// Points `ImagePipeline.shared` at the current scope, but only when
    /// it changed: configure() purges every decoded image, so re-running
    /// it on a same-account re-login would throw away the pages the
    /// reader is about to re-present. Called after every event that can
    /// change the account email (API rebuild, boot probe, token refresh).
    /// configure() bumps the pipeline epoch before it returns, so an
    /// in-flight fetch from the previous scope never lands in a cache.
    /// Returns whether the pipeline was reconfigured.
    @discardableResult
    func syncImageScope() -> Bool {
        guard api != nil else { return false }
        let scope = Self.imageScope(baseURL: config.baseURL, email: auth.user?.email)
        guard scope != imageScope else { return false }
        imageScope = scope
        // The pipeline now resolves downloaded pages through the store's
        // snapshot, which only follows the store's own scope. Bring the
        // store along (a no-op when it already moved — boot, login and
        // server changes do it themselves; a token refresh does not).
        offline.scopeChanged()
        bookFacts.scopeChanged()
        notes.scopeChanged()
        let handle = imageAPI
        let offlineFiles = offline.fileIndex
        ImagePipeline.shared.configure(ImagePipeline.Configuration(
            scope: scope,
            fetch: { url, ifNoneMatch in
                try await handle.imageFetch(url: url, ifNoneMatch: ifNoneMatch)
            },
            offlineFile: { url in
                // SW cache-first equivalent: a downloaded page wins over
                // the network. Resolved from the store's thread-safe
                // snapshot — no main-actor hop, no file system access here;
                // the pipeline reads the candidate off the main thread.
                offlineFiles.candidateFile(for: url)
            }))
        return true
    }

    // MARK: - Reader presentation

    /// Every "open this work" tap (tiles, continue shelf, series button,
    /// search, downloads) lands here so the gates live in one place:
    /// a paired leader's pick is a shared OPEN_WORK intent, an unreadable
    /// work never opens offline (spec §6), and the visibility guard
    /// queues pending verdicts behind a refresh.
    func openWork(_ path: String, fromStart: Bool = false, sourceID: String? = nil) {
        // Opt-in measurement: the open is timed from the tap, gates included.
        let tappedAt = PerfMonitor.shared.map { _ in CACurrentMediaTime() }
        // Before anything else: neither the partner nor a connection can
        // open a damaged file. What this device has of it does not help the
        // partner.
        if refusesBroken(path, isShared: pair.leadsBook && online.isOnline) { return }
        // Paired + leader: a work pick is a shared OPEN_WORK intent, never
        // a local solo open (pairController navHandler equivalent). The
        // follower's tap stays local — the pair survives its own browse. So
        // does the leader's while the server cannot be reached.
        if pair.leadsBook {
            if online.isOnline {
                pairPicks.choose(path, fromStart: fromStart)
                return
            }
            pairPicks.forget()
        }
        // spec §6: an unreadable work never opens while offline/connecting
        // — the web openWork-intent guard (greyed tiles' promise kept).
        if !online.isOnline, library?.workReadable(path) != true {
            // The web's wording and its error toast; felt and spoken too,
            // so a glance away from the screen does not miss it.
            refuse("オフラインのため読めません")
            return
        }
        // spec §9 fail-open: offline with no snapshot, pending can never
        // resolve — open directly (the download filter already gated).
        let verdict: VisibilityStore.GuardResult =
            visibility.failOpen(isOnline: online.isOnline)
                ? .allow : visibility.guardPath(path)
        switch verdict {
        case .pending:
            Task {
                await visibility.refresh()
                guard visibility.guardPath(path) != .hidden else { return }
                presentSolo(path, fromStart: fromStart, sourceID: sourceID, tappedAt: tappedAt)
            }
        case .hidden:
            return
        case .allow:
            presentSolo(path, fromStart: fromStart, sourceID: sourceID, tappedAt: tappedAt)
        }
    }

    /// A volume whose file is damaged says so instead of opening — unless it
    /// is hidden, in which case nothing may tell that it is there.
    private func refusesBroken(_ path: String, isShared: Bool) -> Bool {
        guard let library,
              isShared ? library.isDamaged(path) : library.isBroken(path) else { return false }
        let mayTell = {
            self.visibility.failOpen(isOnline: self.online.isOnline)
                || self.visibility.guardPath(path) == .allow
        }
        if mayTell() {
            refuse(BrokenVolumes.notice)
        } else if visibility.guardPath(path) == .pending {
            Task {
                await visibility.refresh()
                if mayTell() { refuse(BrokenVolumes.notice) }
            }
        }
        return true
    }

    private func refuse(_ text: String) {
        showNotice(text, isError: true)
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
        UIAccessibility.post(notification: .announcement, argument: text)
    }

    private func presentSolo(_ path: String, fromStart: Bool, sourceID: String?,
                             tappedAt: CFTimeInterval? = nil) {
        readerZoomSource = sourceID
        openReader = .solo(path: path, fromStart: fromStart)
        if let tappedAt { PerfMonitor.shared?.readerOpenBegan(at: tappedAt) }
    }

    /// The open reader leads to another book: what another device reads now,
    /// or the way back from it. Local also for a paired leader — the reader
    /// that asks is a solo one, which a pair leaves alone. `canOffer` has
    /// the gates of `openWork`; false when they say no. Only in place of a
    /// reader, whose `readerOwner` stays: one already closed (an account
    /// switch) must not come back as the next account's.
    func openBook(_ hop: ReaderHop) -> Bool {
        guard openReader != nil, library?.canOffer(hop.path) == true else { return false }
        readerHop = hop
        presentSolo(hop.path, fromStart: false, sourceID: readerZoomSource)
        return true
    }

    /// The hop that opened `path`. Once only: a reader presented again
    /// later (a sign-in) goes on from the saved position.
    func takeReaderHop(to path: String) -> ReaderHop? {
        defer { readerHop = nil }
        return readerHop.flatMap { ServerPath.same($0.path, path) ? $0 : nil }
    }

    func readerReads(_ volume: String) {
        readerVolume = volume
    }

    /// The solo cover was dismissed (close button or system gesture).
    func closeSoloReader() {
        showShelfOfReader()
        openReader = nil
    }

    /// A finger begins to take the solo reader down: the shelf it leads back
    /// to is behind it.
    func uncoverShelf() {
        guard openReader != nil else { return }
        showShelfOfReader()
        isShelfUncovered = true
    }

    /// The finger has left the reader where it was.
    func coverShelf() { isShelfUncovered = false }

    private func showShelfOfReader() {
        if case .solo(let path, _) = openReader { showShelf(holding: readerVolume ?? path) }
    }

    /// The paired cover was dismissed by hand. A black one stays: it goes
    /// when the line is back or the pair is over.
    func suppressPairedReader() {
        guard pair.readerIsOpen, !pair.isBlackedOut else { return }
        // Closing leaves no page to go by.
        if pairWork == .shown, let page = pair.projection {
            showShelf(holding: page.ref?.folder ?? page.chapterFolder)
        }
        pair.closeReader()
    }

    /// The shelf's pair row was tapped.
    func reenterPairedReader() {
        guard canReenterPairedReader else { return }
        pair.reopenReader()
    }

    /// The paired reader is on screen, or has light again. A page that was
    /// not there is asked for anew: its file may have been mended.
    func pairedReaderCameUp() {
        if missingPairPage != nil { missingPairPage = nil }
    }

    /// The paired reader could not load its page.
    func pairPageFailed(_ ref: PairPageRef, _ error: any Error) {
        guard case ImagePipelineError.unavailable(status: 404) = error else { return }
        missingPairPage = ref.key
    }

    /// The app came or went: the phase of all its windows together, which a
    /// launch without one never reports. Nobody has left the pair while one
    /// window is still up.
    func appPhaseChanged(_ phase: ScenePhase) {
        guard phase != .background else {
            pair.scenePhase(.background)
            // One started behind the screen has not left it.
            if screenGate.isOpen { courier?.leave() }
            return
        }
        // It comes on the screen before it is active, and can leave again
        // without having been.
        screenGate.open()
        if isProbeDue, let api {
            isProbeDue = false
            Task { await probe(api) }
        }
        if phase == .active { pair.scenePhase(.active) }
        if phase == .active || courier?.isAway == true { courier?.comeForward() }
    }

    /// The presentation host reports cover on/off — the tree poll pauses
    /// while someone reads and resumes on dismiss (spec 7.1).
    func setReaderPresented(_ presented: Bool) {
        isReaderPresented = presented
        progress.isShelfCovered = presented
        library?.pollingSuspended = presented
        readerPresentedChanges.send(presented)
        if !presented { autoKeeper?.replan(atOnce: true) }
    }

    /// One-line toast; a newer notice replaces the older one and restarts
    /// its clock (the previous auto-clear must not cut it short). An error
    /// (a refused action) stays 5 s, as the web's error toast; others 2 s,
    /// unless it `stays` as long.
    func showNotice(_ text: String, isError: Bool = false, stays: Bool = false) {
        notice = text
        noticeIsError = isError
        noticeAt = Date()
        noticeTask?.cancel()
        let duration = Duration.seconds(isError || stays ? 5 : 2)
        notices.send(Notice(text: text, duration: duration))
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.notice = nil
            self?.noticeIsError = false
        }
    }

    /// The shelf was pulled down, or 再読み込み chosen: what is new in the
    /// library, and new covers of what was replaced. Says when that did not
    /// work: the shelf looks the same as when nothing has changed.
    func reloadLibrary() async {
        guard let library else { return }
        let rescan = await library.reload()
        guard library === self.library else { return }
        // By the names of the new tree: a cover made of several works would
        // get a hole where one of the old tree is gone.
        if online.isOnline {
            await ImagePipeline.shared.askAgain()
            ImageRetry.shared.askAgain()
        }
        switch rescan {
        case .done, .notAsked:
            break
        case .goesOn:
            let text = "まだ読み直しています。終わると棚に出ます"
            // After a minute of waiting nobody looks at that very moment.
            showNotice(text, stays: true)
            UIAccessibility.post(notification: .announcement, argument: text)
        case .failed(let why):
            refuse("蔵書を読み直せませんでした: \(why)")
        }
    }

    /// spec §7 online reconciliation — everything the web's
    /// `connectivity → online` handler re-runs after a recovery: tree
    /// reload + fill poll, visibility/facets re-fetch, a re-search when
    /// a query is live, and the sync of reading positions and notes. Also a
    /// saved pair, which a launch without the server could not go back to.
    func onlineRecovered() {
        pair.bootResume()
        Task {
            await library?.loadAfterRecovery()
            library?.startPolling()
            ImageRetry.shared.networkReturned()
            await visibility.refresh()
            await search.loadFacets()
            if search.active { await search.search() }
            await progress.syncWithServer()
            autoKeeper?.replan()
        }
        Task { await notes.syncWithServer() }
    }

    /// PairStore providers — injected per API rebuild so a server switch
    /// can never resolve pages or veto picks against the wrong backend.
    private func configurePair() {
        pair.openWorkResolver = { [weak self] folder, fromStart in
            await self?.resolveInitialPageRef(folder, fromStart: fromStart)
        }
        pair.visibilityBlocks = { [weak self] path in
            self?.visibility.guardPath(path) != .allow
        }
        pair.bootstrapWork = { [weak self] in
            guard let self, let last = self.progress.lastRead,
                  await self.maySharePairWork(last.path),
                  let ref = await self.resolveInitialPageRef(last.path)
            else { return nil }
            return (last.path, ref)
        }
        pair.mayMove = { [weak self] in self?.pairWork == .shown }
        pair.renewToken = { [weak self] in _ = await self?.renewSignIn() }
        pair.onLive = { [weak self] in
            guard let self, let alone = self.pairPicks.lineIsBack() else { return }
            self.openWork(alone.folder, fromStart: alone.fromStart)
        }
        pair.onEnded = { [weak self] reason, wasLive in
            guard let self else { return }
            if wasLive {
                self.pairPicks.forget()
            } else if let alone = self.pairPicks.lineIsBack() {
                self.openWork(alone.folder, fromStart: alone.fromStart)
            }
            // The shelf has said for up to 300 s that the pair of the last
            // launch is being taken up again.
            if wasLive || reason == "resume_expired" {
                self.showNotice(PairWords.ended(reason), isError: reason != "left")
            }
        }
        pair.onLeft = { [weak self] in self?.pairPicks.forget() }
        // The seat of earlier versions names no account, and is long gone.
        UserDefaults.standard.removeObject(
            forKey: "bookq.pairSync.v1.\(config.baseURL?.host ?? "default")")
        if pairWatch == nil {
            pairWatch = Publishers.Merge3(pair.objectWillChange, visibility.objectWillChange,
                                          online.objectWillChange)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.followPair() }
        }
    }

    /// Whether the other device may hear of `path`. An unknown judgment is
    /// asked for once; without an answer the work stays unsaid.
    private func maySharePairWork(_ path: String) async -> Bool {
        if visibility.guardPath(path) == .pending { await visibility.refresh() }
        return visibility.guardPath(path) == .allow
    }

    /// Tells the keeper what is read in the shared reader: it saves no
    /// position and is no `ReaderSession`, but its book is being read.
    private func followPairedReader() {
        guard pair.readerIsOpen else {
            let left = pairedLeaves
            pairedLeaves = []
            if !left.isEmpty { autoKeeper?.readerLeft(left) }
            return
        }
        guard pairWork == .shown, let page = pair.projection else { return }
        let leaf = page.ref?.folder ?? page.chapterFolder
        if let last = pairedLeaves.last, ServerPath.same(last, leaf) { return }
        autoKeeper?.readerEntered(leaf)
        pairedLeaves.append(leaf)
        if pairedLeaves.count > 2 { autoKeeper?.readerLeft([pairedLeaves.removeFirst()]) }
    }

    private func followPair() {
        followPairedReader()
        visibilityPrompt.isSilenced = pair.isBlackedOut
        // Another page, or the same one once it comes back, is asked for.
        if missingPairPage != nil, pair.projection?.ref?.key != missingPairPage {
            missingPairPage = nil
        }
        // Asked again every 3 s for as long as nobody knows whether the
        // shared work may show here.
        guard pairJudging == nil, pairWork == .unknown else { return }
        pairJudging = Task { [weak self, clock] in
            while let self, self.pairWork == .unknown {
                await self.visibility.refresh()
                guard (try? await clock.sleep(3)) != nil else { break }
            }
            self?.pairJudging = nil
        }
    }

    /// Leaves the pair before its account or server goes away.
    private func leavePair() {
        if pair.hasSeat { pair.leave() }
        pair.setAside()
    }

    /// `_resolveInitialPageRef` — leaf folders take all children, mixed
    /// folders image children only, others fall back to /api/v1/images.
    /// Index = saved resume page clamped into range (web _pickRef), or
    /// the first page for `fromStart`.
    func resolveInitialPageRef(_ folder: String, fromStart: Bool = false) async -> PairPageRef? {
        await Self.initialPageRef(
            folder: folder, tree: library?.tree ?? [],
            images: { try? await self.api?.images(folder: folder) },
            savedPage: fromStart ? nil : progress.entries[folder]?.page)
    }

    /// Pure core of `resolveInitialPageRef` — extracted for tests (web
    /// `_resolveInitialPageRef` parity: leaf = all children, mixed =
    /// image children only, fallback = fetched listing; saved resume
    /// page clamped into range).
    static func initialPageRef(
        folder: String, tree: [TreeNode],
        images: () async -> [String]?,
        savedPage: Int?
    ) async -> PairPageRef? {
        var names: [String]? = nil
        if let node = BrowseModel.node(at: folder, in: tree) {
            if BrowseModel.hasOnlyImages(node) {
                names = (node.children ?? []).map(\.name)
            } else if BrowseModel.hasImages(node) {
                names = (node.children ?? []).filter(\.isImage).map(\.name)
            }
        }
        if names == nil { names = await images() }
        guard let names, !names.isEmpty else { return nil }
        let idx = min(max(savedPage ?? 0, 0), names.count - 1)
        return PairPageRef(folder: folder, name: names[idx])
    }

    /// spec §7 offline-first boot: never gate the UI on a probe — the
    /// library renders its snapshot immediately (`.ready`) and the
    /// version/auth probe runs in the background. 401 still routes to
    /// `.login`; a dead server just leaves the machine `.connecting`
    /// (the badge shows it) instead of stranding the user on onboarding.
    /// `GET /api/v1/version` doubles as the auth probe — v1 has no /me,
    /// identity comes from the access-token JWT claims instead. The probe
    /// stays time-boxed at 15 s (dead hosts blackhole TCP inside the
    /// default ~75 s connection timeout).
    func boot() async {
        let launching = !hasBooted
        hasBooted = true
        guard let api else { phase = .onboarding; return }
        bootError = nil
        #if DEBUG
        if Self.uitestResetRequested() {
            // Positions live server-side too — wipe them before the UI is
            // ready, so no sync (foregrounded, online recovery, the one
            // below) can pull the previous test's position back in.
            // Time-boxed: a dead server must not hold the UI back.
            _ = try? await Self.withTimeout(seconds: 5) {
                try await api.deleteReadingPosition()
            }
        }
        #endif
        // The book being read comes up in the place of the shelf, not over
        // it: together with `.ready`, no await between, and without the
        // cover's slide. Not through `openWork`: at launch the app still
        // counts as offline and would refuse it.
        withTransaction(\.disablesAnimations, true) {
            if launching, let path = bookToResume {
                presentSolo(path, fromStart: false, sourceID: nil)
            }
            phase = .ready
        }
        await probe(api)
    }

    /// The version/auth probe of `boot()`. Not before the app is on the
    /// screen: its time would run out at the gate (`ScreenGate`).
    private func probe(_ api: BookqAPI) async {
        isProbeDue = !screenGate.isOpen
        guard screenGate.isOpen else { return }
        print("[bookq] boot: ready (offline-first), probing \(api.baseURL)")
        do {
            _ = try await Self.withTimeout(seconds: 15) { try await api.version() }
            // A server switch or re-login rebuilt the client while the
            // probe was out: the boot() that came with it owns the phase.
            guard api === self.api else { return }
            // Account switch — the previous user's per-account state
            // (visibility, offline records) must not bleed through; a
            // same-account reboot keeps its cached snapshot.
            visibility.accountChanged(to: browseScope)
            offline.scopeChanged()
            bookFacts.scopeChanged()
            notes.scopeChanged()
            progress.scopeChanged()
            // A 401 during the probe refreshes the token, which can swap
            // the account the image cache is scoped to.
            syncImageScope()
            Task { await syncPositions() }
            pair.bootResume()
            print("[bookq] boot: probe ok")
        } catch APIError.unauthorized {
            // An old server's 401 must not send the new server to login.
            guard api === self.api else { return }
            askToSignIn()
            print("[bookq] boot: unauthorized → login")
        } catch {
            guard api === self.api else { return }
            bootError = error.localizedDescription
            print("[bookq] boot: probe failed → stays ready (offline): \(error)")
        }
    }

    /// Timeout marker for the boot probe.
    private struct BootTimeout: Error {}

    /// Race `work` against a deadline; the loser is cancelled.
    private static func withTimeout<T: Sendable>(
        seconds: UInt64,
        work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(nanoseconds: seconds * 1_000_000_000)
                try Task.checkCancellation()
                throw BootTimeout()
            }
            defer { group.cancelAll() }
            guard let r = try await group.next() else { throw BootTimeout() }
            return r
        }
    }

    /// `bookq://config?server=<url>` — deep link to (re)point the app at a
    /// server; works through `devicectl device process openURL`, a QR code,
    /// or a web link. Server switches always log out first, so a hostile
    /// link can never smuggle a Bearer token to another host.
    func handleDeepLink(_ url: URL) {
        guard url.scheme == "bookq", url.host == "config",
              let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let server = comps.queryItems?.first(where: { $0.name == "server" })?.value,
              !server.isEmpty else { return }
        print("[bookq] deep link: server → \(server)")
        config.serverURLString = server
        serverURLChanged()
    }

    /// Server URL was saved in onboarding/settings → rebuild and probe.
    /// Old-scope state is dropped before the new host is probed so a
    /// slow first response cannot serve another server's downloads or
    /// hidden-root set.
    func serverURLChanged() {
        leavePair()
        courier?.signedOut()
        auth.logout()
        closeReaderOfAnotherOwner()
        browseScroll.clear()
        visibility.accountChanged()
        configureAPI()
        offline.scopeChanged()
        bookFacts.scopeChanged()
        notes.scopeChanged()
        progress.scopeChanged()
        Task { await boot() }
    }

    /// Definitive session death — only a live Ready session drops to
    /// Login (mid-boot/onboarding states are untouched). `openReader` and
    /// `navPath` are kept: re-login returns `phase` to `.ready` and the
    /// still-set `openReader` re-presents the reader at its saved page.
    func sessionDidExpire() {
        courier?.signedOut()
        guard phase == .ready else { return }
        askToSignIn()
    }

    private func askToSignIn() {
        // "Read from the start" applied to the open that just happened, and
        // the volume to the page it opened at; the re-presented reader
        // resumes where the user actually got to instead of reopening there
        // and overwriting that position.
        if case .solo(let path, _) = openReader {
            openReader = .solo(path: readerVolume ?? path, fromStart: false)
        }
        // The seat stays saved: the same reader takes it back.
        pair.setAside()
        phase = .login
    }

    /// Foreground session keepalive — proactively exercises the refresh
    /// token so a server restart that wiped the in-memory refresh store
    /// surfaces at resume (sessionExpired → .login) instead of as dead
    /// pages mid-read. Reactive 401s cover the same path during use;
    /// transient refresh failures are ignored (nil → nothing happens).
    /// Then pulls the reading position (spec 7.1): a book read on another
    /// device shows up on the continue shelf without a relaunch. The
    /// store coalesces this with boot/online-recovery syncs. Bookmarks set
    /// on another device come along.
    func foregrounded() {
        guard phase == .ready else { return }
        Task {
            _ = await renewSignIn()
            // A refresh rejected just now already moved to .login: the
            // signed-out scope (host|anon) must not purge the decoded
            // pages a same-account re-login re-presents.
            guard phase == .ready else { return }
            syncImageScope()
            Task { await notes.syncWithServer() }
            await syncPositions()
        }
    }

    /// Takes over what other devices read — once it is known what they hid:
    /// the open reader names a book that is read elsewhere, and while it is
    /// up nothing else asks for the hidden list.
    private func syncPositions() async {
        await visibility.refresh(afterChange: true)
        // The session may have ended over that request. The reader going
        // off the screen still saves, to the account it was opened under.
        guard phase == .ready else { return }
        await progress.syncWithServer()
        autoKeeper?.replan()
    }

    func didLogin() {
        configureAPI()
        // A different account signing in must not inherit the previous
        // owner's hidden roots or offline records.
        visibility.signedIn(to: browseScope)
        offline.scopeChanged()
        bookFacts.scopeChanged()
        notes.scopeChanged()
        progress.scopeChanged()
        closeReaderOfAnotherOwner()
        pair.setAside()
        pair.bootResume()
        phase = .ready
    }

    private var currentOwner: ReaderOwner {
        ReaderOwner(server: config.baseURL, account: auth.user?.email)
    }

    /// The reader kept across a sign-in or a server change goes when it
    /// was opened under another server or account: the next person must not
    /// see the previous one's book.
    private func closeReaderOfAnotherOwner() {
        if openReader != nil, let readerOwner, readerOwner.gaveWay(to: currentOwner) {
            openReader = nil
        }
    }

    func logout() {
        leavePair()
        courier?.signedOut()
        auth.logout()
        browseScroll.clear()
        // Drop decoded images and abort in-flight fetches — nothing
        // fetched with the signed-out account's token may land in a cache.
        // The pipeline is unconfigured now, so the next configureAPI must
        // configure it again even for the same scope.
        ImagePipeline.shared.reset()
        imageScope = nil
        phase = .login
    }
}

/// Lock-guarded handle to the current `BookqAPI` for the image pipeline's
/// `@Sendable` fetch closure, which runs off the main actor.
final class ImageAPIHandle: Sendable {
    private let api = OSAllocatedUnfairLock<BookqAPI?>(initialState: nil)

    func set(_ newValue: BookqAPI?) {
        api.withLock { $0 = newValue }
    }

    func imageFetch(url: URL, ifNoneMatch: String?) async throws -> ImageFetchResult {
        guard let current = api.withLock({ $0 }) else {
            throw ImagePipelineError.notConfigured
        }
        return try await current.imageFetch(url: url, ifNoneMatch: ifNoneMatch)
    }
}
