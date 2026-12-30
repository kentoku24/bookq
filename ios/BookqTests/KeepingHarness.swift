import BookqCore
import UIKit
import XCTest
@testable import Bookq

/// A device whose line, battery and space the test sets.
final class StubDevice: DeviceState {
    var isExpensive = false
    var isConstrained = false
    var isLowPower = false
    var free: Int64 = 10_000_000_000
    var changed: () -> Void = {}
    func freeSpace() async -> Int64 { free }

    func setExpensive(_ on: Bool) {
        isExpensive = on
        changed()
    }

    func setLowPower(_ on: Bool) {
        isLowPower = on
        changed()
    }
}

/// The system's transfers: they do nothing until the test ends them.
final class StubTransfers: PageTransfers {
    struct Transfer {
        let request: URLRequest
        let note: String
        var isCancelled = false
        var isOver = false
        var page: String { request.url!.path.replacingOccurrences(of: "/view/", with: "") }
    }

    weak var receiver: (any PageTransfersReceiver)?
    private(set) var all: [Transfer] = []
    /// Called after a transfer was asked for, with how many there are now.
    var onStart: ((Int) -> Void)?
    /// Awaited before the transfers are called off.
    var calledOff: AsyncGate?

    var cancelled: Int { all.filter(\.isCancelled).count }
    /// The pages asked for, "leaf/name", in order.
    var pages: [String] { all.map(\.page) }
    /// Those the system still sees to, by their number.
    var active: [(number: Int, page: String)] {
        all.indices.filter { !all[$0].isOver && !all[$0].isCancelled }.map { ($0, all[$0].page) }
    }

    func start(_ request: URLRequest, note: String) {
        all.append(Transfer(request: request, note: note))
        onStart?(all.count)
    }

    func cancelAll() async {
        // The system takes a while as well.
        await Task.yield()
        await calledOff?.wait()
        for i in all.indices where !all[i].isOver { all[i].isCancelled = true }
    }

    /// The transfer got this answer.
    func end(_ i: Int, status: Int, bytes: Int = 10) throws {
        let i = try XCTUnwrap(all.indices.contains(i) ? i : nil, "no transfer \(i) was asked for")
        all[i].isOver = true
        try Self.end(all[i].note, status: status, bytes: bytes, for: receiver)
    }

    /// Tells `receiver` about a transfer some process asked for.
    static func end(_ note: String, status: Int, bytes: Int = 10,
                    for receiver: (any PageTransfersReceiver)?) throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(count: bytes).write(to: file)
        receiver?.transfersEnded([PageTransferEnd(note: note, status: status, file: file)])
    }
}

/// The time the app has left after it went away.
final class StubTime: AwayTime {
    var left: TimeInterval = 28
    private(set) var isRunning = false
    private var ranOut: () -> Void = {}
    func begin(_ ranOut: @escaping @MainActor () -> Void) {
        isRunning = true
        self.ranOut = ranOut
    }
    func end() { isRunning = false }

    /// The system takes back what is left of it.
    func runOut() {
        ranOut()
        end()
    }
}

/// The stores of one account on a device of its own, wired as `AppModel`
/// does it, against a stubbed server whose pages have ten bytes each.
@MainActor
final class KeepingHarness {
    nonisolated static let limit: Int64 = 4_000_000_000

    /// What the closures the stores hold on to read.
    @MainActor private final class State {
        var scope = ""
        var api: BookqAPI?
        var isReady = true
        var limit = KeepingHarness.limit
        var refresh: () async -> Void = {}
        var outageNews: AsyncGate?
        var asked = 0
        var refreshing = 0
        var isSaving = false
        var shuts: [Bool] = []

        func renew() async {
            asked += 1
            // It is a moment until the request is out.
            try? await Task.sleep(nanoseconds: 2_000_000)
            refreshing += 1
            await refresh()
            refreshing -= 1
        }
    }
    private let state = State()
    /// What the readers opened here keep their settings in.
    private var suites: [String] = []

    let folder: URL
    let host: String
    let api: BookqAPI
    let device = StubDevice()
    let transfers: StubTransfers
    let time = StubTime()
    let clock = ManualClock()
    let online: OnlineStatusStore
    let pipeline: ImagePipeline
    let progress: ReadingProgressStore
    let visibility: VisibilityStore
    let facts: BookFactsStore
    let previews: PreviewStore
    let offline: OfflineStore
    let library: LibraryStore
    let keeper: AutoKeeper
    let courier: Courier

    var scope: String { state.scope }
    var isReady: Bool {
        get { state.isReady }
        set { state.isReady = newValue }
    }
    /// How often a new sign-in was asked for.
    var renewals: Int { state.asked }
    /// Renews the sign-in: before pages are handed over, and for a request
    /// that is answered with 401, which fails all the same.
    var refresh: () async -> Void {
        get { state.refresh }
        set { state.refresh = newValue }
    }
    /// Awaited before the app hears that a request was not answered.
    var outageNews: AsyncGate? {
        get { state.outageNews }
        set { state.outageNews = newValue }
    }
    /// What the app sent as it left is still out.
    var isSaving: Bool {
        get { state.isSaving }
        set { state.isSaving = newValue }
    }
    /// How often the app went quiet, and whether it still had time then.
    var shuts: [Bool] { state.shuts }
    /// Set like in the settings: what is too much goes at once.
    var limit: Int64 {
        get { state.limit }
        set {
            state.limit = newValue
            keeper.replan(atOnce: true)
        }
    }

    /// `volumes`: paths and page counts, in the order of the tree. `like`:
    /// the same device and account in another process. `isOnScreen`: false
    /// until `courier.comeForward()`. `transfers`: those the system already
    /// has. `isServed`: false when the test answers the requests itself.
    init(_ volumes: [(path: String, pages: Int)], like other: KeepingHarness? = nil,
         isOnScreen: Bool = true, transfers: StubTransfers = StubTransfers(),
         isServed: Bool = true) {
        self.transfers = transfers
        folder = other?.folder ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("keeping-\(UUID().uuidString)", isDirectory: true)
        host = other?.host ?? "keeping-\(UUID().uuidString.prefix(8).lowercased()).test"
        state.scope = "\(host)|me"
        let state = state, folder = folder
        let online = OnlineStatusStore(apiProvider: { state.api }, backoffs: [0.002, 0.002])
        self.online = online
        let api = BookqAPI(
            baseURL: URL(string: "http://\(host)")!, session: StubURLProtocol.session(),
            tokenProvider: { nil },
            tokenRefresher: { @MainActor in
                await state.renew()
                return nil
            },
            reporter: ConnectivityReporter(
                success: { Task { @MainActor in online.reportSuccess() } },
                unreachable: {
                    Task { @MainActor in
                        await state.outageNews?.wait()
                        online.reportFail()
                    }
                }))
        self.api = api
        state.api = api
        let scope = { state.scope }
        pipeline = ImagePipeline(diskRoot: folder.appendingPathComponent("images"),
                                 memoryLimitBytes: 1 << 20, aspectRatioFile: nil)
        pipeline.configure(.init(scope: state.scope, fetch: { _, _ in throw URLError(.timedOut) }))
        progress = ReadingProgressStore(scopeProvider: scope)
        visibility = VisibilityStore(apiProvider: { nil }, scopeProvider: scope,
                                     cacheDir: folder.appendingPathComponent("visibility"))
        facts = BookFactsStore(apiProvider: { api }, scopeProvider: scope,
                               root: folder.appendingPathComponent("facts"))
        previews = PreviewStore(apiProvider: { api }, scopeProvider: scope, facts: facts,
                                pipeline: pipeline)
        offline = OfflineStore(apiProvider: { api }, scopeProvider: scope,
                               root: folder.appendingPathComponent("offline"))
        library = LibraryStore(api: api)
        library.visibility = visibility
        library.offline = offline
        library.online = online
        online.reportSuccess()

        let library = library, visibility = visibility, device = device, clock = clock
        let time = time
        keeper = AutoKeeper(.init(
            api: { api }, library: { library }, offline: offline, progress: progress,
            visibility: visibility, facts: facts, previews: previews, device: device,
            isReady: { state.isReady }, isOnline: { online.isOnline },
            limit: { state.limit }, originalImages: { false },
            sleep: { try await clock.sleep($0) }))
        courier = Courier(.init(
            api: { api }, offline: offline, keeper: keeper, device: device,
            transfers: transfers, time: time, isReady: { state.isReady },
            isOnline: { online.isOnline }, isShown: { visibility.guardPath($0) == .allow },
            refresh: { await state.renew() }, isRefreshing: { state.refreshing > 0 },
            isSaving: { state.isSaving }, shut: { state.shuts.append(time.isRunning) },
            originalImages: { false },
            sleep: { _ in try? await Task.sleep(nanoseconds: 1_000_000) }))
        courier.follow(online)
        previews.follow(offline)
        offline.watcher = keeper
        offline.onlineProvider = { online.isOnline }
        library.onTreeChanged = { [weak keeper] in keeper?.treeChanged() }
        visibility.onJudged = { [weak keeper] in keeper?.judged() }

        if isServed { Self.serve(volumes) }
        if isOnScreen { courier.comeForward() }
    }

    func end() {
        close()
        StubURLProtocol.reset()
    }

    /// `end()` while others go on. Nothing of it may ask the next test's
    /// server for anything.
    func close() {
        for path in offline.downloading { offline.stop(path: path) }
        courier.signedOut()
        keeper.stop()
        state.isReady = false
        state.api = nil
        pipeline.reset()
        LibraryStore.removeSnapshot(host: host)
        try? FileManager.default.removeItem(at: folder)
        UserDefaults.standard.removeObject(forKey: ReadingProgressStore.storageKey(scope: scope))
        for suite in suites { UserDefaults().removePersistentDomain(forName: suite) }
    }

    // MARK: - The server

    /// `hold`: awaited before a page is answered, with its "leaf/name".
    /// `isHealthy`: what a probe hears. `isReachable`: false when nothing
    /// is.
    static func serve(_ volumes: [(path: String, pages: Int)], isHealthy: Bool = true,
                      isReachable: Bool = true,
                      status: @escaping @Sendable (String) -> Int = { _ in 200 },
                      hold: (@Sendable (String) async -> Void)? = nil,
                      holdListing: (@Sendable () async -> Void)? = nil) {
        let answer = answers(volumes, isHealthy: isHealthy, status: status)
        StubURLProtocol.asyncHandler = { request in
            guard isReachable else { return .init(status: 503, body: Data()) }
            let path = request.url!.path
            if let hold, path.hasPrefix("/view/") { await hold(String(path.dropFirst("/view/".count))) }
            if let holdListing, path == "/api/v1/images" { await holdListing() }
            return answer(request)
        }
    }

    /// What a server with these volumes says.
    static func answers(_ volumes: [(path: String, pages: Int)], isHealthy: Bool = true,
                        status: @escaping @Sendable (String) -> Int = { _ in 200 })
        -> @Sendable (URLRequest) -> StubURLProtocol.Response {
        let nodes = nodes(volumes)
        let tree = StubURLProtocol.json(["kind": "tree", "generation": 1, "nodes": nodes])
        var listings: [String: StubURLProtocol.Response] = [:]
        for volume in volumes {
            listings[volume.path] = StubURLProtocol.json(
                ["folder": volume.path, "images": names(volume.pages)])
        }
        let answers = listings
        return { @Sendable (request: URLRequest) -> StubURLProtocol.Response in
            let url = request.url!
            switch url.path {
            case "/api/v1/tree": return tree
            case "/api/v1/health": return .init(status: isHealthy ? 200 : 503, body: Data("{}".utf8))
            case "/api/v1/images":
                let leaf = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                    .first { $0.name == "folder" }?.value ?? ""
                return answers[leaf] ?? .init(status: 404, body: Data())
            case let path where path.hasPrefix("/view/"):
                return .init(status: status(String(path.dropFirst("/view/".count))),
                             body: Data(count: 10))
            default: return .init(status: 404, body: Data())
            }
        }
    }

    static func names(_ pages: Int) -> [String] {
        (0..<pages).map { "p\($0).jpg" }
    }

    /// Two levels at most: "work/volume" or "volume".
    static func nodes(_ volumes: [(path: String, pages: Int)]) -> [[String: Any]] {
        func leaf(_ name: String, _ pages: Int) -> [String: Any] {
            ["name": name, "type": "folder",
             "children": names(pages).map { ["name": $0, "type": "image"] }]
        }
        var works: [String] = []
        for volume in volumes {
            let work = ServerPath.components(volume.path)[0]
            if !works.contains(work) { works.append(work) }
        }
        return works.map { work in
            let own = volumes.filter { ServerPath.isSameOrDescendant($0.path, of: work) }
            if let alone = own.first(where: { $0.path == work }) { return leaf(work, alone.pages) }
            return ["name": work, "type": "folder",
                    "children": own.map { leaf(ServerPath.components($0.path)[1], $0.pages) }]
        }
    }

    /// How often this page was asked for; of all pages of the volume when no
    /// name is given, and of all volumes when `leaf` is empty.
    static func hits(_ leaf: String, _ name: String = "") -> Int {
        let prefix = leaf.isEmpty ? "/view/" : "/view/\(leaf)/\(name)"
        return StubURLProtocol.requests.filter { $0.request.url!.path.hasPrefix(prefix) }.count
    }

    func hits(_ leaf: String, _ name: String = "") -> Int { Self.hits(leaf, name) }

    // MARK: - The device

    /// `leaf` was read up to `page`, the newest first when asked for in turn.
    func read(_ leaf: String, page: Int = 0, of pages: Int, at ts: Int) {
        progress.mergeRemote(path: leaf, page: page, total: pages, ts: ts)
    }

    /// Nothing is hidden, as far as the server said.
    func showEverything() { visibility.testApply(owner: "o", revision: 1, roots: []) }

    /// Puts the first `saved` pages of a volume on the device.
    func save(_ leaf: String, _ saved: Int, of pages: Int, bytes: Int = 10,
              automatic: Bool, readAt: Int64 = 1) throws {
        let names = Self.names(pages)
        try FileManager.default.createDirectory(at: offline.dirURL(for: leaf),
                                                withIntermediateDirectories: true)
        for name in names.prefix(saved) {
            try Data(count: bytes).write(to: offline.fileURL(folder: leaf, name: name))
        }
        offline.testPut(.init(folder: leaf, pageCount: pages, cachedCount: saved,
                              bytes: Int64(bytes * saved), thumb: names.first, names: names,
                              addedAt: 1, lastReadAt: readAt, automatic: automatic ? true : nil))
    }

    /// Makes the device know that these leaves are chapters of `book`, whose
    /// previews take `bytes`.
    func keepPreviews(_ bytes: Int, of book: String, leaves: [String]) throws {
        let disk = ImageDiskCache(root: pipeline.diskRoot, scope: scope)
        let file = disk.fileURL(for: api.bookPreviewsURL(path: book))
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(count: bytes).write(to: file)
        let files = ScopedFiles(root: folder.appendingPathComponent("facts"))
        let known = files.read([[String]].self, from: "leaves.json", scope: scope) ?? []
        files.write(known + leaves.map { [$0, book] }, to: "leaves.json", scope: scope)
    }

    /// The pages of `leaf` that are on the device.
    func files(_ leaf: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(
            atPath: offline.dirURL(for: leaf).path)) ?? []).sorted()
    }

    /// Every page of the volume is here, and its record says so.
    func isWhole(_ leaf: String) -> Bool {
        offline.isFullyDownloaded(leaf: leaf)
            && files(leaf).count == offline.records[leaf]?.pageCount
    }

    /// Opens the volume in a reader that saves every page at once.
    func open(_ leaf: String) async -> ReaderSession {
        let suite = "keeping-\(UUID().uuidString)"
        suites.append(suite)
        let library = library
        let session = ReaderSession(
            path: leaf,
            deps: .init(api: api, tree: library.tree, progress: progress, offline: offline,
                        originalImages: false, external: nil, pipeline: pipeline,
                        readingOrder: { library.readingOrder(for: $0) }, sleep: { _ in }),
            prefs: ReaderPreferences(defaults: UserDefaults(suiteName: suite)!))
        await session.load(viewport: CGSize(width: 390, height: 844))
        XCTAssertEqual(session.loadState, .ready)
        return session
    }

    func openAndClose(_ leaf: String) async { await open(leaf).close() }
}
