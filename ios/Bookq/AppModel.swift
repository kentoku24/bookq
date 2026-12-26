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
    /// The solo reader request — only `.solo` is ever stored here; the
    /// paired reader derives from PairStore in the presentation host.
    /// Kept across session expiry: re-login returns to `.ready` and the
    /// host re-presents the reader at its saved page.
    @Published var openReader: ReaderPresentation? {
        didSet {
            guard openReader != oldValue else { return }
            if openReader == nil {
                readerIdentity = nil
                readerOpenedAtLaunch = false
            } else if readerIdentity == nil {
                readerIdentity = currentReaderIdentity()
            }
        }
    }
    /// Server + account the current solo reader belongs to. `didLogin()`
    /// and `serverURLChanged()` drop a reader opened under another pair.
    private struct ReaderIdentity: Equatable {
        var server: String
        var account: String?
    }
    private var readerIdentity: ReaderIdentity?
    /// True until the reader opened by launch resume has appeared: the
    /// presentation host skips the slide-up so the shelf never shows.
    private(set) var readerOpenedAtLaunch = false
    /// Only the first `boot()` of a process attempts the launch resume;
    /// a later boot, or a sign-in, stays on the shelf.
    private var launchResumeAttempted = false
    /// A deferred launch-resume decision is valid only for this generation.
    /// Manual opens and identity changes advance it, so a slow connectivity
    /// verdict cannot pull the user back into an automatic reader.
    private var launchResumeGeneration = 0
    private var launchResumeSubscription: AnyCancellable?
    /// Test seam: AppModel normally uses OfflineStore's Documents root.
    private let offlineRootOverride: URL?

    /// `matchedTransitionSource` id of the view that opened the reader
    /// (tile, shelf card, series button) — the zoom transition's anchor.
    @Published private(set) var readerZoomSource: String?
    /// workEpoch whose paired reader the user closed by hand: it is not
    /// auto-presented again until the next shared work commit (#216).
    @Published private(set) var pairSuppressedEpoch: Int?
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

    /// Browse scroll positions that outlive their grid — the root's, which
    /// search replaces while a query is live. Kept by item id, per account
    /// scope (`browseScope`): another account or server reads nothing.
    private var browseScroll = BrowseScrollMemory()

    /// Same host-only "host|email" string the image and offline stores use.
    private var browseScope: String {
        Self.imageScope(baseURL: config.baseURL, email: auth.user?.email)
    }

    func browseAnchor(level: String) -> BrowseScrollAnchor? {
        browseScroll.anchor(level: level, scope: browseScope)
    }

    func saveBrowseAnchor(_ anchor: BrowseScrollAnchor?, level: String) {
        browseScroll.save(anchor, level: level, scope: browseScope)
    }

    let config = AppConfig()
    let auth = AuthManager()
    /// Local reading positions — namespaced by server origin+account.
    /// Unlike the image/offline caches, positions are user data rather
    /// than re-downloadable content: two ports or schemes on one host can
    /// be different libraries and must never resume each other. Lazy: the
    /// scope closure needs self.
    private(set) lazy var progress = ReadingProgressStore(
        scopeProvider: { [weak self] in
            Self.progressScope(baseURL: self?.config.baseURL, email: self?.auth.user?.email)
        },
        adoptsUnscopedLegacy: false)
    /// Offline downloads — survives API rebuilds via provider closures.
    /// Records/files are namespaced by host+account so a server or user
    /// switch can never expose another scope's downloads.
    private(set) lazy var offline = OfflineStore(
        apiProvider: { [weak self] in self?.api },
        originalImages: { [weak self] in self?.config.originalImages ?? false },
        scopeProvider: { [weak self] in
            let host = self?.config.baseURL?.host ?? "anon"
            return "\(host)|\(self?.auth.user?.email ?? "anon")"
        },
        root: offlineRootOverride)
    /// Hidden-root state machine (browse/visibility.js equivalent).
    private(set) lazy var visibility = VisibilityStore(
        apiProvider: { [weak self] in self?.api },
        scopeProvider: { [weak self] in self?.browseScope ?? "anon|anon" })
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
        persistKey: { [weak self] in
            "bookq.pairSync.v1.\(self?.config.baseURL?.host ?? "default")" })
    private(set) var api: BookqAPI?
    /// Published so views holding the old store re-render onto the new
    /// one after a server switch or login (configureAPI replaces it).
    @Published private(set) var library: LibraryStore?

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
    private var noticeTask: Task<Void, Never>?

    init(offlineRoot: URL? = nil) {
        offlineRootOverride = offlineRoot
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
                || key.hasPrefix("bookq.pairSync")
                || key.hasPrefix(ReaderPreferences.keyPrefix)
                || key == "originalImages" || key == "browseLayout" {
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
        let cfg = URLSessionConfiguration.default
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
                           lease: lease)
        self.api = api
        imageAPI.set(api)
        let library = LibraryStore(api: api)
        library.visibility = visibility
        library.offline = offline
        library.online = online
        library.pollingSuspended = isReaderPresented
        self.library = library
        syncImageScope()
        progress.attach(ProgressSync(api: api))
        configurePair()
    }

    /// The API client's 401 recovery. Checked here, on the main actor
    /// where `configureAPI` runs, and in the same turn in which
    /// `AuthManager` fixes the refresh target: a client retired while its
    /// 401 hopped over must not rotate the replacement session's token.
    func refreshAccessToken(for lease: CredentialScope.Lease) async -> String? {
        guard lease.isCurrent else { return nil }
        return await auth.refreshAccessToken()
    }

    /// The image cache scope — the same host-only "host|email" string the
    /// offline store uses, so a server or account switch never serves
    /// another scope's cached pages while identical content on one host can
    /// still share its re-downloadable cache.
    static func imageScope(baseURL: URL?, email: String?) -> String {
        "\(baseURL?.host ?? "anon")|\(email ?? "anon")"
    }

    /// The reading-position scope. Positions are user data, not cache:
    /// `CredentialOrigin` keeps scheme, host and effective port apart, and
    /// spells default ports out so the explicit and implicit forms of one
    /// server still share a scope.
    static func progressScope(baseURL: URL?, email: String?) -> String {
        let server = baseURL.flatMap(CredentialOrigin.init)?.serialized ?? "anon"
        return "\(server)|\(email ?? "anon")"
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
        // Paired + leader: a work pick is a shared OPEN_WORK intent, never
        // a local solo open (pairController navHandler equivalent). The
        // follower's tap stays local — the pair survives its own browse.
        if pair.role == .leader && pair.paired {
            Task { _ = await pair.pickWork(folder: path, fromStart: fromStart) }
            return
        }
        // spec §6: an unreadable work never opens while offline/connecting
        // — the web openWork-intent guard (greyed tiles' promise kept).
        if !online.isOnline, library?.workReadable(path) != true {
            // The web's wording and its error toast; felt and spoken too,
            // so a glance away from the screen does not miss it.
            let text = "オフラインのため読めません"
            showNotice(text, isError: true)
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            UIAccessibility.post(notification: .announcement, argument: text)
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

    private func presentSolo(_ path: String, fromStart: Bool, sourceID: String?,
                             tappedAt: CFTimeInterval? = nil) {
        cancelDeferredLaunchResume()
        readerZoomSource = sourceID
        readerOpenedAtLaunch = false
        readerIdentity = currentReaderIdentity()
        openReader = .solo(path: path, fromStart: fromStart)
        if let tappedAt { PerfMonitor.shared?.readerOpenBegan(at: tappedAt) }
    }

    /// The solo cover was dismissed (close button or system gesture).
    func closeSoloReader() {
        readerOpenedAtLaunch = false
        openReader = nil
    }

    /// The reader cover appeared — its launch presentation is over.
    func readerDidAppear() {
        if readerOpenedAtLaunch { readerOpenedAtLaunch = false }
    }

    private func currentReaderIdentity() -> ReaderIdentity {
        ReaderIdentity(server: config.baseURL?.absoluteString ?? config.serverURLString,
                       account: auth.user?.email)
    }

    /// A login or server switch invalidates a reader opened for another
    /// server/account pair. Session expiry (logout before `didLogin`) is
    /// not one: only these two entry points compare.
    private func clearReaderIfIdentityChanged() {
        guard openReader != nil else { return }
        if readerIdentity != currentReaderIdentity() {
            openReader = nil
        }
    }

    /// The paired cover was dismissed by hand — remember its epoch.
    func suppressPairedReader() {
        pairSuppressedEpoch = pair.lastState?.workEpoch
    }

    /// The 同期中 banner: -1 never equals a real workEpoch, so the host's
    /// gate sees a mismatch and presents the paired reader again.
    func reenterPairedReader() {
        pairSuppressedEpoch = -1
    }

    /// The presentation host reports cover on/off — the tree poll pauses
    /// while someone reads and resumes on dismiss (spec 7.1).
    func setReaderPresented(_ presented: Bool) {
        isReaderPresented = presented
        library?.pollingSuspended = presented
        readerPresentedChanges.send(presented)
    }

    /// One-line toast; a newer notice replaces the older one and restarts
    /// its clock (the previous auto-clear must not cut it short). An error
    /// (a refused action) stays 5 s, as the web's error toast; others 2 s.
    func showNotice(_ text: String, isError: Bool = false) {
        notice = text
        noticeIsError = isError
        noticeAt = Date()
        noticeTask?.cancel()
        let seconds: UInt64 = isError ? 5 : 2
        noticeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.notice = nil
            self?.noticeIsError = false
        }
    }

    /// spec §7 online reconciliation — everything the web's
    /// `connectivity → online` handler re-runs after a recovery: tree
    /// reload + fill poll, visibility/facets re-fetch, a re-search when
    /// a query is live, and reading-position sync.
    func onlineRecovered() {
        Task {
            await library?.load()
            library?.startPolling()
            ImageRetry.shared.networkReturned()
            await visibility.refresh()
            await search.loadFacets()
            if search.active { await search.search() }
            await progress.syncWithServer()
        }
    }

    /// PairStore providers — injected per API rebuild so a server switch
    /// can never resolve pages or veto picks against the wrong backend.
    private func configurePair() {
        pair.openWorkResolver = { [weak self] folder, fromStart in
            await self?.resolveInitialPageRef(folder, fromStart: fromStart)
        }
        pair.visibilityBlocks = { [weak self] path in
            self?.visibility.guardPath(path) == .hidden
        }
        pair.bootstrapWork = { [weak self] in
            guard let self, let last = self.progress.lastRead,
                  let ref = await self.resolveInitialPageRef(last.path)
            else { return nil }
            return (last.path, ref)
        }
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
        let isLaunchBoot = !launchResumeAttempted
        launchResumeAttempted = true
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
        // Launch resume: the tree snapshot, reading positions and hidden
        // roots are already on the device. A downloaded candidate can open
        // before the probe; one that needs the network waits for the first
        // connectivity verdict, because the machine's initial `.offline` is
        // only the offline-first placeholder, not evidence of a dead server.
        if isLaunchBoot, openReader == nil {
            switch launchResumeAction() {
            case .open(let path):
                presentLaunchResume(path)
            case .waitForConnectivity:
                deferLaunchResume(api: api)
            case .stayOnShelf:
                break
            }
        }
        phase = .ready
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
            progress.scopeChanged()
            // A 401 during the probe refreshes the token, which can swap
            // the account the image cache is scoped to.
            syncImageScope()
            Task { await progress.syncWithServer() }
            pair.bootResume()
            print("[bookq] boot: probe ok")
        } catch APIError.unauthorized {
            // An old server's 401 must not send the new server to login.
            guard api === self.api else { return }
            phase = .login
            print("[bookq] boot: unauthorized → login")
        } catch {
            guard api === self.api else { return }
            bootError = error.localizedDescription
            print("[bookq] boot: probe failed → stays ready (offline): \(error)")
        }
    }

    private enum LaunchConnectivity {
        case unknown, online, offline
    }

    private enum LaunchResumeAction {
        case open(String)
        case waitForConnectivity
        case stayOnShelf
    }

    /// The current connectivity as evidence for the launch decision. The
    /// initial `.offline` state is only the offline-first placeholder; it
    /// becomes a negative answer only after a probe cycle finishes.
    private var launchConnectivity: LaunchConnectivity {
        if online.isOnline { return .online }
        if online.state == .offline, online.hasVerdict { return .offline }
        return .unknown
    }

    /// The launch-resume decision from local state, plus the connectivity
    /// evidence when a candidate needs the network. A fully readable work is
    /// safe in either connectivity and never waits. Otherwise online opens
    /// the newest candidate, confirmed offline falls back to the newest
    /// readable download (or the shelf), and an unknown first verdict only
    /// defers — it never treats the boot placeholder as offline.
    private func launchResumeAction(
        connectivity overrideConnectivity: LaunchConnectivity? = nil
    ) -> LaunchResumeAction {
        guard config.baseURL != nil, api != nil else { return .stayOnShelf }
        guard auth.token != nil, let user = auth.user, !user.email.isEmpty else { return .stayOnShelf }
        guard visibility.hasSnapshot else { return .stayOnShelf }
        guard !pair.hasSavedMember else { return .stayOnShelf }
        let records = progress.entries.map { path, entry in
            ResumeOpenTarget.Record(path: path, page: entry.page,
                                    total: entry.total, ts: entry.ts,
                                    lastVisible: entry.lastVisible)
        }
        let tree = library?.tree ?? []
        func resolve(_ candidates: [ResumeOpenTarget.Record]) -> String? {
            ResumeOpenTarget.resolve(records: candidates, tree: tree) { [weak self] path in
                self?.visibility.isHidden(path) ?? true
            }
        }
        func readable(_ path: String) -> Bool {
            library?.workReadable(path) == true
        }
        guard let best = resolve(records) else { return .stayOnShelf }
        if readable(best) { return .open(best) }

        switch overrideConnectivity ?? launchConnectivity {
        case .online:
            return .open(best)
        case .offline:
            let downloads = records.filter { readable($0.path) }
            if let fallback = resolve(downloads) { return .open(fallback) }
            return .stayOnShelf
        case .unknown:
            return .waitForConnectivity
        }
    }

    /// Wait for one connectivity verdict before opening a network-dependent
    /// launch candidate. The generation and API identity make a slow verdict
    /// harmless after the user opened something or switched server/account.
    private func deferLaunchResume(api: BookqAPI) {
        launchResumeGeneration &+= 1
        let generation = launchResumeGeneration
        launchResumeSubscription = nil
        online.start()
        launchResumeSubscription = online.$state
            .combineLatest(online.$hasVerdict)
            .sink { [weak self] state, hasVerdict in
                guard let self, hasVerdict else { return }
                guard generation == self.launchResumeGeneration,
                      self.openReader == nil,
                      self.phase == .ready,
                      api === self.api else {
                    if generation == self.launchResumeGeneration {
                        self.launchResumeSubscription = nil
                    }
                    return
                }
                self.launchResumeSubscription = nil
                let verdict: LaunchConnectivity = state == .online ? .online : .offline
                if case .open(let path) = self.launchResumeAction(connectivity: verdict) {
                    self.presentLaunchResume(path)
                }
            }
    }

    private func cancelDeferredLaunchResume() {
        launchResumeGeneration &+= 1
        launchResumeSubscription = nil
    }

    private func presentLaunchResume(_ path: String) {
        readerZoomSource = nil
        readerIdentity = currentReaderIdentity()
        readerOpenedAtLaunch = true
        openReader = .solo(path: path, fromStart: false, openedAutomatically: true)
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
        cancelDeferredLaunchResume()
        auth.logout()
        browseScroll.clear()
        visibility.accountChanged()
        configureAPI()
        offline.scopeChanged()
        progress.scopeChanged()
        clearReaderIfIdentityChanged()
        Task { await boot() }
    }

    /// Definitive session death — only a live Ready session drops to
    /// Login (mid-boot/onboarding states are untouched). `openReader` and
    /// `navPath` are kept: re-login returns `phase` to `.ready` and the
    /// still-set `openReader` re-presents the reader at its saved page.
    func sessionDidExpire() {
        cancelDeferredLaunchResume()
        guard phase == .ready else { return }
        // "Read from the start" applied to the open that just happened;
        // the re-presented reader resumes where the user actually got to
        // instead of reopening at page 0 and overwriting that position.
        if case .solo(let path, true, let openedAutomatically) = openReader {
            openReader = .solo(path: path, fromStart: false,
                               openedAutomatically: openedAutomatically)
        }
        phase = .login
    }

    /// Foreground session keepalive — proactively exercises the refresh
    /// token so a server restart that wiped the in-memory refresh store
    /// surfaces at resume (sessionExpired → .login) instead of as dead
    /// pages mid-read. Reactive 401s cover the same path during use;
    /// transient refresh failures are ignored (nil → nothing happens).
    /// Then pulls the reading position (spec 7.1): a book read on another
    /// device shows up on the continue shelf without a relaunch. The
    /// store coalesces this with boot/online-recovery syncs.
    func foregrounded() {
        guard phase == .ready else { return }
        Task {
            _ = await auth.refreshAccessToken()
            // A refresh rejected just now already moved to .login: the
            // signed-out scope (host|anon) must not purge the decoded
            // pages a same-account re-login re-presents.
            guard phase == .ready else { return }
            syncImageScope()
            await progress.syncWithServer()
        }
    }

    func didLogin() {
        cancelDeferredLaunchResume()
        configureAPI()
        // A different account signing in must not inherit the previous
        // owner's hidden roots or offline records.
        visibility.signedIn(to: browseScope)
        offline.scopeChanged()
        progress.scopeChanged()
        clearReaderIfIdentityChanged()
        phase = .ready
    }

    func logout() {
        cancelDeferredLaunchResume()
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
