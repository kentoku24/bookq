import BookqCore
import SwiftUI

/// Lock-protected API scope counter readable from arbitrary network tasks.
/// Incrementing is atomic with invalidating the previous scope; the scoped
/// BookqAPI captures the generation and refuses later credential-bearing
/// network legs after replacement.
private final class APIScopeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var generation = 0

    @discardableResult
    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        generation += 1
        return generation
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return generation
    }
}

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
    @Published var openReader: BrowseRoute?

    func pushLevel(_ path: String) {
        navPath.append(.level(path))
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
        apiProvider: { [weak self] in self?.api })
    /// Global metadata search (search/facets.js equivalent).
    private(set) lazy var search = SearchModel(
        apiProvider: { [weak self] in self?.api },
        showAll: { [weak self] in self?.visibility.showAll ?? false })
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
    private(set) var library: LibraryStore?
    /// Recovery is normally edge-driven (offline/connecting → online), but a
    /// successful boot/login probe can prove reachability while the machine is
    /// already online — then no fresh edge exists. Scope numbering coalesces
    /// that direct probe-driven trigger with the edge for one API scope while
    /// still forcing a new pass after configureAPI replaces the library.
    private var recoveryScope = 0
    private var recoveryLaunchedScope: Int?
    private let apiScopeBox = APIScopeBox()

    /// Network-leg result of the background boot probe. Keeping this as a
    /// small Sendable value lets the `/version` request start off the main
    /// actor while all phase/state mutations remain MainActor-owned.
    enum BootProbeResult: Equatable, Sendable {
        case loaded
        case unauthorized
        case failed(String)
    }

    init() {
        // `devicectl process launch -e '{"BOOKQ_SERVER_URL": "..."}'` (or a
        // `-serverURL <url>` argv pair) injects a URL that only shadows the
        // stored value for that one session — the next cold start falls
        // back to the stale one. Writing it through @AppStorage makes the
        // injected URL persist.
        if let injected = Self.injectedServerURL(),
           injected != config.serverURLString {
            print("[bookq] serverURL injected → \(injected)")
            config.serverURLString = injected
        }
        auth.restore()
        // Definitive session death (refresh rejected 400/401) — Android
        // AppModel.sessionExpired parity: a live Ready session drops to
        // Login; AuthManager already ran logout().
        auth.onSessionExpired = { [weak self] in self?.sessionDidExpire() }
        if Self.measurementUtilitiesAllowed() {
            // `BOOKQ_TEST_TOKEN` env or `-testToken <jwt>` argv seeds a dummy
            // pair for simulator/dev runs against BOOKQ_TEST_MODE servers,
            // which accept any Bearer — only the JWT `sub` claim is decoded
            // client-side to build AuthUser. Seeded after restore() so it
            // wins over a stale Keychain pair. Debug-only: a release build
            // must never accept an injected credential; performance harnesses
            // explicitly opt into the same TEST_MODE-only path in Release.
            if let token = Self.injectedTestToken() {
                print("[bookq] test token injected")
                auth.testSeed(TokenPair(TokenPairResponse(
                    access_token: token, token_type: "Bearer",
                    expires_in: 3600,
                    refresh_token: Self.injectedTestRefreshToken() ?? "")))
            }
            // `-uitestReset` / `BOOKQ_UI_TEST_RESET` — UI tests set this so
            // every launch starts from clean persisted state. Local keys are
            // wiped here, before configureAPI() lazily initialises the
            // stores that read them; server-side positions are deleted in
            // boot() ahead of the first syncWithServer().
            if Self.uitestResetRequested() {
                Self.wipeUITestState()
                Self.wipeUITestOfflineDownloads()
                print("[bookq] uitest reset: local state wiped")
            }
        }
        if let token = PerfMonitor.shared.begin(
            "bookq.ux.initialGrid", animation: true) {
            PerfMonitor.shared.deferEnd(token, key: "initialGrid")
        }
        if config.baseURL != nil {
            configureAPI()
            // Offline-first means the library phase is not gated on even
            // the first hop to the main actor's boot task.
            phase = .ready
            scheduleBoot()
        }
        // spec §6 gate: a download may only START while online — deletion
        // stays a local operation in every state.
        offline.onlineProvider = { [weak self] in self?.online.isOnline ?? false }
        online.onStateChange = { [weak self] state in
            self?.handleOnlineStateChange(state)
        }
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

    /// TEST_MODE utilities are compile-included in every configuration but
    /// execute only in Debug or in an explicitly launched perf session.
    static func measurementUtilitiesAllowed() -> Bool {
        #if DEBUG
        return true
        #else
        // Release perf runs must explicitly opt into TEST_MODE utilities in
        // addition to starting a perf session; -perfSession alone must not
        // make a distributed Release build accept -testToken/-uitestReset.
        return PerfRuntime.sessionID != nil
            && ProcessInfo.processInfo.arguments.contains("-perfTestUtilities")
        #endif
    }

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
    /// snapshots, and layout prefs. `serverURL` is kept: it is
    /// re-injected via `-serverURL` on every test launch anyway.
    static func wipeUITestState(in defaults: UserDefaults = .standard,
                                applicationSupport: URL? = nil) {
        for key in defaults.dictionaryRepresentation().keys {
            if key.hasPrefix("bookq_progress_v1") || key.hasPrefix("bookq_progress_v2")
                || key.hasPrefix("bookq.pairSync")
                || key == "originalImages" || key == "browseLayout" {
                defaults.removeObject(forKey: key)
            }
        }
        let support = applicationSupport ?? FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask)[0]
        for item in (try? FileManager.default.contentsOfDirectory(
            at: support, includingPropertiesForKeys: nil)) ?? []
        where item.lastPathComponent.hasPrefix("tree-") && item.pathExtension == "json" {
            try? FileManager.default.removeItem(at: item)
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

    /// (Re)build the API client after a server URL change or login.
    func configureAPI() {
        let apiScope = apiScopeBox.increment()
        recoveryScope = apiScope
        guard let base = config.baseURL else {
            api = nil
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
                               await self?.auth.refreshAccessToken()
                           },
                           reporter: ConnectivityReporter(
                               success: { [weak self] in
                                   Task { @MainActor in self?.online.reportSuccess() }
                               },
                               unreachable: { [weak self] in
                                   Task { @MainActor in self?.online.reportFail() }
                               }),
                           credentialScopeValidator: { [box = apiScopeBox] in
                               box.value == apiScope
                           })
        self.api = api
        self.library = LibraryStore(api: api)
        self.library?.visibility = visibility
        self.library?.offline = offline
        self.library?.online = online
        RemoteImageLoader.shared.configure(
            scope: Self.mediaScope(baseURL: base, email: auth.user?.email),
            api: api,
            offlineResolver: { [weak offline] in
                offline?.mediaFileURL(remoteURL: $0)
            })
        progress.attach(ProgressSync(api: api))
        configurePair()
    }


    /// Stable media-cache scope: scheme/host/port plus account identity.
    /// Access-token rotation must not reset warm media; a server/account
    /// change must never share it.
    static func mediaScope(baseURL: URL, email: String?) -> String {
        let scheme = baseURL.scheme ?? "unknown"
        let host = baseURL.host ?? baseURL.absoluteString
        let port = baseURL.port.map(String.init) ?? "default"
        return "\(scheme)|\(host)|\(port)|\(email ?? "anon")"
    }

    /// PairStore providers — injected per API rebuild so a server switch
    /// can never resolve pages or veto picks against the wrong backend.
    private func configurePair() {
        pair.openWorkResolver = { [weak self] folder in
            await self?.resolveInitialPageRef(folder)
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
    /// Index = saved resume page clamped into range (web _pickRef).
    func resolveInitialPageRef(_ folder: String) async -> PairPageRef? {
        await Self.initialPageRef(
            folder: folder, tree: library?.tree ?? [],
            images: { try? await self.api?.images(folder: folder) },
            savedPage: progress.entry(for: folder)?.page)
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

    private func handleOnlineStateChange(_ state: OnlineStatusStore.State) {
        if state == .online {
            // A login response can prove reachability while the login screen
            // is still presented. That edge belongs to the old API scope;
            // didLogin() primes recovery after the replacement library exists.
            if phase == .ready { onlineRecovered() }
        } else {
            // A later recovery edge in the same API scope is a fresh episode
            // and must be allowed to reconcile again.
            if recoveryLaunchedScope == recoveryScope {
                recoveryLaunchedScope = nil
            }
            library?.stopPolling()
        }
    }

    /// Online recovery is model-owned, not view-owned: a boot/foreground
    /// probe can prove reachability before LibraryView exists, and the tree
    /// load must overlap that first render instead of waiting for it. Repeat
    /// triggers for the same online episode/API scope share one pass; direct
    /// boot/login triggers therefore do not duplicate the edge-driven pass.
    private func onlineRecovered() {
        guard recoveryLaunchedScope != recoveryScope else { return }
        recoveryLaunchedScope = recoveryScope
        let library = self.library
        let visibility = self.visibility
        let search = self.search
        let progress = self.progress
        Task {
            // These reconciliations read independent server resources. Keep
            // their network legs concurrent; only the order-dependent fill
            // poll waits for the tree pass to finish.
            let treeTask = Task { await library?.load() }
            let visibilityTask = Task { await visibility.refresh() }
            let facetsTask = Task { await search.loadFacets() }
            let progressTask = Task { await progress.syncWithServer() }
            await treeTask.value
            library?.startPolling()
            await visibilityTask.value
            await facetsTask.value
            if search.active { await search.search() }
            await progressTask.value
        }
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
        await performBoot(api: api, probe: Self.startBootProbe(api: api))
    }

    /// Start the cold boot's version probe immediately, without waiting for
    /// the main actor's first layout pass. The network leg is actor-free;
    /// `performBoot` below remains the sole state-mutation boundary.
    private func scheduleBoot() {
        guard let api else { phase = .onboarding; return }
        let probe = Self.startBootProbe(api: api)
        Task { await performBoot(api: api, probe: probe) }
    }

    /// Run only the `/api/v1/version` network leg off-actor. Its 2xx still
    /// flows through `BookqAPI`'s connectivity reporter, so a fast boot
    /// probe can prove reachability before the health cycle finishes.
    nonisolated static func probeBootVersion(api: BookqAPI) async -> BootProbeResult {
        do {
            _ = try await withTimeout(seconds: 15) { try await api.version() }
            return .loaded
        } catch APIError.unauthorized {
            return .unauthorized
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Detached probe task used at process launch: URLSession setup and the
    /// first TCP/TLS handshake overlap SpringBoard/SwiftUI startup instead
    /// of queuing behind them.
    nonisolated static func startBootProbe(api: BookqAPI) -> Task<BootProbeResult, Never> {
        Task.detached(priority: .userInitiated) {
            await probeBootVersion(api: api)
        }
    }

    /// Await a boot probe while recording exactly that wait. Post-probe
    /// account/download reconciliation is deliberately outside the span.
    private func awaitBootProbe(
        _ probe: Task<BootProbeResult, Never>, token: String?
    ) async -> BootProbeResult {
        var outcome = "error"
        defer { PerfMonitor.shared.end(token, meta: ["outcome": outcome]) }
        let result = await probe.value
        switch result {
        case .loaded: outcome = "loaded"
        case .unauthorized: outcome = "unauthorized"
        case .failed: outcome = "error"
        }
        return result
    }

    /// MainActor boundary for boot-probe state mutations. The API instance
    /// is identity-checked so a server switch cannot let an older probe
    /// reconcile downloads/progress into the replacement scope.
    private func performBoot(
        api: BookqAPI, probe: Task<BootProbeResult, Never>
    ) async {
        guard self.api === api else { return }
        bootError = nil
        phase = .ready
        print("[bookq] boot: ready (offline-first), probing \(api.baseURL)")
        let perfToken = PerfMonitor.shared.begin("bookq.ux.bootProbe")
        switch await awaitBootProbe(probe, token: perfToken) {
        case .loaded:
            // Account switch — the previous user's per-account state
            // (visibility, offline records) must not bleed through. The
            // store itself knows the previous owner (auth.user is nil
            // until now): a same-account reboot must keep its cached
            // snapshot.
            visibility.accountChanged(knownOwner: auth.user?.email)
            offline.scopeChanged()
            progress.scopeChanged()
            if Self.measurementUtilitiesAllowed(), Self.uitestResetRequested() {
                // Positions live server-side too — wipe before the sync
                // below repopulates local entries from remote.
                try? await api.deleteReadingPosition()
            }
            // `/version` itself proved reachability even when its reporter
            // callback has not reached the MainActor yet (or no transition
            // exists because the machine was already online). The scope
            // coalescer makes this a no-op when the edge already started the
            // same pass, while a server switch/login still gets recovery.
            onlineRecovered()
            Task { await progress.syncWithServer() }
            pair.bootResume()
            print("[bookq] boot: probe ok")
        case .unauthorized:
            phase = .login
            print("[bookq] boot: unauthorized → login")
        case .failed(let message):
            bootError = message
            print("[bookq] boot: probe failed → stays ready (offline): \(message)")
        }
    }

    /// Timeout marker for the boot probe.
    private struct BootTimeout: Error {}

    /// Race `work` against a deadline; the loser is cancelled.
    nonisolated private static func withTimeout<T: Sendable>(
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
        auth.logout()
        visibility.accountChanged()
        configureAPI()
        offline.scopeChanged()
        progress.scopeChanged()
        scheduleBoot()
    }

    /// Definitive session death — only a live Ready session drops to
    /// Login (mid-boot/onboarding states are untouched). `openReader` and
    /// `navPath` are kept: re-login returns `phase` to `.ready` and the
    /// still-set `openReader` re-presents the reader at its saved page.
    func sessionDidExpire() {
        guard phase == .ready else { return }
        phase = .login
    }

    /// Foreground session keepalive — proactively exercises the refresh
    /// token so a server restart that wiped the in-memory refresh store
    /// surfaces at resume (sessionExpired → .login) instead of as dead
    /// pages mid-read. Reactive 401s cover the same path during use;
    /// transient refresh failures are ignored (nil → nothing happens).
    func foregrounded() {
        guard phase == .ready else { return }
        Task { _ = await auth.refreshAccessToken() }
    }

    func didLogin() {
        configureAPI()
        // A different account signing in must not inherit the previous
        // owner's hidden roots or offline records.
        visibility.accountChanged(knownOwner: auth.user?.email)
        offline.scopeChanged()
        progress.scopeChanged()
        phase = .ready
        // Login itself is a successful network exchange and often arrives
        // while OnlineStatusStore is still `.online` from before the login
        // sheet. No fresh edge will fire for the rebuilt library, so prime
        // the same model-owned recovery pass here.
        onlineRecovered()
    }

    func logout() {
        auth.logout()
        phase = .login
    }
}
