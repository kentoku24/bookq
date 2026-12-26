import BookqCore
import Combine
import Foundation
import UIKit

/// How long the system lets the app run after it left the screen.
@MainActor
protocol AwayTime: AnyObject {
    var left: TimeInterval { get }
    func begin()
    func end()
}

final class BackgroundTime: AwayTime {
    private var task: UIBackgroundTaskIdentifier = .invalid

    var left: TimeInterval { UIApplication.shared.backgroundTimeRemaining }

    func begin() {
        end()
        task = UIApplication.shared.beginBackgroundTask(withName: "pages") { [weak self] in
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
        var originalImages: () -> Bool
    }

    /// With this much time left the app begins no other page …
    static let handOverAt: TimeInterval = 10
    /// … and with this much it no longer waits for the one under way.
    private static let lastCall: TimeInterval = 5

    /// Where a page belongs. It travels with the transfer.
    private struct Slip: Codable {
        var scope: String
        var leaf: String
        var name: String
    }

    /// What was handed over.
    struct Order: Codable {
        struct Download: Codable {
            var path: String
            var leaves: [String]
        }
        var scope: String
        var volumes: [OfflineVolume]
        /// The user's downloads that ran when the app left, until they are
        /// over the gap or have been taken up again.
        var downloads: [Download]
    }

    private let deps: Dependencies
    private var offline: OfflineStore { deps.offline }

    private var isAway = false
    /// The app has been on the screen. The system can start it for the
    /// transfers alone, and stops it again as soon as it has heard of them:
    /// what began then would be cut off.
    private var hasComeForward = false
    /// The transfers are being called off; until then the app fetches
    /// nothing they may have.
    private var isTakingOver = false
    /// The server did not take the sign-in the transfers carry.
    private var isRefused = false
    /// Changes when the app comes, goes or is signed out: what began before
    /// must not go on.
    private var turn = 0
    private var recall: Task<Void, Never>?
    /// Downloads held back before their next page.
    private var parked: [CheckedContinuation<Void, Never>] = []
    /// The turn in which a download that is owed last sent a request.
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
                self.deps.keeper.replan(atOnce: isBack)
                self.resumeDownloads()
            }
        }
    }

    private var hasTime: Bool {
        !isTakingOver && (!isAway || deps.time.left > Self.handOverAt)
    }

    private func release() {
        let waiting = parked
        parked = []
        for one in waiting { one.resume() }
    }

    // MARK: - Leaving

    /// The app is in the background.
    func leave() {
        guard hasComeForward, !isAway else { return }
        isAway = true
        isTakingOver = false
        turn += 1
        let turn = turn
        deps.time.begin()
        release()
        Task {
            while self.turn == turn, isFetching, deps.time.left > Self.lastCall {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            if self.turn == turn { await handOver(turn) }
            if self.turn == turn { deps.time.end() }
        }
    }

    /// Somebody still fetches in the app.
    private var isFetching: Bool {
        deps.keeper.isFetching || offline.downloading.count > parked.count
    }

    private func mayHandOver(_ turn: Int) -> Bool {
        self.turn == turn && !isRefused && deps.isReady() && offline.isInScope
    }

    private func handOver(_ turn: Int) async {
        guard let transfers = deps.transfers else { return }
        await recall?.value
        guard mayHandOver(turn),
              offline.running.contains(where: { !$0.listed.isEmpty })
                || !deps.keeper.unfinished().volumes.isEmpty else { return }
        await deps.refresh()
        let free = await deps.device.freeSpace()
        guard mayHandOver(turn) else { return }

        // The user's first.
        let running = offline.running, kept = deps.keeper.unfinished()
        var listed: ServerPathSet = []
        let volumes = (running.flatMap(\.listed) + kept.volumes).filter { listed.insert($0.leaf) }
        let root = offline.directory
        let saved = await Task.detached(priority: .userInitiated) {
            volumes.map { $0.saved(in: root) }
        }.value
        guard mayHandOver(turn) else { return }
        // A download records a volume when it is through with it.
        for (volume, pages) in zip(volumes, saved) {
            offline.putPages(of: volume, count: pages.count, bytes: pages.values.reduce(0, +))
        }
        let waiting = (order?.downloads ?? []).filter { owed in
            !running.contains { ServerPath.same($0.path, owed.path) }
        }
        order = Order(scope: offline.scope, volumes: volumes,
                      downloads: running.map { .init(path: $0.path, leaves: $0.leaves) } + waiting)
        offline.flushPendingWrites()

        var most = AutoKeepPolicy.transfers(free: free), mostKept = kept.pages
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
        isTakingOver = true
        turn += 1
        let turn = turn
        let recall = callOff()
        Task {
            await recall.value
            guard self.turn == turn else { return }
            deps.time.end()
            isRefused = false
            isTakingOver = false
            release()
            resumeDownloads()
            deps.keeper.replan(atOnce: true)
        }
    }

    /// Goes on with the downloads that the system cut short. They can start
    /// once the server is found, and once it is known that their work is not
    /// hidden: one that goes on by itself must not tell of it.
    func resumeDownloads() {
        guard hasComeForward, !isAway, !isTakingOver, deps.isReady(), deps.isOnline(),
              offline.isInScope else { return }
        for owed in order?.downloads ?? []
        where !offline.downloading.contains(owed.path) && deps.isShown(owed.path) {
            // Once only: what fails from here on has failed.
            settle(owed.path)
            let leaves = owed.leaves.filter { !deps.keeper.isDeleted($0) }
            guard leaves.contains(where: { !offline.isFullyDownloaded(leaf: $0) }) else { continue }
            offline.download(path: owed.path, leaves: leaves)
        }
    }

    private func isOwed(_ path: String) -> Bool {
        order?.downloads.contains { ServerPath.same($0.path, path) } == true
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
        deps.time.end()
        isTakingOver = false
        release()
    }

    private func callOff() -> Task<Void, Never> {
        let task = Task { [previous = recall, transfers = deps.transfers] in
            await previous?.value
            await transfers?.cancelAll()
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
    /// A request that was out when the app left can fail long after the app
    /// is back, and so can the first one over a line the system has closed.
    /// So a download is over the gap when it sends its second request since.
    func mayRequest(_ path: String) async {
        while !hasTime {
            await withCheckedContinuation { parked.append($0) }
        }
        guard !isAway, isOwed(path) else { return }
        if asked[path] == turn { settle(path) } else { asked[path] = turn }
    }

    func downloadStopped(_ path: String) { settle(path) }

    func downloadEnded(_ path: String, hasFailed: Bool) {
        if !hasFailed { settle(path) }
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
        if !isRefused, ends.contains(where: { $0.status == 401 }) {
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
        reply()
    }
}
