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
        didSet { syncPairedReaderOpen() }
    }
    /// `matchedTransitionSource` id of the view that opened the reader
    /// (tile, shelf card, series button) — the zoom transition's anchor.
    @Published private(set) var readerZoomSource: String?
    /// workEpoch whose paired reader the user closed by hand: it is not
    /// auto-presented again until the next shared work commit (#216).
    @Published private(set) var pairSuppressedEpoch: Int?
    /// `offset` at the close, so a one-spread shift of the same book keeps
    /// the closed reader closed and another book brings it back (#777).
    @Published private(set) var pairSuppressedOffset: Int?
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

    /// Same "host|email" string the image, offline and progress stores use.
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
    /// Dual-reader sync (reader_sync server-ws equivalent). The saved seat
    /// is keyed by server+account: another account never inherits the
    /// previous one's pair (C16).
    private(set) lazy var pair = PairStore(
        url: { [weak self] in self?.api?.readerSyncURL },
        token: { [weak self] in self?.auth.tokenBox.token },
        transportFactory: { [weak self] in
            self?.pairTransportFactory() ?? PairSocket()
        },
        persistKey: { [weak self] in
            let scope = Self.imageScope(baseURL: self?.config.baseURL,
                                        email: self?.auth.user?.email)
            return "bookq.pairSync.v2.\(scope)" },
        clock: pairClock)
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

    /// Injected pair transport factory / clock / API session configuration
    /// (#777): lets tests drive reconnection and visibility/images without
    /// sleeping or reaching a real server.
    private let pairTransportFactory: () -> PairTransporting
    private let pairClock: PairClock
    private let sessionConfiguration: URLSessionConfiguration?
    private var cancellables = Set<AnyCancellable>()
    private var observed = false
    private var lastPairStatus: PairStore.Status?
    private var pairedVisibilityWatchTask: Task<Void, Never>?
    private var pairedVisibilityWatchToken = 0
    /// A terminal 404 applies only to the exact displayed page in the exact
    /// committed work generation. Sharing may replace the bytes in place;
    /// leaving the spread, reopening the reader, or committing the work
    /// again must therefore give the image pipeline another chance.
    private struct MissingPairedPage {
        let key: String
        let workEpoch: Int
        let manifestVersion: Int
    }
    @Published private var missingPairedPage: MissingPairedPage?
    /// While the pairing sheet is up the paired cover must wait for it
    /// to leave (SwiftUI cannot present both from one host cleanly).
    @Published private(set) var isPairSheetPresented = false

    init(pairTransportFactory: @escaping () -> PairTransporting = { PairSocket() },
         clock: PairClock? = nil,
         sessionConfiguration: URLSessionConfiguration? = nil) {
        self.pairTransportFactory = pairTransportFactory
        self.pairClock = clock ?? SystemPairClock()
        self.sessionConfiguration = sessionConfiguration
        Self.removeLegacyPairKeys()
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
        ensureObserved()
    }

    /// The previous version stored the host alone under
    /// `bookq.pairSync.v1.<host>` — which account it belonged to cannot be
    /// known, so it is never read and is deleted at launch (C16).
    static func removeLegacyPairKeys(in defaults: UserDefaults = .standard) {
        for key in defaults.dictionaryRepresentation().keys
        where key.hasPrefix("bookq.pairSync.v1.") {
            defaults.removeObject(forKey: key)
        }
    }

    private func ensureObserved() {
        guard !observed else { return }
        observed = true
        let pair = pair
        lastPairStatus = pair.status
        pair.$lastState
            .sink { [weak self] state in self?.pairStateObserved(state) }
            .store(in: &cancellables)
        pair.$status
            .sink { [weak self] status in self?.pairStatusObserved(status) }
            .store(in: &cancellables)
        pair.$projection
            .sink { [weak self] _ in self?.pairedProjectionObserved() }
            .store(in: &cancellables)
        visibility.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
                self?.updatePairedVisibilityWatch()
            }
            .store(in: &cancellables)
        online.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
                self?.updatePairedVisibilityWatch()
            }
            .store(in: &cancellables)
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
        let cfg = (sessionConfiguration?.copy() as? URLSessionConfiguration)
            ?? URLSessionConfiguration.default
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

    // MARK: - Paired reader presentation / values (#777)

    enum PairedReaderDisplay: Equatable {
        case blackout
        case page
        case reconnecting
        case unreadable
        case loading
    }

    private func hasBook(for state: PairSnapshot?) -> Bool {
        (state?.manifestVersion ?? 0) > 0 || pair.projection != nil
    }

    private func pairedGateOpen(_ state: PairSnapshot?) -> Bool {
        guard PairReaderGate.presents(state?.phase, role: pair.role,
                                      hasBook: hasBook(for: state)) else {
            return false
        }
        if let e = pairSuppressedEpoch, e >= 0, let s = state,
           s.workEpoch == e {
            return false
        }
        return true
    }

    /// Whether the paired cover should be presented right now.
    var showsPairedReader: Bool {
        pairedGateOpen(pair.lastState) && !isPairSheetPresented
    }

    func setPairSheetPresented(_ on: Bool) {
        guard isPairSheetPresented != on else { return }
        isPairSheetPresented = on
        syncPairedReaderOpen(pair.lastState)
    }

    private func pairedProjectionObserved() {
        if let missing = missingPairedPage,
           currentPageKey != missing.key {
            // The 404 belongs to the spread that was on screen when the
            // loader failed, not to the whole work. Moving away and back
            // is a fresh image-view task and must be allowed to refetch.
            missingPairedPage = nil
        }
        updatePairedVisibilityWatch()
    }

    private func pairStateObserved(_ state: PairSnapshot?) {
        if let e = pairSuppressedEpoch, e >= 0, let state {
            let closedOffset = pairSuppressedOffset ?? state.offset
            if PairModel.sameBook(closedEpoch: e, closedOffset: closedOffset,
                                  workEpoch: state.workEpoch, offset: state.offset) {
                // Still the same book (a one-spread shift): keep closed
                // and move the baseline along with it (C30).
                pairSuppressedEpoch = state.workEpoch
                pairSuppressedOffset = state.offset
            } else {
                pairSuppressedEpoch = -1
                pairSuppressedOffset = nil
            }
        }
        if let missing = missingPairedPage, let state,
           state.workEpoch != missing.workEpoch ||
            state.manifestVersion != missing.manifestVersion {
            // Re-picking or re-committing the same work is a fresh attempt,
            // even when its first page key is byte-for-byte identical.
            missingPairedPage = nil
        }
        syncPairedReaderOpen(state)
        updatePairedVisibilityWatch()
    }

    private func pairStatusObserved(_ status: PairStore.Status) {
        let previous = lastPairStatus
        lastPairStatus = status
        if case .ended(let reason) = status, previous != status {
            if reason == "resume_expired" {
                showNotice("再接続の期限が切れました", isError: true)
            }
            pairSuppressedEpoch = nil
            pairSuppressedOffset = nil
            missingPairedPage = nil
        }
        syncPairedReaderOpen(pair.lastState)
        updatePairedVisibilityWatch()
    }

    private func syncPairedReaderOpen(_ state: PairSnapshot?) {
        let open = pairedGateOpen(state) && !isPairSheetPresented &&
            openReader == nil
        if pair.pairedReaderOpen != open { pair.pairedReaderOpen = open }
    }

    private func syncPairedReaderOpen() {
        syncPairedReaderOpen(pair.lastState)
    }

    /// PairedReaderView reports its own appearance; the presentation host
    /// also drives this through the state observer.
    func setPairedReaderPresented(_ on: Bool) {
        if on {
            // Every fresh presentation is a fresh user-visible attempt. In
            // particular close/reopen of the same generation must re-enter
            // the image view instead of keeping an already-unmounted 404.
            missingPairedPage = nil
        }
        let open = on && pairedGateOpen(pair.lastState) &&
            !isPairSheetPresented && openReader == nil
        if pair.pairedReaderOpen != open { pair.pairedReaderOpen = open }
    }

    /// The shared work's folder (chapter folder, or the current page's).
    var sharedBookFolder: String? {
        if let p = pair.projection {
            if !p.chapterFolder.isEmpty { return p.chapterFolder }
            if let f = p.ref?.folder { return f }
        }
        if let s = pair.lastState, let m = pair.manifest,
           let id = s.spreadId, let i = m.spreadIndex(byId: id) {
            return m.spreadTable[i].chapterFolder
        }
        return nil
    }

    private var hasSharedBook: Bool {
        sharedBookFolder != nil &&
            (pair.projection != nil || pair.manifest != nil)
    }

    private enum PairedBookGate { case allow, hidden, pending }

    private func pairedBookGate(_ folder: String) -> PairedBookGate {
        if visibility.showAll { return .allow }
        if visibility.failOpen(isOnline: online.isOnline) { return .allow }
        switch visibility.guardPath(folder) {
        case .allow: return .allow
        case .hidden: return .hidden
        case .pending: return .pending
        }
    }

    private var currentPageKey: String? {
        guard let ref = pair.projection?.ref else { return nil }
        return "\(ServerPath.key(ref.folder))|\(ServerPath.key(ref.name))"
    }

    var pairedPageMissing: Bool {
        guard let key = currentPageKey, let missing = missingPairedPage,
              let state = pair.lastState else {
            return false
        }
        return key == missing.key &&
            state.workEpoch == missing.workEpoch &&
            state.manifestVersion == missing.manifestVersion
    }

    /// The page image answered 404 — this device cannot open the work
    /// (C23). Other failures leave the page and its retry badge alone.
    /// The record is deliberately scoped to the committed work generation:
    /// a transient share/replace race must not make the same page forever
    /// unreadable after it is committed or presented again.
    func reportPairedPageLoadFailed(url: URL, status: Int?,
                                    workEpoch: Int? = nil,
                                    manifestVersion: Int? = nil) {
        guard status == 404, let ref = pair.projection?.ref, let api,
              let state = pair.lastState else { return }
        let reportEpoch = workEpoch ?? state.workEpoch
        let reportMV = manifestVersion ?? state.manifestVersion
        // A response started before a re-commit must not condemn the fresh
        // generation merely because it finished after the STATE arrived.
        guard reportEpoch == state.workEpoch,
              reportMV == state.manifestVersion else { return }
        let expected = api.pageURL(folder: ref.folder, name: ref.name,
                                   original: config.originalImages)
        guard expected.absoluteString == url.absoluteString,
              let key = currentPageKey else { return }
        missingPairedPage = MissingPairedPage(
            key: key,
            workEpoch: state.workEpoch,
            manifestVersion: state.manifestVersion)
    }

    var pairedReaderDisplay: PairedReaderDisplay {
        if pair.isBlackedOut { return .blackout }
        if pair.role == .leader && pair.isReconnecting { return .reconnecting }
        if hasSharedBook, let folder = sharedBookFolder,
           pair.phase == .reading || pair.phase == .loading || pair.phase == .paused {
            switch pairedBookGate(folder) {
            case .hidden: return .unreadable
            case .pending: return .loading
            case .allow:
                if pairedPageMissing { return .unreadable }
                return .page
            }
        }
        if pairedPageMissing { return .unreadable }
        return .page
    }

    /// The line the paired screen shows (C9, C23, C26); nil when the page
    /// and chrome are enough. The black screen has visible text empty.
    var pairedReaderMessage: String? {
        switch pairedReaderDisplay {
        case .reconnecting: return "つなぎ直しています…"
        case .unreadable: return "この端末では開けない作品です"
        case .loading: return "読込中…"
        default: return nil
        }
    }

    /// C23/C26 replace the page with the text and a close button only.
    var pairedReaderShowsOnlyMessage: Bool {
        switch pairedReaderDisplay {
        case .unreadable, .loading: return true
        default: return false
        }
    }

    var pairedReaderShowsPage: Bool {
        switch pairedReaderDisplay {
        case .blackout, .unreadable, .loading: return false
        case .reconnecting, .page: return true
        }
    }

    /// The shelf row's line. Both shelves say reconnect (C9), a hidden
    /// shared book says why without its name or page count (C23), and the
    /// leader who closed the reader can return to the same book (C28/C29).
    var pairShelfNote: String? {
        guard pair.member != nil else { return nil }
        if pair.isReconnecting { return "ペア中: つなぎ直しています…" }
        if pair.role == .leader, pair.phase == .selecting {
            if let folder = sharedBookFolder,
               pairedBookGate(folder) != .hidden {
                return "ペア中: 次の作品を選ぶか、ここから戻る"
            }
            return "ペア中: 作品を選んでください"
        }
        if hasSharedBook, pair.phase == .reading || pair.phase == .loading ||
            pair.phase == .paused, let folder = sharedBookFolder {
            switch pairedBookGate(folder) {
            case .hidden:
                return "ペア中: この端末では開けない作品です"
            case .pending:
                return "ペア中: 読み込み中…"
            case .allow:
                if pairedPageMissing {
                    return "ペア中: この端末では開けない作品です"
                }
            }
        }
        switch pair.phase {
        case .reading:
            let p = pair.projection
            return p.map { "同期中: \($0.spreadIndex + 1)/\($0.spreadTotal)" }
                ?? "同期中"
        case .selecting:
            return pair.role == .leader ? "ペア中: 作品を選んでください"
                : "ペア中: 開始者が選択中"
        case .loading: return "ペア中: 読み込み中…"
        case .paused: return "ペア中: 相手が離席中"
        case .waiting: return "ペア中: 参加者待ち"
        case nil: return nil
        }
    }

    /// C18: with a pair in hand the sheet stays reachable while offline
    /// or reconnecting; starting a new pair still requires the server.
    var canOpenPairing: Bool {
        pair.member != nil || online.isOnline
    }

    /// C18: the sheet's item list as a value.
    var pairSheetItems: [String] {
        if pair.member != nil {
            var items: [String] = []
            if pair.role == .leader, pair.paired, pair.peer != nil {
                items.append("相手を切断")
            }
            if pair.paired { items.append("左右を入れ替える") }
            items.append("ペアを解除")
            return items
        }
        if online.isOnline {
            return ["コードを発行する", "自動で接続", "参加する", "QRコードで参加"]
        }
        return []
    }

    private func pairVisibilityBlocksSync(_ folder: String) -> Bool {
        if visibility.showAll { return false }
        if visibility.failOpen(isOnline: online.isOnline) { return false }
        // Only a confirmed hidden verdict vetoes synchronously; an
        // unknown verdict is fetched by the async gate first (C22).
        return visibility.guardPath(folder) == .hidden
    }

    private func pairVisibilityBlocked(_ folder: String) async -> Bool {
        if visibility.showAll { return false }
        if visibility.failOpen(isOnline: online.isOnline) { return false }
        switch visibility.guardPath(folder) {
        case .allow:
            return false
        case .hidden:
            return true
        case .pending:
            await visibility.refresh()
            if visibility.showAll || visibility.failOpen(isOnline: online.isOnline) {
                return false
            }
            return visibility.guardPath(folder) != .allow
        }
    }

    private var pairedBookNeedsVisibilityFetch: Bool {
        guard online.isOnline, !visibility.showAll, hasSharedBook,
              let folder = sharedBookFolder,
              pair.phase == .reading || pair.phase == .loading ||
              pair.phase == .paused else { return false }
        return pairedBookGate(folder) == .pending
    }

    private func updatePairedVisibilityWatch() {
        guard observed else { return }
        if pairedBookNeedsVisibilityFetch {
            guard pairedVisibilityWatchTask == nil else { return }
            pairedVisibilityWatchToken += 1
            let token = pairedVisibilityWatchToken
            Task { [weak self] in await self?.visibility.refresh() }
            pairedVisibilityWatchTask = Task { @MainActor [weak self] in
                guard let self else { return }
                while !Task.isCancelled {
                    try? await self.pairClock.sleep(seconds: 3)
                    guard !Task.isCancelled else { return }
                    guard self.pairedBookNeedsVisibilityFetch else { break }
                    await self.visibility.refresh()
                }
                if self.pairedVisibilityWatchToken == token {
                    self.pairedVisibilityWatchTask = nil
                }
            }
        } else {
            pairedVisibilityWatchTask?.cancel()
            pairedVisibilityWatchTask = nil
        }
    }

    /// RootView forwards scene changes here for both roles, on every
    /// screen (C6, C7, C8). `.inactive` is not a departure.
    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .background: pair.scenePhase(.background)
        case .active: pair.scenePhase(.active)
        case .inactive: break
        @unknown default: break
        }
    }

    func scenePhase(_ phase: ScenePhase) {
        scenePhaseChanged(phase)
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
        // Paired + leader, online: a work pick is a shared OPEN_WORK
        // intent, never a local solo open. While the server is out of
        // reach the leader reads alone instead (C14). The follower's tap
        // stays local — the pair survives its own browse (C27).
        if pair.role == .leader && pair.paired && online.isOnline {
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
        readerZoomSource = sourceID
        openReader = .solo(path: path, fromStart: fromStart)
        if let tappedAt { PerfMonitor.shared?.readerOpenBegan(at: tappedAt) }
    }

    /// The solo cover was dismissed (close button or system gesture).
    func closeSoloReader() {
        openReader = nil
    }

    /// The paired cover was dismissed by hand — remember its epoch+offset
    /// so a one-spread shift of the same book does not reopen it (C30),
    /// and the leader tells the server it is selecting another work (C28).
    /// A blacked-out follower has no close operation (C2).
    func suppressPairedReader() {
        if pair.isBlackedOut { return }
        guard let state = pair.lastState else {
            pairSuppressedEpoch = pairSuppressedEpoch ?? -1
            syncPairedReaderOpen()
            return
        }
        if pairSuppressedEpoch == state.workEpoch,
           pairSuppressedOffset == state.offset {
            return   // idempotent: view close + host binding both call this
        }
        pairSuppressedEpoch = state.workEpoch
        pairSuppressedOffset = state.offset
        if pair.role == .leader && pair.bound &&
            PairReaderGate.closeSignalsSelecting(pair.phase) {
            pair.setActivity("selecting")
        }
        syncPairedReaderOpen()
    }

    /// Close action for the paired cover; blocked while blacked out.
    func closePairedReader() {
        suppressPairedReader()
    }

    /// The 同期中 banner: -1 never equals a real workEpoch, so the host's
    /// gate sees a mismatch and presents the paired reader again. The
    /// leader sends `active` once and does not return to a book that is
    /// hidden here now (C29).
    func reenterPairedReader() {
        if pair.member != nil, pair.role == .leader, pair.phase == .selecting {
            if let folder = sharedBookFolder, pairVisibilityBlocksSync(folder) {
                return
            }
            pair.setActivity("active")
        }
        pairSuppressedEpoch = -1
        pairSuppressedOffset = nil
        syncPairedReaderOpen()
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
            self?.pairVisibilityBlocksSync(path) ?? true
        }
        pair.visibilityGate = { [weak self] path in
            await self?.pairVisibilityBlocked(path) ?? true
        }
        pair.bootstrapWork = { [weak self] in
            guard let self, let last = self.progress.lastRead else { return nil }
            if await self.pairVisibilityBlocked(last.path) { return nil }
            guard let ref = await self.resolveInitialPageRef(last.path) else {
                return nil
            }
            return (last.path, ref)
        }
        pair.currentWorkBlocked = { [weak self] in
            guard let self else { return true }
            switch self.pairedReaderDisplay {
            case .unreadable, .loading, .blackout: return true
            default: return false
            }
        }
        pair.onPendingPickExpired = { [weak self] in
            self?.showNotice("ペアをつなぎ直しています。つながってから選んでください",
                             isError: true)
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
        // Say goodbye to the old pair before the credentials disappear
        // (C17), then drop all old-scope state.
        pair.leave()
        auth.logout()
        pair.accountChanged()
        pairSuppressedEpoch = nil
        pairSuppressedOffset = nil
        missingPairedPage = nil
        syncPairedReaderOpen()
        browseScroll.clear()
        visibility.accountChanged()
        configureAPI()
        offline.scopeChanged()
        progress.scopeChanged()
        Task { await boot() }
    }

    /// Definitive session death — only a live Ready session drops to
    /// Login (mid-boot/onboarding states are untouched). `openReader` and
    /// `navPath` are kept: re-login returns `phase` to `.ready` and the
    /// still-set `openReader` re-presents the reader at its saved page.
    func sessionDidExpire() {
        guard phase == .ready else { return }
        // "Read from the start" applied to the open that just happened;
        // the re-presented reader resumes where the user actually got to
        // instead of reopening at page 0 and overwriting that position.
        if case .solo(let path, true) = openReader {
            openReader = .solo(path: path, fromStart: false)
        }
        // No LEAVE — the save stays so the same person signing in again
        // returns to their seat; another account's key never sees it (C16).
        pair.accountChanged()
        pairSuppressedEpoch = nil
        pairSuppressedOffset = nil
        missingPairedPage = nil
        syncPairedReaderOpen()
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
        configureAPI()
        // A different account signing in must not inherit the previous
        // owner's hidden roots, offline records or pair seat. The save for
        // this scope, if any (same person back after expiry), is resumed.
        visibility.signedIn(to: browseScope)
        offline.scopeChanged()
        progress.scopeChanged()
        pair.accountChanged()
        pairSuppressedEpoch = nil
        pairSuppressedOffset = nil
        missingPairedPage = nil
        syncPairedReaderOpen()
        phase = .ready
        pair.bootResume()
    }

    func logout() {
        // Leave the pair while the old scope's key/token are still here
        // (C17).
        pair.leave()
        auth.logout()
        pair.accountChanged()
        pairSuppressedEpoch = nil
        pairSuppressedOffset = nil
        missingPairedPage = nil
        syncPairedReaderOpen()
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
