import BookqCore
import Foundation

/// One page of one volume, in the version the server has now.
struct PageRef: Hashable, Sendable {
    let book: LibraryPath
    let file: LibraryPath
    let version: String
    /// Name of the original on disk.
    let name: String

    init(book: LibraryPath, file: LibraryPath, version: String) {
        self.book = book
        self.file = file
        self.version = version
        name = Digest.of("\(file.raw)\0\(version)")
    }
}

/// The original files, on disk, fetched in the order the reader needs them.
///
/// Callers do not ask for downloads one by one; they say what they want now,
/// most urgent first, and that replaces what they wanted before.
@MainActor
final class Originals {
    enum Urgency: Int, Comparable {
        /// On screen. Everything else waits.
        case now
        /// The next few turns.
        case soon
        /// The rest of the volume.
        case rest
        /// The next volume.
        case next
        /// Volumes the reader asked to keep on the device.
        case kept
        static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
        /// Needed so soon that it may come over a line that costs money.
        var isWorthPaying: Bool { self < .rest }
    }

    struct Want {
        var ref: PageRef
        var urgency: Urgency
    }

    /// A page landed on disk, or turned out not to exist.
    let arrived = Event<PageRef>()
    /// Something about kept volumes changed. Sent at most a few times a second.
    let progress = Signal()

    private let directory: URL
    /// Where the small pictures of volumes lie. They leave with the pages.
    private let previews: URL
    private let store: Store
    private let client: Client
    private var onDisk: Set<String>
    /// What went wrong with a page, and when it may be asked for again.
    private struct Trouble {
        var count = 0
        var at = Date.distantPast
        /// The server says that there is no such page. It may still be wrong:
        /// a drive that is not mounted looks the same.
        var isGone = false
        /// It came, but could not be read as a picture. When it comes the same
        /// way again, that is how it is in the library.
        var isBroken = false
    }
    private var trouble: [String: Trouble] = [:]
    /// Pages that are damaged in the library. Their files stay, so that they
    /// are not fetched over and over; a mended page has another name.
    private var unreadable: [String: PageRef] = [:]
    private var reading: [Want] = []
    private var keeping: [Want] = []
    private var running: [String: Running] = [:]
    private var wake: Task<Void, Never>?
    private var announce: Task<Void, Never>?
    /// Volumes the reader asked for by name; they do not count toward the
    /// room for the others and are never removed to make some.
    private var named: Set<LibraryPath>
    /// Bytes of all other volumes.
    private var loose = 0
    /// The room is taken by volumes that should stay.
    private var isFull = false
    /// The device itself has hardly any space left.
    private(set) var isCramped = false
    private var measured = Date.distantPast
    private var closed = false
    private(set) var isOnline = true
    private var isExpensive = false
    private var isConstrained = false
    /// Bytes a second the line has carried lately; 0 before it is known.
    private var pace = 0.0
    private var lap: (since: Date, bytes: Int)?
    private var waiters: [(before: Urgency, go: CheckedContinuation<Void, Never>)] = []

    @MainActor private final class Running {
        let ref: PageRef
        var urgency: Urgency
        var task: Task<Void, Never>?
        var transfer: URLSessionTask?
        init(_ ref: PageRef, _ urgency: Urgency) { self.ref = ref; self.urgency = urgency }
    }

    init(directory: URL, previews: URL, store: Store, client: Client) {
        self.directory = directory
        self.previews = previews
        self.store = store
        self.client = client
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        onDisk = Set(store.fileNames())
        named = Set(store.keptBooks())
        loose = Self.loose(store, named)
        Preferences.shared.changed.listen(self) { [weak self] in self?.makeRoom() }
        let home = directory.deletingLastPathComponent().lastPathComponent
        Courier.landed.listen(self) { [weak self] in if $0.home == home { self?.landed($0.name) } }
    }

    private nonisolated static func loose(_ store: Store, _ named: Set<LibraryPath>) -> Int {
        store.sizes().reduce(0) { $0 + (named.contains($1.key) ? 0 : $1.value) }
    }

    func close() {
        closed = true
        wake?.cancel()
        for r in running.values { r.task?.cancel() }
        running = [:]
        for w in waiters { w.go.resume() }
        waiters = []
    }

    // MARK: Files

    func has(_ ref: PageRef) -> Bool { onDisk.contains(ref.name) }
    func isMissing(_ ref: PageRef) -> Bool { trouble[ref.name]?.isGone == true }
    /// It was asked for in vain at least once.
    func isStuck(_ ref: PageRef) -> Bool { (trouble[ref.name]?.count ?? 0) > 0 }
    func url(_ ref: PageRef) -> URL { directory.appending(path: ref.name) }

    func isUnreadable(_ ref: PageRef) -> Bool { unreadable[ref.name] != nil }

    /// The file could not be read as a picture. It is fetched once more; true
    /// when that has been done already, or cannot be done now.
    func isBroken(_ ref: PageRef) -> Bool {
        guard onDisk.contains(ref.name) else { return isUnreadable(ref) }
        if !isOnline || trouble[ref.name]?.isBroken == true {
            unreadable[ref.name] = ref
            return true
        }
        onDisk.remove(ref.name)
        store.dropFile(ref.name)
        try? FileManager.default.removeItem(at: url(ref))
        trouble[ref.name] = Trouble(isBroken: true)
        pump()
        return false
    }

    private static func wait(_ t: inout Trouble) {
        t.count += 1
        let n = Double(min(t.count, 8))
        t.at = Date(timeIntervalSinceNow: t.isGone ? min(900, 30 * pow(2, n)) : min(30, 0.5 * pow(2, n)))
    }

    /// Something changed for the better: ask again for whatever did not come.
    func tryAgain() {
        let lost = unreadable.values
        unreadable = [:]
        for name in trouble.keys {
            trouble[name]!.at = .distantPast
            trouble[name]!.isGone = false
        }
        pump()
        // Their files are here; whoever shows them has to look again.
        for ref in lost where has(ref) { arrived.send(ref) }
    }

    // MARK: Wants

    func want(_ wants: [Want]) {
        reading = wants
        pump()
    }

    /// `named`: the volumes that were asked for by name.
    func keep(_ wants: [Want], named: Set<LibraryPath>) {
        keeping = wants
        self.named = named
        isTold = true
        recount()
        pump()
    }

    /// Volumes the reader asked for wait for a line that costs nothing.
    var isWaitingForWiFi: Bool { isOnline && (isExpensive || isConstrained) }

    func network(online: Bool, expensive: Bool, constrained: Bool) {
        let back = online && !isOnline
        isOnline = online
        isExpensive = expensive
        isConstrained = constrained
        back ? tryAgain() : pump()
        progress.send()
    }

    /// Returns once nothing that comes before `u` is on its way, so that
    /// smaller things do not take the line from the page on screen.
    func quiet(_ u: Urgency) async {
        guard !closed, let front, front < u else { return }
        await withCheckedContinuation { waiters.append((u, $0)) }
    }

    /// The most urgent thing still to come, leaving out what keeps failing or
    /// waits for another line.
    private var front: Urgency? {
        reading.lazy.filter { self.allows($0.urgency) && !self.has($0.ref) && self.trouble[$0.ref.name] == nil }.map(\.urgency).min()
    }

    private func allows(_ u: Urgency) -> Bool {
        switch u {
        case .now, .soon: true
        case .rest, .kept: !isConstrained && !isExpensive && !isCramped
        case .next: !isConstrained && !isExpensive && !isCramped && !isFull
        }
    }

    private func pump() {
        guard !closed, !away else { return }
        let now = Date()
        var wanted: [String: Urgency] = [:]
        var queue: [Want] = []
        var nextTry: Date?
        var urgent = false
        for w in reading + keeping where allows(w.urgency) && !has(w.ref) {
            guard wanted[w.ref.name] == nil else { continue }
            wanted[w.ref.name] = w.urgency
            if let t = trouble[w.ref.name], t.at > now {
                nextTry = min(nextTry ?? t.at, t.at)
                continue
            }
            if w.urgency == .now { urgent = true }
            if running[w.ref.name] == nil { queue.append(w) }
        }
        for (name, r) in running {
            if let u = wanted[name] {
                r.urgency = u
            } else {
                r.task?.cancel()
                running[name] = nil
            }
        }
        // What is on screen gets the whole line.
        yields = urgent && pace < 6_000_000
        for r in running.values { settle(r) }
        var active = running.count
        for w in queue {
            if yields, w.urgency > .now { break }
            guard active < lanes(w.urgency) else { break }
            start(w)
            active += 1
        }
        if lap == nil, active > 0 { lap = (now, 0) }
        if active == 0 { lap = nil }
        let front = front
        let go = waiters.filter { w in front.map { $0 >= w.before } ?? true }
        waiters.removeAll { w in front.map { $0 >= w.before } ?? true }
        for w in go { w.go.resume() }
        wake?.cancel()
        if let nextTry {
            wake = Task {
                try? await Task.sleep(for: .seconds(max(0.2, nextTry.timeIntervalSinceNow)))
                if !Task.isCancelled { pump() }
            }
        }
    }

    /// The page on screen has the line to itself.
    private var yields = false

    private func settle(_ r: Running) {
        guard let t = r.transfer else { return }
        t.priority = Self.priority(r.urgency)
        // Suspending a transfer does not stop what the server is sending. One
        // that is not nearly through starts over later.
        guard yields, r.urgency > .now,
              Double(t.countOfBytesReceived) < 0.6 * Double(t.countOfBytesExpectedToReceive)
                || t.countOfBytesExpectedToReceive <= 0 else { return }
        r.task?.cancel()
        running[r.ref.name] = nil
    }

    /// On a slow line pages come one after the other, the next one first. Six
    /// at once would all arrive late together.
    private func lanes(_ u: Urgency) -> Int {
        if u == .now { return 8 }
        let n = pace < 1_500_000 ? 2 : pace < 5_000_000 ? 4 : 6
        return u == .soon ? n : min(n, 4)
    }

    private func measure(_ size: Int) {
        guard var l = lap else { return }
        l.bytes += size
        lap = l
        let seconds = -l.since.timeIntervalSinceNow
        guard seconds > 0.15 || l.bytes > 3_000_000 else { return }
        let sample = Double(l.bytes) / max(seconds, 0.001)
        pace = pace == 0 ? sample : pace * 0.6 + sample * 0.4
        lap = (Date(), 0)
    }

    private static func priority(_ u: Urgency) -> Float {
        switch u {
        case .now: 1
        case .soon: 0.75
        case .rest: 0.4
        case .next, .kept: 0.1
        }
    }

    private func start(_ w: Want) {
        let r = Running(w.ref, w.urgency)
        running[w.ref.name] = r
        let ref = w.ref, client = client, store = store, target = url(ref)
        r.task = Task {
            var landed: Int?
            var gone = false
            do {
                landed = try await Self.fetch(ref, client, store, target) { t in
                    Task { @MainActor in
                        r.transfer = t
                        self.settle(r)
                    }
                }
            } catch Client.Failure.status(let s) where s == 404 || s == 403 || s == 415 || s == 501 {
                gone = true
            } catch {}
            finished(r, bytes: landed, gone: gone)
        }
    }

    private nonisolated static func fetch(_ ref: PageRef, _ client: Client, _ store: Store, _ target: URL,
                                          started: @escaping @Sendable (URLSessionTask) -> Void) async throws -> Int {
        let temp = try await client.download(client.original(ref.file, version: ref.version), started: started)
        let size = (try? temp.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: temp, to: target)
        store.addFile(ref.name, book: ref.book, bytes: size)
        return size
    }

    private func finished(_ r: Running, bytes size: Int?, gone: Bool) {
        let name = r.ref.name
        // Landed is landed, even if nobody waits for it any more.
        if let size {
            onDisk.insert(name)
            if !named.contains(r.ref.book) { loose += size }
            measure(size)
            // Whether it can be read remains to be seen.
            if trouble[name]?.isBroken != true { trouble[name] = nil }
        }
        guard running[name] === r else { return }
        running[name] = nil
        if size == nil {
            var t = trouble[name] ?? Trouble()
            t.isGone = gone
            Self.wait(&t)
            trouble[name] = t
        }
        if size != nil || gone { arrived.send(r.ref) }
        if r.urgency == .kept || !keeping.isEmpty { announceSoon() }
        makeRoom()
        pump()
    }

    private func announceSoon() {
        guard announce == nil else { return }
        announce = Task {
            try? await Task.sleep(for: .milliseconds(300))
            announce = nil
            if isMiscounted { isMiscounted = false; recount() }
            progress.send()
        }
    }

    // MARK: Away from the screen

    /// The system fetches in place of the app.
    private var away = false

    /// Something is on its way.
    var isFetching: Bool { !running.isEmpty }

    /// The app is about to be suspended: let the system fetch what is missing.
    func handOver() async {
        guard !closed else { return }
        away = true
        for r in running.values { r.task?.cancel() }
        running = [:]
        let turn = Courier.shared.now, free = await Self.free(directory)
        guard away, !closed else { return }
        // Some 300 kB each; leave a gigabyte alone.
        let most = free > 0 ? min(3000, max(0, (free - 1_000_000_000) / 400_000)) : 3000
        var seen: Set<String> = []
        var parcels: [Courier.Parcel] = []
        for w in reading + keeping where parcels.count < most && !isCramped && !has(w.ref) {
            // What has to wait for Wi-Fi waits there; the system knows how.
            if w.urgency == .next, isFull { continue }
            let t = trouble[w.ref.name]
            guard t?.isGone != true, t?.isBroken != true, seen.insert(w.ref.name).inserted else { continue }
            var r = client.signed(client.original(w.ref.file, version: w.ref.version))
            r.allowsConstrainedNetworkAccess = false
            r.allowsExpensiveNetworkAccess = w.urgency.isWorthPaying
            parcels.append(.init(request: r, name: w.ref.name, book: w.ref.book))
        }
        guard !parcels.isEmpty else { return }
        let home = directory.deletingLastPathComponent()
        await Task.detached { [parcels] in Courier.shared.send(parcels, home: home, turn: turn) }.value
    }

    /// See what the system has brought.
    func look() async {
        let store = store
        let names = await Task.detached { Set(store.fileNames()) }.value
        guard !closed, !names.isSubset(of: onDisk) else { return }
        let new = names.subtracting(onDisk)
        onDisk.formUnion(names)
        for w in reading where new.contains(w.ref.name) { arrived.send(w.ref) }
        recount()
        progress.send()
    }

    /// The app is back.
    func takeBack() async {
        away = false
        pump()
        await Courier.shared.recall()
        await look()
        pump()
    }

    /// One more from the system, perhaps after the app has come back.
    private func landed(_ name: String) {
        guard !closed, onDisk.insert(name).inserted else { return }
        if let w = reading.first(where: { $0.ref.name == name }) { arrived.send(w.ref) }
        isMiscounted = true
        announceSoon()
    }
    private var isMiscounted = false

    // MARK: Room

    private var evicting = false
    /// Which volumes should stay is known only a while after the start.
    private var isTold = false
    private var limit: Int { Preferences.shared.roomGB * 1_000_000_000 }

    /// Something of this volume may be fetched in advance. Otherwise it would
    /// be removed again to make room, over and over.
    func hasRoom(for book: LibraryPath) -> Bool { named.contains(book) || (loose < limit && !isCramped) }

    /// Keep volumes that nobody asked for within the room given to them, the
    /// ones read longest ago leaving first. Those being read, and the ones
    /// after them, stay; when they alone take all the room, no more is
    /// fetched in advance.
    private func makeRoom() {
        checkSpace()
        let limit = limit
        let was = isFull
        isFull = loose >= limit
        if was, !isFull { pump() }
        guard isTold, loose >= limit || isCramped, !evicting else { return }
        // Once is enough when there was nothing to remove.
        guard loose != settled else { return }
        evicting = true
        let open = Set(reading.map(\.ref.book)), store = store
        var ahead: [LibraryPath] = []
        for w in keeping where w.urgency == .next && ahead.last != w.ref.book { ahead.append(w.ref.book) }
        Task {
            let candidates = await Task.detached { store.evictable() }.value
            // Leave some air, so that this does not run on every page.
            var over = max(loose - limit + limit / 20, isCramped ? 1_000_000_000 : 0)
            for c in candidates where over > 0 && !open.contains(c.book) && !ahead.contains(c.book) {
                await remove(c.book)
                over -= c.bytes
            }
            // The reader has chosen less room than that: the last thing put
            // here in advance is the first to go.
            if loose > limit + limit / 10 || isCramped {
                let size = Dictionary(candidates.map { ($0.book, $0.bytes) }, uniquingKeysWith: +)
                for b in ahead.reversed() where over > 0 && !open.contains(b) && size[b] != nil {
                    await remove(b)
                    over -= size[b]!
                }
            }
            evicting = false
            settled = loose
            isFull = loose >= limit
        }
    }
    private var settled = -1

    /// How much space the device has, every now and then.
    private func checkSpace() {
        guard measured.timeIntervalSinceNow < -10 else { return }
        measured = .now
        let directory = directory
        Task {
            let free = await Self.free(directory)
            // Positions and bookmarks need a little, always.
            let short = free < (isCramped ? 1_500_000_000 : 500_000_000)
            guard free > 0, short != isCramped else { return }
            isCramped.toggle()
            settled = -1
            isCramped ? makeRoom() : pump()
            progress.send()
        }
    }

    private nonisolated static func free(_ directory: URL) async -> Int {
        await Task.detached {
            (try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
                .volumeAvailableCapacityForImportantUsage.map(Int.init) ?? 0
        }.value
    }

    /// Small pictures came or went, or it is another set of volumes that
    /// counts toward the room.
    func recount() {
        let store = store, named = named
        Task {
            loose = await Task.detached { Self.loose(store, named) }.value
            makeRoom()
        }
    }

    /// Pages that the volume had in an earlier state are of no use to anyone:
    /// nothing asks for them by that name again.
    func tidy(_ book: LibraryPath) async {
        let store = store, directory = directory
        let old = await Task.detached { () -> [String] in
            // The files first. What lands from here on is on the list below.
            let files = store.fileNames(of: book)
            guard !files.isEmpty, let now = store.book(book)?.book, !now.pages.isEmpty else { return [] }
            let old = Set(files).subtracting(LoadedBook(now, trims: false).refs.compactMap { $0?.name })
            for n in old {
                store.dropFile(n)
                try? FileManager.default.removeItem(at: directory.appending(path: n))
            }
            return Array(old)
        }.value
        guard !old.isEmpty else { return }
        onDisk.subtract(old)
        recount()
        progress.send()
    }

    /// The reader does not want this volume here any longer.
    func drop(_ book: LibraryPath) async {
        keeping.removeAll { $0.ref.book == book }
        named.remove(book)
        for (name, r) in running where r.ref.book == book {
            r.task?.cancel()
            running[name] = nil
            await r.task?.value
        }
        await remove(book)
        pump()
    }

    private func remove(_ book: LibraryPath) async {
        let store = store, directory = directory, previews = previews
        let names = await Task.detached { () -> [String] in
            let names = store.fileNames(of: book)
            store.dropFiles(of: book)
            for n in names { try? FileManager.default.removeItem(at: directory.appending(path: n)) }
            if let n = store.dropPreview(of: book) { try? FileManager.default.removeItem(at: previews.appending(path: n)) }
            return names
        }.value
        onDisk.subtract(names)
        let named = named
        loose = await Task.detached { Self.loose(store, named) }.value
        progress.send()
    }
}
