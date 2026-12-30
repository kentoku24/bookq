import BookqCore
import Combine
import Foundation

/// Keeps the volumes being read, and the ones after them, on the device
/// without being asked, and takes them away again when they are too many.
///
/// The rules are pure and in BookqCore: which volumes (`AutoKeepPlan`), when
/// (`AutoKeepPolicy`) and how much (`AutoKeepRoom`). This holds the state
/// and does the work: one page at a time, everything looked at again before
/// each. The volumes are records of `OfflineStore` marked `automatic`, so
/// whatever reads downloads reads them too.
///
/// It says nothing: no message, no log. A volume can belong to a work that
/// somebody hides.
@MainActor
final class AutoKeeper {
    struct Dependencies {
        var api: () -> BookqAPI?
        var library: () -> LibraryStore?
        var offline: OfflineStore
        var progress: ReadingProgressStore
        var visibility: VisibilityStore
        var facts: BookFactsStore
        var previews: PreviewStore
        var device: any DeviceState
        /// Somebody is signed in, as far as the server needs that.
        var isReady: () -> Bool
        var isOnline: () -> Bool
        /// Bytes the volumes may take.
        var limit: () -> Int64
        var originalImages: () -> Bool
        var now: () -> Date = { Date() }
        /// Must throw when its task is cancelled.
        var sleep: @MainActor (TimeInterval) async throws -> Void = {
            try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000))
        }
    }

    /// Before it looks again after a failure, or while space is short;
    /// twice as long each time in a row.
    static let firstPause: TimeInterval = 30
    static let longestPause: TimeInterval = 1_800
    /// Pages in a row the server may fail to send before the rest waits.
    private static let mostFailures = 3
    /// Records are written, and shown, once for this many pages.
    private static let pagesPerRecord = 20

    /// The next page may begin, as far as the app's time goes (`Courier`).
    var hasTime: () -> Bool = { true }

    private let deps: Dependencies
    private var offline: OfflineStore { deps.offline }

    /// The volumes to keep, the most urgent first.
    private(set) var targets: [String] = []
    private var policy = AutoKeepPolicy()
    /// The chapters open readers are in or have just left, by how many
    /// readers.
    private var reading: ServerPathMap<Int> = [:]
    /// Pages the server cannot give are asked for twice, whatever happens.
    private var ledger = PageFailureLedger()
    private var asks: UInt64 = 0
    /// How many pages had been asked for when there last was reason to try
    /// again: that these fail says nothing about how things are now.
    private var asksBeforeNews: UInt64 = 0
    /// Volumes that lack only such pages, until the library changes.
    private var exhausted: ServerPathSet = []

    /// The volume being fetched.
    private struct Fetch {
        let volume: OfflineVolume
        var count: Int
        var bytes: Int64
        var unrecorded = 0
    }
    private var fetch: Fetch?
    private var worker: Task<Void, Never>?
    /// Tells the worker of now from one that was called off, and which
    /// account it works for.
    private var run = 0
    private var runScope = ""
    /// Something changed while the worker was at it.
    private var looksAgain = false

    private var isPlanning = false
    /// While it waits nothing is fetched.
    private var retry: Task<Void, Never>?
    private var pauses = 0
    private var judgement: Judgement?
    private var frontWatch: AnyCancellable?

    init(_ deps: Dependencies) {
        self.deps = deps
        deps.device.changed = { [weak self] in self?.replan(atOnce: true) }
        // A reader goes on from volume to volume without closing. Not of each
        // page stored on the way: what is begun for a new volume has the shelf
        // drawn again, too.
        frontWatch = deps.progress.$shelfEntries.map(Front.init).removeDuplicates().dropFirst()
            .sink { [weak self] _ in self?.replan(atOnce: true) }
    }

    /// The volume read last, and whether to its end. Every other turn of a
    /// page leaves the targets as they are.
    private struct Front: Equatable {
        var volume: String?
        var isFinished = false

        init(_ entries: ServerPathMap<ReadingProgressStore.Entry>) {
            guard let newest = entries.max(by: { $0.value.ts < $1.value.ts }) else { return }
            volume = ServerPath.key(newest.key)
            isFinished = newest.value.isFinished
        }
    }

    var isFetching: Bool { worker != nil }

    // MARK: - When to look again

    /// Something it goes by has changed. What changes together is answered
    /// once, and after whoever told has finished.
    ///
    /// After a failure it waits all the same: the app's own state goes back
    /// and forth over a server that answers only now and then, and every
    /// change of it ends here. `atOnce` is for what gives reason to try
    /// again: something the user did, or another line.
    func replan(atOnce: Bool = false) {
        if atOnce {
            endPause()
            asksBeforeNews = asks
        }
        guard !isPlanning else { return }
        isPlanning = true
        Task { [weak self] in
            self?.isPlanning = false
            self?.plan()
        }
    }

    /// The library has another tree.
    func treeChanged() {
        exhausted = []
        replan()
    }

    /// The hidden list was looked at. It is every few seconds.
    func judged() {
        let visibility = deps.visibility
        let now = Judgement(isKnown: visibility.hasSnapshot, owner: visibility.owner,
                            hidden: visibility.hiddenRoots)
        guard now != judgement else { return }
        judgement = now
        replan()
    }

    private struct Judgement: Equatable {
        var isKnown: Bool
        var owner: String?
        var hidden: Set<String>
    }

    /// The account goes: nothing more is fetched for it.
    func stop() {
        callOff()
        targets = []
        judgement = nil
        endPause()
        pauses = 0
        // What this server could not give, the next one may.
        ledger = PageFailureLedger()
        exhausted = []
    }

    private func endPause() {
        retry?.cancel()
        retry = nil
    }

    // MARK: - Planning

    private func plan() {
        guard deps.isReady(), offline.isInScope, let wanted = wanted() else { return }
        targets = wanted
        makeRoom()
        go()
    }

    /// nil while it cannot be told: everything kept would then look unwanted.
    private func wanted() -> [String]? {
        guard let library = deps.library(), !library.tree.isEmpty,
              deps.visibility.hasSnapshot else { return nil }
        // The cards of the shelf in normal mode, also while 全表示モード shows
        // the hidden works on it.
        let cards = ContinueShelf.select(
            deps.progress.recentEntries,
            include: { ContinueShelf.knows($0, in: library) && isVisible($0) },
            workKey: { library.workKey(for: $0) }, limit: AutoKeepPlan.cards)
        return AutoKeepPlan.targets(
            cards: cards.map { .init(leaf: $0.path, isFinished: $0.entry.isFinished) },
            order: { library.readingOrder(for: $0, isVisible: isVisible) })
    }

    /// Without a list `hiddenMatch` finds nothing hidden, so that is asked
    /// first.
    private func isVisible(_ leaf: String) -> Bool {
        deps.visibility.hasSnapshot && deps.visibility.hiddenMatch(leaf) == nil
    }

    private func go() {
        guard worker == nil else {
            looksAgain = true
            return
        }
        guard retry == nil, !unfinishedTargets().isEmpty else { return }
        run += 1
        runScope = offline.scope
        let run = run
        worker = Task { [weak self] in await self?.work(run) }
    }

    /// The targets that lack pages. What the user downloaded, or has begun
    /// to download, is the user's to go on with.
    private func unfinishedTargets() -> [OfflineVolume] {
        guard let library = deps.library() else { return [] }
        return targets.compactMap { leaf in
            guard isVisible(leaf), !exhausted.contains(leaf), !marks.deleted.contains(leaf),
                  !marks.tooLarge.contains(leaf), !library.isDamaged(leaf) else { return nil }
            if let record = offline.records[leaf],
               !record.isAutomatic || record.cachedCount >= record.pageCount { return nil }
            let names = (library.node(at: leaf)?.children ?? []).filter(\.isImage).map(\.name)
            return names.isEmpty ? nil : OfflineVolume(leaf: leaf, names: names, isAutomatic: true)
        }
    }

    // MARK: - Fetching

    private func isCurrent(_ run: Int) -> Bool { self.run == run && offline.scope == runScope }

    private func work(_ run: Int) async {
        var done: ServerPathSet = []
        while isCurrent(run), let volume = unfinishedTargets().first(where: { !done.contains($0.leaf) }) {
            guard await keep(volume, run) else { break }
            done.insert(volume.leaf)
        }
        guard self.run == run else { return }
        worker = nil
        fetch = nil
        if looksAgain {
            looksAgain = false
            go()
        }
    }

    /// Fetches what `volume` lacks. False: nothing more may be fetched now.
    private func keep(_ volume: OfflineVolume, _ run: Int) async -> Bool {
        let root = offline.directory
        // Not at a low priority: a busy device leaves that lying, and all of
        // this waits for it.
        let saved = await Task.detached(priority: .userInitiated) { volume.saved(in: root) }.value
        guard isCurrent(run) else { return false }
        fetch = Fetch(volume: volume, count: saved.count, bytes: saved.values.reduce(0, +))
        var room = measure()
        var failures = 0
        var hasFailed = false, isRefused = false
        // Also for pages that were saved without being recorded.
        record()

        for name in volume.names where !saved.contains(path: name) {
            guard mayAsk(for: name, of: volume.leaf) else {
                isRefused = true
                continue
            }
            switch check(&room) {
            case .fits: break
            case .full: return leave(goOn: false)
            case .gone: return leave(goOn: true)
            }
            let may = await mayFetch(volume.leaf)
            guard isCurrent(run) else { return false }
            guard may else { return leave(goOn: false) }

            let outcome = await fetchPage(name, of: volume, in: root)
            guard isCurrent(run) else {
                sweep(volume.leaf)
                return false
            }
            guard fetch != nil else {
                // It was taken away meanwhile, for room.
                sweep(volume.leaf)
                return true
            }
            switch outcome {
            case .saved(let bytes):
                failures = 0
                pauses = 0
                fetch?.count += 1
                fetch?.bytes += bytes
                fetch?.unrecorded += 1
                if fetch?.count == 1 || fetch?.unrecorded == Self.pagesPerRecord { record() }
            case .refused:
                isRefused = true
            case .failed:
                failures += 1
                hasFailed = true
                lookAgainAfterFailure()
                if failures == Self.mostFailures { return leave(goOn: false) }
            case .noAnswer:
                lookAgainAfterFailure()
                return leave(goOn: false)
            }
        }
        if isRefused, !hasFailed { exhausted.insert(volume.leaf) }
        return leave(goOn: check(&room) != .full)
    }

    private func leave(goOn: Bool) -> Bool {
        record()
        fetch = nil
        return goOn
    }

    private enum Outcome { case saved(Int64), refused, failed, noAnswer }

    private func fetchPage(_ name: String, of volume: OfflineVolume, in root: URL) async -> Outcome {
        let api = deps.api()
        let file = volume.file(name, in: root)
        let page = volume.leaf + "/" + name
        asks += 1
        let ask = asks
        do {
            let bytes = try await OfflineStore.savePage(
                at: file, api: api,
                url: api?.pageURL(folder: volume.leaf, name: name, original: deps.originalImages()),
                isUnasked: true).bytes
            guard bytes > 0 else {
                try? FileManager.default.removeItem(at: file)
                ledger.record(.undecodable, for: page, ask: ask)
                return .refused
            }
            ledger.recordSuccess(for: page)
            return .saved(bytes)
        } catch APIError.status(let status) where !Task.isCancelled,
                APIError.unauthorized(let status) where !Task.isCancelled {
            // A late answer says nothing about the next server's pages.
            ledger.record(.status(status), for: page, ask: ask)
            return PageFailure(.status(status)) == .unreadable ? .refused : .failed
        } catch {
            return .noAnswer
        }
    }

    /// The server has not said twice that it cannot give this page.
    func mayAsk(for name: String, of leaf: String) -> Bool {
        ledger.refusal(for: leaf + "/" + name) == nil
    }

    /// Whether the next page of `leaf` may be fetched, as things are now.
    private func mayFetch(_ leaf: String) async -> Bool {
        let free = await deps.device.freeSpace()
        guard deps.isReady(), offline.isInScope, hasTime(), offline.downloading.isEmpty,
              isVisible(leaf), targets.contains(where: { ServerPath.same($0, leaf) })
        else { return false }
        let may = policy.mayFetch(.init(
            isOnline: deps.isOnline(), isExpensive: deps.device.isExpensive,
            isConstrained: deps.device.isConstrained, isLowPower: deps.device.isLowPower,
            free: free))
        // Nobody tells when space is freed.
        if policy.isShortOfSpace { lookAgainLater() }
        return may
    }

    /// Later — but the news that came while the page was asked for has it
    /// look again as soon as this is over (`replan`).
    private func lookAgainAfterFailure() {
        if asks > asksBeforeNews { lookAgainLater() }
    }

    private func lookAgainLater() {
        guard retry == nil else { return }
        let pause = min(Self.firstPause * pow(2, Double(min(pauses, 10))), Self.longestPause)
        pauses += 1
        retry = Task { [weak self, sleep = deps.sleep] in
            do { try await sleep(pause) } catch { return }
            self?.retry = nil
            self?.replan()
        }
    }

    /// Stops fetching at once. The pages that are there are recorded, unless
    /// the volume goes.
    private func callOff(keepingPages: Bool = true) {
        looksAgain = false
        guard let worker else { return }
        if keepingPages { record() }
        fetch = nil
        run += 1
        worker.cancel()
        self.worker = nil
    }

    private func record() {
        guard let now = fetch, offline.scope == runScope else { return }
        fetch?.unrecorded = 0
        offline.putPages(of: now.volume, count: now.count, bytes: now.bytes, at: deps.now())
    }

    /// A page that was being written when its volume went leaves a folder
    /// nobody knows about.
    private func sweep(_ leaf: String) {
        guard offline.scope == runScope, offline.records[leaf] == nil,
              fetch.map({ !ServerPath.same($0.volume.leaf, leaf) }) ?? true,
              FileManager.default.fileExists(atPath: offline.dirURL(for: leaf).path) else { return }
        offline.removeAutomatic([leaf])
    }

    // MARK: - Room

    private enum Verdict { case fits, full, gone }

    /// Makes room for one more page of the volume being fetched.
    private func check(_ room: inout AutoKeepRoom) -> Verdict {
        guard let now = fetch else { return .gone }
        let leaf = now.volume.leaf
        room.limit = deps.limit()
        room.setBytes(now.bytes, of: leaf)
        if room.isTooLarge(leaf, isWhole: now.count >= now.volume.names.count) {
            giveUp([leaf])
            return .gone
        }
        guard room.isFull else { return .fits }
        // Known by its bytes only; the others may have changed as well.
        record()
        room = measure()
        let out = room.evictions(targets: targets, reading: openLeaves)
        if out.contains(where: { ServerPath.same($0, leaf) }) { fetch = nil }
        offline.removeAutomatic(out)
        guard fetch != nil else { return .gone }
        room = measure()
        return room.isFull ? .full : .fits
    }

    /// What is held against the limit.
    var keptBytes: Int64 { measure().total }

    /// What the volumes on the device take now.
    private func measure() -> AutoKeepRoom {
        var volumes: [AutoKeepRoom.Volume] = []
        for (leaf, record) in offline.records {
            volumes.append(.init(leaf: leaf, book: deps.facts.bookPath(ofLeaf: leaf),
                                 bytes: record.bytes, isAutomatic: record.isAutomatic,
                                 lastReadAt: record.lastReadAt))
        }
        if let leaf = fetch?.volume.leaf, offline.records[leaf] == nil {
            volumes.append(.init(leaf: leaf, book: deps.facts.bookPath(ofLeaf: leaf), bytes: 0,
                                 isAutomatic: true, lastReadAt: .max))
        }
        var previews: ServerPathMap<Int64> = [:]
        for volume in volumes where volume.isAutomatic {
            guard let book = volume.book, previews[book] == nil else { continue }
            previews[book] = deps.previews.bytes(of: book)
        }
        var room = AutoKeepRoom(limit: deps.limit(), volumes: volumes, previews: previews)
        if let fetch {
            // The system's transfers may have added to it.
            let leaf = fetch.volume.leaf
            room.setBytes(max(fetch.bytes, offline.records[leaf]?.bytes ?? 0), of: leaf)
        }
        return room
    }

    /// Takes away what is too much, also when nothing is fetched.
    private func makeRoom() {
        let limit = deps.limit()
        if !marks.tooLarge.isEmpty, marks.limit != limit { marks.tooLarge = [] }
        let room = measure(), open = openLeaves
        giveUp(offline.records.filter { leaf, record in
            !open.contains(leaf)
                && room.isTooLarge(leaf, isWhole: record.cachedCount >= record.pageCount)
        }.map(\.key))
        takeAway(measure().evictions(targets: targets, reading: open))
    }

    /// These do not fit by themselves: not again before the limit changes.
    private func giveUp(_ leaves: [String]) {
        guard !leaves.isEmpty else { return }
        marks.limit = deps.limit()
        for leaf in leaves { marks.tooLarge.insert(leaf) }
        takeAway(leaves)
    }

    private func takeAway(_ leaves: [String]) {
        guard !leaves.isEmpty else { return }
        if let leaf = fetch?.volume.leaf, leaves.contains(where: { ServerPath.same($0, leaf) }) {
            fetch = nil
        }
        offline.removeAutomatic(leaves)
    }

    private var openLeaves: ServerPathSet { ServerPathSet(reading.keys) }

    // MARK: - What is not fetched again

    /// Kept with the volumes, per server and account.
    private struct Marks: Equatable {
        /// The user deleted them, and has not opened them since.
        var deleted: ServerPathSet = []
        /// They did not fit into `limit` by themselves.
        var tooLarge: ServerPathSet = []
        var limit: Int64 = 0
    }

    private struct MarksFile: Codable {
        var deleted: [String]
        var tooLarge: [String]
        var limit: Int64
    }

    private static let marksFile = "auto-keep.json"
    private var loadedMarks: (scope: String, marks: Marks)?

    private var marks: Marks {
        get {
            if let loadedMarks, loadedMarks.scope == offline.scope { return loadedMarks.marks }
            let file = offline.directory.appendingPathComponent(Self.marksFile)
            let kept = (try? Data(contentsOf: file))
                .flatMap { try? JSONDecoder().decode(MarksFile.self, from: $0) }
            let marks = kept.map {
                Marks(deleted: ServerPathSet($0.deleted), tooLarge: ServerPathSet($0.tooLarge),
                      limit: $0.limit)
            } ?? Marks()
            loadedMarks = (offline.scope, marks)
            return marks
        }
        set {
            guard newValue != marks else { return }
            loadedMarks = (offline.scope, newValue)
            let file = MarksFile(deleted: Array(newValue.deleted), tooLarge: Array(newValue.tooLarge),
                                 limit: newValue.limit)
            try? FileManager.default.createDirectory(at: offline.directory,
                                                     withIntermediateDirectories: true)
            try? JSONEncoder().encode(file).write(
                to: offline.directory.appendingPathComponent(Self.marksFile), options: .atomic)
        }
    }

    func isDeleted(_ leaf: String) -> Bool { marks.deleted.contains(leaf) }

    // MARK: - For the time the app is away

    /// The targets that lack pages, and for how many pages there is room,
    /// or will be: what may give way does when they arrive. Which line they
    /// may take is for the system to follow, page by page. Out of the
    /// server's reach only those that were begun: some of their pages are
    /// here, or they were handed over before (`begun`).
    func unfinished(begun: [OfflineVolume] = []) -> (volumes: [OfflineVolume], pages: Int) {
        guard deps.isReady(), offline.isInScope, !deps.device.isLowPower,
              !policy.isShortOfSpace else { return ([], 0) }
        var volumes = unfinishedTargets()
        if !deps.isOnline() {
            let begun = ServerPathSet(begun.lazy.filter(\.isAutomatic).map(\.leaf))
            volumes.removeAll { !begun.contains($0.leaf) && offline.records[$0.leaf] == nil }
        }
        return (volumes,
                AutoKeepPolicy.pages(in: measure().spare(targets: targets, reading: openLeaves)))
    }

    /// The page that is asked for is to come another way.
    func takeBackRequest() { callOff() }

    /// Pages came in that it did not fetch: what is too much goes, by the
    /// same rules. Not only once somebody is signed in: the system can start
    /// the app for the pages alone, and stops it right after.
    func pagesArrived() {
        guard offline.isInScope, let wanted = wanted() else { return }
        targets = wanted
        makeRoom()
    }

    func workKey(for leaf: String) -> String { deps.library()?.workKey(for: leaf) ?? leaf }
}

// MARK: - What the user does

extension AutoKeeper: OfflineStoreWatcher {
    /// It waits until the download is over; what it covers is the user's.
    func downloadWillStart(_ leaves: [String]) {
        callOff()
        for leaf in leaves { marks.deleted.remove(leaf) }
    }

    func downloadEnded() { replan() }

    func isKeeping(_ leaf: String) -> Bool {
        fetch.map { ServerPath.same($0.volume.leaf, leaf) } ?? false
    }

    func willDelete(_ leaves: [String], work: String?) {
        var gone = leaves.filter { offline.records[$0] != nil }
        if let leaf = fetch?.volume.leaf,
           leaves.contains(where: { ServerPath.same($0, leaf) })
            || work.map({ ServerPath.same($0, workKey(for: leaf)) }) == true {
            // Its first page may not be here yet: then the list the user
            // deletes from does not know it.
            callOff(keepingPages: false)
            offline.removeAutomatic([leaf])
            gone.append(leaf)
        }
        for leaf in gone { marks.deleted.insert(leaf) }
    }

    func readerEntered(_ leaf: String) {
        reading[leaf, default: 0] += 1
        marks.deleted.remove(leaf)
        offline.touchRead(leaves: [leaf])
    }

    func readerLeft(_ leaves: [String]) {
        for leaf in leaves {
            let left = (reading[leaf] ?? 0) - 1
            reading[leaf] = left > 0 ? left : nil
        }
        replan(atOnce: true)
    }
}
