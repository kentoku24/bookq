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
    private let store: Store
    private let client: Client
    private var onDisk: Set<String>
    private var missing: Set<String> = []
    private var reading: [Want] = []
    private var keeping: [Want] = []
    private var running: [String: Running] = [:]
    private var retry: [String: (count: Int, at: Date)] = [:]
    private var wake: Task<Void, Never>?
    private var announce: Task<Void, Never>?
    private var bytes = 0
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

    init(directory: URL, store: Store, client: Client) {
        self.directory = directory
        self.store = store
        self.client = client
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        onDisk = Set(store.fileNames())
        bytes = store.usage().values.reduce(0) { $0 + $1.bytes }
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
    func isMissing(_ ref: PageRef) -> Bool { missing.contains(ref.name) }
    func url(_ ref: PageRef) -> URL { directory.appending(path: ref.name) }

    /// The file could not be read as a picture. Fetch it again, once.
    func isBroken(_ ref: PageRef) {
        guard onDisk.remove(ref.name) != nil else { return }
        store.dropFile(ref.name)
        try? FileManager.default.removeItem(at: url(ref))
        if retry[ref.name] != nil {
            missing.insert(ref.name)
            arrived.send(ref)
        } else {
            retry[ref.name] = (1, .now)
            pump()
        }
    }

    // MARK: Wants

    func want(_ wants: [Want]) {
        reading = wants
        pump()
    }

    func keep(_ wants: [Want]) {
        keeping = wants
        pump()
    }

    func network(online: Bool, expensive: Bool, constrained: Bool) {
        if online, !isOnline { retry = [:] }
        isOnline = online
        isExpensive = expensive
        isConstrained = constrained
        pump()
    }

    /// Returns once nothing that comes before `u` is on its way, so that
    /// smaller things do not take the line from the page on screen.
    func quiet(_ u: Urgency) async {
        guard !closed, let front, front < u else { return }
        await withCheckedContinuation { waiters.append((u, $0)) }
    }

    /// The most urgent thing still to come, leaving out what keeps failing.
    private var front: Urgency? {
        reading.lazy.filter { !self.has($0.ref) && !self.isMissing($0.ref) && self.retry[$0.ref.name] == nil }
            .map(\.urgency).min()
    }

    private func allows(_ u: Urgency) -> Bool {
        switch u {
        case .now, .soon: true
        case .rest: !isConstrained
        case .next, .kept: !isConstrained && !isExpensive
        }
    }

    private func pump() {
        guard !closed else { return }
        let now = Date()
        var wanted: [String: Urgency] = [:]
        var queue: [Want] = []
        var nextTry: Date?
        for w in reading + keeping where allows(w.urgency) && !has(w.ref) && !isMissing(w.ref) {
            guard wanted[w.ref.name] == nil else { continue }
            wanted[w.ref.name] = w.urgency
            if let r = retry[w.ref.name], r.at > now {
                nextTry = min(nextTry ?? r.at, r.at)
                continue
            }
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
        let urgent = wanted.values.contains(.now)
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
            bytes += size
            measure(size)
            if retry[name]?.count != 1 { retry[name] = nil }
        }
        guard running[name] === r else { return }
        running[name] = nil
        if gone {
            missing.insert(name)
        } else if size == nil {
            let n = (retry[name]?.count ?? 0) + 1
            retry[name] = (n, Date(timeIntervalSinceNow: min(30, 0.5 * pow(2, Double(n)))))
        }
        if size != nil || gone { arrived.send(r.ref) }
        if r.urgency == .kept || !keeping.isEmpty { announceSoon() }
        evictIfNeeded()
        pump()
    }

    private func announceSoon() {
        guard announce == nil else { return }
        announce = Task {
            try? await Task.sleep(for: .milliseconds(300))
            announce = nil
            progress.send()
        }
    }

    // MARK: Room

    private var evicting = false

    private func evictIfNeeded() {
        let limit = Preferences.shared.roomGB * 1_000_000_000
        guard bytes > limit, !evicting else { return }
        evicting = true
        let spare = Set(reading.map(\.ref.book)), store = store
        Task {
            let candidates = await Task.detached { store.evictable() }.value
            var over = bytes - limit
            // Leave some air, so that this does not run on every page.
            if over > 0 { over += limit / 20 }
            for c in candidates where over > 0 && !spare.contains(c.book) {
                await remove(c.book)
                over -= c.bytes
            }
            evicting = false
        }
    }

    func remove(_ book: LibraryPath) async {
        let store = store, directory = directory
        let names = await Task.detached { () -> [String] in
            let names = store.fileNames(of: book)
            store.dropFiles(of: book)
            for n in names { try? FileManager.default.removeItem(at: directory.appending(path: n)) }
            return names
        }.value
        onDisk.subtract(names)
        bytes = await Task.detached { store.usage().values.reduce(0) { $0 + $1.bytes } }.value
        progress.send()
    }
}
