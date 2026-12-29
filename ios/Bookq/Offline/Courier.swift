import BookqCore
import Combine
import Foundation
import UIKit

/// How long the system lets the app run after it left the screen.
@MainActor
protocol AwayTime: AnyObject {
    var left: TimeInterval { get }
    /// `ranOut`: the system takes it back before `end()`.
    func begin(_ ranOut: @escaping @MainActor () -> Void)
    func end()
}

final class BackgroundTime: AwayTime {
    private var task: UIBackgroundTaskIdentifier = .invalid

    var left: TimeInterval { UIApplication.shared.backgroundTimeRemaining }

    func begin(_ ranOut: @escaping @MainActor () -> Void) {
        end()
        task = UIApplication.shared.beginBackgroundTask(withName: "pages") { [weak self] in
            ranOut()
            self?.end()
        }
    }

    func end() {
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
    }
}

/// Sees to it that volumes the app has begun to fetch get here also after it
/// left the screen: the ones the user downloads and the ones `AutoKeeper`
/// keeps.
///
/// The app fetches on by itself while the system lets it, then hands the
/// pages that are missing to the system's transfers. Back on the screen it
/// calls those off and fetches on itself. The transfers end in whichever
/// process runs next; what is needed to put a page in its place is kept with
/// the scope's volumes (`Order`).
@MainActor
final class Courier {
    struct Dependencies {
        var api: () -> BookqAPI?
        var offline: OfflineStore
        var keeper: AutoKeeper
        var device: any DeviceState
        /// nil: nothing is handed over.
        var transfers: (any PageTransfers)?
        var time: any AwayTime
        var isReady: () -> Bool
        var isOnline: () -> Bool
        /// The work may be seen now, which is known.
        var isShown: (String) -> Bool
        /// Renews the sign-in, which lasts an hour.
        var refresh: () async -> Void
        /// Somebody has asked for that, and there is no answer yet.
        var isRefreshing: () -> Bool
        /// Something the app sends as it leaves, like the page being read,
        /// is still to be answered.
        var isSaving: () -> Bool = { false }
        /// Nothing goes out any more until the app is back (`ScreenGate`).
        var shut: () -> Void = {}
        var originalImages: () -> Bool
        var sleep: (TimeInterval) async -> Void = {
            try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000))
        }
    }

    /// With this much time left the app begins no other page, …
    static let handOverAt: TimeInterval = 10
    /// … with this much it no longer waits for the one under way, …
    private static let lastCall: TimeInterval = 5
    /// … and with this much for nothing at all before it hands over.
    private static let last: TimeInterval = 3
    /// With less time left it does not ask for a new sign-in: the server
    /// forgets the old one at once, so an answer that comes too late leaves
    /// nobody signed in.
    static let renewAt: TimeInterval = 15
    /// It waits for that answer until this much is left.
    private static let atTheEnd: TimeInterval = 1
    /// How often it looks whether what it waits for is over.
    private static let look: TimeInterval = 0.1

    /// Where a page belongs. It travels with the transfer.
    private struct Slip: Codable {
        var scope: String
        var leaf: String
        var name: String
    }

    /// What is under way when the app leaves, and what it handed over.
    struct Order: Codable {
        struct Download: Codable {
            var path: String
            var leaves: [String]
        }
        var scope: String
        /// The volumes with their pages, as far as they were listed.
        var volumes: [OfflineVolume] = []
        /// The user's downloads that ran when the app left, until they are
        /// over the gap or have been taken up again.
        var downloads: [Download] = []

        /// The first of `more` with the same leaf counts, and before those
        /// that are there.
        mutating func add(_ more: [OfflineVolume]) {
            var new: ServerPathSet = []
            let more = more.filter { new.insert($0.leaf) }
            volumes = more + volumes.filter { !new.contains($0.leaf) }
        }
    }

    private let deps: Dependencies
    private var offline: OfflineStore { deps.offline }

    private(set) var isAway = false
    /// The app has been on the screen. The system can start it for the
    /// transfers alone, and stops it again as soon as it has heard of them:
    /// what began then would be cut off.
    private var hasComeForward = false
    /// From here on the transfers fetch, and the app no longer.
    private var isHandingOver = false
    /// How often the transfers are being called off; until they are, the app
    /// fetches nothing they may have.
    private var recalls = 0
    /// The server did not take the sign-in the transfers carry.
    private var isRefused = false
    /// Changes when the app comes, goes or is signed out: what began before
    /// must not go on.
    private var turn = 0
    /// Renewals of the sign-in that were asked for here.
    private var renewals = 0
    /// How often requests of downloads are being taken back.
    private var takeBacks = 0
    /// How often each download was taken up since the app is back and the
    /// server in reach.
    private var resumes: ServerPathMap<Int> = [:]
    /// A server that is well but never gives what a download asks for is not
    /// asked forever.
    private static let mostResumes = 3
    private var recall: Task<Void, Never>?
    /// Downloads held back before their next page.
    private var parked: [CheckedContinuation<Void, Never>] = []
    /// The turn in which each download last sent a request.
    private var asked: ServerPathMap<Int> = [:]
    private var reply: (() -> Void)?
    private var onlineWatch: AnyCancellable?
    /// The server was given up since it was last in reach.
    private var wasOffline = false

    init(_ deps: Dependencies) {
        self.deps = deps
        deps.transfers?.receiver = self
        deps.keeper.hasTime = { [weak self] in
            self.map { $0.hasComeForward && $0.hasTime } ?? true
        }
        deps.offline.carrier = self
    }

    /// Goes on, and has the keeper look again, when the server is in reach.
    func follow(_ online: OnlineStatusStore) {
        onlineWatch = online.$state.removeDuplicates().sink { [weak self] state in
            guard let self else { return }
            if state == .offline { wasOffline = true }
            guard state == .online else { return }
            // One that never went as far as offline only hesitated.
            let isBack = wasOffline
            wasOffline = false
            // Told before the state is set.
            Task {
                // What failed since then failed because nobody answered.
                if isBack { self.resumes = [:] }
                self.deps.keeper.replan(atOnce: isBack)
                self.resumeDownloads()
            }
        }
    }

    private var hasTime: Bool {
        recalls == 0 && (!isAway || (!isHandingOver && deps.time.left > Self.handOverAt))
    }

    private var isOnScreen: Bool { hasComeForward && !isAway }

    private func release() {
        let waiting = parked
        parked = []
        for one in waiting { one.resume() }
    }

    // MARK: - Leaving

    /// The app is in the background. One that has not come forward has
    /// nothing to hand over, but may have asked for something.
    func leave() {
        guard !isAway else { return }
        isAway = true
        isHandingOver = false
        turn += 1
        let turn = turn, wasForward = hasComeForward
        if wasForward { note() }
        deps.time.begin { [weak self] in self?.goQuiet(turn) }
        if wasForward { renewSignIn() }
        Task {
            if wasForward {
                await recall?.value
                await wait(turn, until: Self.lastCall) { isFetching }
                if self.turn == turn { await handOver(turn) }
            }
            // The windows can hear a moment later that they are gone.
            await deps.sleep(Self.look)
            await wait(turn, until: Self.renewAt) { deps.isSaving() }
            goQuiet(turn)
            await wait(turn, until: Self.atTheEnd) { isRenewing }
            if self.turn == turn { deps.time.end() }
        }
    }

    /// The system may stop the app from here on, and wake it for a moment at
    /// any time: nothing begins before it is back.
    private func goQuiet(_ turn: Int) {
        guard self.turn == turn else { return }
        isHandingOver = true
        deps.shut()
    }

    /// Waits while `isOpen`, and until only `last` seconds are left.
    private func wait(_ turn: Int, until last: TimeInterval, while isOpen: () -> Bool) async {
        while self.turn == turn, isOpen(), deps.time.left > last { await deps.sleep(Self.look) }
    }

    /// Notes what is under way, before anything that takes time: the line can
    /// break and the system can stop the app at any moment from here on.
    private func note() {
        guard deps.isReady(), offline.isInScope else { return }
        let running = offline.running
        let volumes = running.flatMap(\.listed) + deps.keeper.unfinished().volumes
        guard !running.isEmpty || !volumes.isEmpty else { return }
        var now = order ?? Order(scope: offline.scope)
        now.downloads = running.map { .init(path: $0.path, leaves: $0.leaves) }
            + now.downloads.filter { owed in
                !running.contains { ServerPath.same($0.path, owed.path) }
            }
        now.add(volumes)
        order = now
    }

    /// Somebody still fetches in the app.
    private var isFetching: Bool {
        deps.keeper.isFetching || offline.downloading.count > parked.count
    }

    private func mayHandOver(_ turn: Int) -> Bool {
        self.turn == turn && !isRefused && deps.isReady() && offline.isInScope
    }

    /// What is noted and may go on, the user's first, and for how many pages
    /// of the rest there is room.
    private func load() -> (volumes: [OfflineVolume], pages: Int) {
        var noted: ServerPathMap<OfflineVolume> = [:]
        for volume in order?.volumes ?? [] { noted[volume.leaf] = volume }
        // One that only waits goes on by itself, so it must not be hidden.
        let mine = (order?.downloads ?? [])
            .filter { offline.downloading.contains($0.path) || deps.isShown($0.path) }
            .flatMap(\.leaves).compactMap { noted[$0]?.asDownload }
        let kept = deps.keeper.unfinished(begun: order?.volumes ?? [])
        var leaves: ServerPathSet = []
        return ((mine + kept.volumes).filter { leaves.insert($0.leaf) }, kept.pages)
    }

    /// An answer is out that must not be missed, whoever asked.
    var isRenewing: Bool { renewals > 0 || deps.isRefreshing() }

    /// Renews the sign-in for the transfers, as soon as the app has left: the
    /// answer must get here before the system stops the app. Without one, the
    /// sign-in at hand goes along: the transfers wait for the line, and it may
    /// still hold by then. When it does not, they end like any that are
    /// refused.
    private func renewSignIn() {
        guard deps.transfers != nil, mayHandOver(turn), deps.time.left >= Self.renewAt,
              !offline.downloading.isEmpty || !load().volumes.isEmpty else { return }
        renewals += 1
        Task {
            await deps.refresh()
            renewals -= 1
        }
    }

    private func handOver(_ turn: Int) async {
        guard let transfers = deps.transfers, mayHandOver(turn) else { return }
        isHandingOver = true
        // No page is fetched twice, and none fails when the app is stopped
        // with its request out. One that does not end, because it waits for
        // the sign-in itself, must not keep the rest from going.
        deps.keeper.takeBackRequest()
        takeBacks += 1
        Task {
            await offline.takeBackRequests()
            takeBacks -= 1
        }
        await wait(turn, until: Self.last) { takeBacks > 0 }
        guard mayHandOver(turn), !load().volumes.isEmpty else { return }
        await wait(turn, until: Self.last) { isRenewing }
        let free = await deps.device.freeSpace()
        guard mayHandOver(turn) else { return }

        let (volumes, pagesToKeep) = load()
        let root = offline.directory
        let saved = await Task.detached(priority: .userInitiated) {
            volumes.map { $0.saved(in: root) }
        }.value
        guard mayHandOver(turn) else { return }
        // A download records a volume when it is through with it.
        for (volume, pages) in zip(volumes, saved) {
            offline.putPages(of: volume, count: pages.count, bytes: pages.values.reduce(0, +))
        }
        var now = order ?? Order(scope: offline.scope)
        let owed = ServerPathSet(now.downloads.flatMap(\.leaves))
        now.volumes.removeAll { !owed.contains($0.leaf) }
        now.add(volumes)
        order = now
        offline.flushPendingWrites()

        var most = AutoKeepPolicy.transfers(free: free), mostKept = pagesToKeep
        for (volume, pages) in zip(volumes, saved) {
            for name in volume.names where !pages.contains(path: name) {
                if volume.isAutomatic {
                    guard deps.keeper.mayAsk(for: name, of: volume.leaf) else { continue }
                    guard mostKept > 0 else { break }
                    mostKept -= 1
                }
                guard most > 0, mayHandOver(turn),
                      let request = request(for: name, of: volume),
                      let note = try? JSONEncoder().encode(
                        Slip(scope: offline.scope, leaf: volume.leaf, name: name)) else { return }
                most -= 1
                transfers.start(request, note: String(decoding: note, as: UTF8.self))
                // The app may come back in between.
                await Task.yield()
            }
        }
    }

    /// Nobody asked for the automatic ones: they wait for a line that costs
    /// nothing.
    private func request(for name: String, of volume: OfflineVolume) -> URLRequest? {
        var request = try? deps.api()?.pageRequest(folder: volume.leaf, name: name,
                                                   original: deps.originalImages())
        request?.allowsExpensiveNetworkAccess = !volume.isAutomatic
        request?.allowsConstrainedNetworkAccess = !volume.isAutomatic
        return request
    }

    // MARK: - Coming back

    /// The app is on the screen, also for the first time: another process
    /// may have handed pages over.
    func comeForward() {
        guard isAway || !hasComeForward else {
            deps.keeper.replan(atOnce: true)
            return
        }
        hasComeForward = true
        isAway = false
        isHandingOver = false
        isRefused = false
        resumes = [:]
        turn += 1
        let turn = turn
        let recall = callOff()
        Task {
            await recall.value
            guard self.turn == turn else { return }
            deps.time.end()
            resumeDownloads()
            deps.keeper.replan(atOnce: true)
        }
    }

    /// Goes on with the downloads that the system cut short. They can start
    /// once the server is found, and once it is known that their work is not
    /// hidden: one that goes on by itself must not tell of it.
    func resumeDownloads() {
        guard isOnScreen, recalls == 0, deps.isReady(), deps.isOnline(), offline.isInScope
        else { return }
        for owed in order?.downloads ?? []
        where !offline.downloading.contains(owed.path) && deps.isShown(owed.path) {
            let leaves = owed.leaves.filter { !deps.keeper.isDeleted($0) }
            guard leaves.contains(where: { !offline.isFullyDownloaded(leaf: $0) }) else {
                settle(owed.path)
                continue
            }
            guard resumes[owed.path, default: 0] < Self.mostResumes else {
                giveUp(owed.path)
                continue
            }
            // It stays noted until the server has answered it: that the app
            // is online can be what it was before it left.
            offline.download(path: owed.path, leaves: leaves)
            if offline.downloading.contains(owed.path) { resumes[owed.path, default: 0] += 1 }
        }
    }

    /// The download is not taken up again.
    private func giveUp(_ path: String) {
        guard isOwed(path) else { return }
        settle(path)
        offline.tellFailure(of: path)
    }

    /// The download no longer needs to be taken up.
    private func settle(_ path: String) {
        guard isOwed(path) else { return }
        order?.downloads.removeAll { ServerPath.same($0.path, path) }
    }

    /// The account goes: nothing more is sent or taken in for it. To be
    /// called while its volumes are still the store's.
    func signedOut() {
        turn += 1
        deps.keeper.stop()
        order = nil
        _ = callOff()
        if isAway { deps.shut() }
        deps.time.end()
    }

    private func callOff() -> Task<Void, Never> {
        recalls += 1
        let task = Task { [previous = recall, transfers = deps.transfers] in
            await previous?.value
            await transfers?.cancelAll()
            recalls -= 1
            if recalls == 0 { release() }
        }
        recall = task
        return task
    }

    // MARK: - The order

    static let orderFile = "transfers.json"
    private var loadedOrder: (scope: String, order: Order?)?

    private var order: Order? {
        get {
            if let loadedOrder, loadedOrder.scope == offline.scope { return loadedOrder.order }
            let file = offline.directory.appendingPathComponent(Self.orderFile)
            let read = (try? Data(contentsOf: file))
                .flatMap { try? JSONDecoder().decode(Order.self, from: $0) }
            loadedOrder = (offline.scope, read)
            return read
        }
        set {
            loadedOrder = (offline.scope, newValue)
            let file = offline.directory.appendingPathComponent(Self.orderFile)
            guard let newValue, let data = try? JSONEncoder().encode(newValue) else {
                try? FileManager.default.removeItem(at: file)
                return
            }
            try? FileManager.default.createDirectory(at: offline.directory,
                                                     withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
    }
}

// MARK: - The user's downloads

extension Courier: OfflineStoreCarrier {
    func mayRequest(_ path: String) async {
        while !hasTime, !Task.isCancelled {
            await withCheckedContinuation { parked.append($0) }
        }
        asked[path] = turn
    }

    /// A download is over the gap when the server gave it something it asked
    /// for since the app is back. Until then it can fail for reasons of the
    /// time before: by a request from then, or over a line that has died.
    func requestAnswered(_ path: String) {
        if !isAway, asked[path] == turn { settle(path) }
    }

    func downloadListed(_ path: String, _ volumes: [OfflineVolume]) {
        if isOwed(path) { order?.add(volumes) }
    }

    func isOwed(_ path: String) -> Bool {
        order?.downloads.contains { ServerPath.same($0.path, path) } == true
    }

    func downloadStopped(_ path: String) { settle(path) }

    func downloadEnded(_ path: String, failure: (any Error)?) {
        if let failure {
            // It was taken up again, and the server is there and refuses. When
            // nobody answered, the app can be online still: it hears of that
            // on its own way.
            if isOnScreen, deps.isOnline(), resumes[path] != nil,
               !BookqAPI.saysUnreachable(failure) { giveUp(path) }
        } else {
            settle(path)
        }
        resumeDownloads()
    }

    /// The list the user deletes from knows only volumes with pages. What
    /// was still to come of the same work goes with them, or a page of it
    /// would bring the work back.
    func willDelete(path: String, leaves: [String]) {
        guard var left = order else { return }
        let gone = ServerPathSet(leaves + [path])
        let goes = { [keeper = deps.keeper] (leaf: String) in
            gone.contains(leaf) || ServerPath.same(keeper.workKey(for: leaf), path)
        }
        left.volumes.removeAll { !$0.isAutomatic && goes($0.leaf) }
        left.downloads = left.downloads.compactMap { download in
            var download = download
            download.leaves.removeAll(where: goes)
            return gone.contains(download.path) || download.leaves.isEmpty ? nil : download
        }
        order = left
    }
}

// MARK: - What arrives

extension Courier: PageTransfersReceiver {
    /// The system woke the app to tell it about the transfers, and wants to
    /// hear when it is done with them.
    func woken(_ reply: @escaping () -> Void) { self.reply = reply }

    func transfersEnded(_ ends: [PageTransferEnd]) {
        // On the screen they were called off already.
        if !isRefused, !isOnScreen, ends.contains(where: { $0.status == 401 }) {
            // The others carry the same sign-in.
            isRefused = true
            _ = callOff()
        }
        let order = offline.isInScope ? order : nil
        var volumes: ServerPathMap<OfflineVolume> = [:]
        for volume in order?.volumes ?? [] { volumes[volume.leaf] = volume }
        var pages: [(volume: OfflineVolume, name: String, file: URL)] = []
        for end in ends {
            guard let file = end.file else { continue }
            guard end.status == 200,
                  let slip = try? JSONDecoder().decode(Slip.self, from: Data(end.note.utf8)),
                  slip.scope == order?.scope, let volume = volumes[slip.leaf],
                  !deps.keeper.isDeleted(slip.leaf) else {
                try? FileManager.default.removeItem(at: file)
                continue
            }
            pages.append((volume, slip.name, file))
        }
        guard !pages.isEmpty else { return }
        offline.takeIn(pages)
        let kept = volumes.values.filter { $0.isAutomatic && offline.records[$0.leaf] != nil }
        deps.keeper.pagesArrived()
        // More of what had to go would only go again.
        let gone = ServerPathSet(kept.map(\.leaf).filter { offline.records[$0] == nil })
        if !gone.isEmpty { self.order?.volumes.removeAll { gone.contains($0.leaf) } }
    }

    func transfersDelivered() {
        guard let reply else { return }
        self.reply = nil
        offline.flushPendingWrites()
        guard isRenewing else { return reply() }
        // The app is stopped once it has replied.
        let turn = turn
        Task {
            await wait(turn, until: Self.atTheEnd) { isRenewing }
            reply()
        }
    }
}
