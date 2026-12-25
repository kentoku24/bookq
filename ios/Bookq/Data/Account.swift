import BookqCore
import CryptoKit
import Foundation
import Network
import UIKit

/// Everything that belongs to one person on one server. Switching replaces it
/// whole, so nothing begun for the old one can write into the new one.
@MainActor
final class Account {
    let server: URL
    let credentials: Credentials
    let client: Client
    let store: Store
    let library: Library
    let sync: Sync
    let originals: Originals
    let previews: Previews
    let covers: Covers
    /// The other device, when two show one book.
    let pair: PairStore
    private let monitor = NWPathMonitor()
    private var wasOnline = true
    private var closed = false

    init(credentials: Credentials, line: @escaping () -> any PairTransporting = { PairSocket() }) {
        self.credentials = credentials
        server = credentials.server
        client = Client(server: server, bearer: credentials.bearer) { [weak credentials] in
            await credentials?.renew()
        }
        let who = "\(server.absoluteString)|\(credentials.email ?? "")"
        var home = URL.applicationSupportDirectory.appending(path: "accounts/\(Digest.of(who))")
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? home.setResourceValues(values)

        store = Store(directory: home)
        Leftovers.takePositions(from: .standard, server: server, email: credentials.email, into: store)
        library = Library(store: store, client: client)
        sync = Sync(store: store, client: client, library: library)
        let small = home.appending(path: "previews")
        originals = Originals(directory: home.appending(path: "pages"), previews: small, store: store, client: client)
        covers = Covers(directory: home.appending(path: "covers"), client: client, originals: originals)
        previews = Previews(directory: small, store: store, client: client, originals: originals, covers: covers)
        pair = PairStore(url: Self.pairing(at: server), token: { [weak credentials] in
            // The line outlives the token, but does not begin without one.
            _ = await credentials?.prolong()
            return credentials?.bearer.token
        }, transport: line, load: { [store] in store.value("pair") }, save: { [store] in store.set("pair", $0) })
        pair.isConcealed = { [library] in library.isBarred($0) }
        pair.firstPage = { [weak self] in
            guard let self, let last = library.shelf.reading.first else { return nil }
            return await reference(to: last.spot)
        }

        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            let expensive = path.isExpensive, constrained = path.isConstrained
            Task { @MainActor in self?.network(online, expensive, constrained) }
        }
        monitor.start(queue: .main)
        library.onReturn = { [weak self] in
            self?.sync.comeForward()
            self?.originals.tryAgain()
            self?.keepOnDevice(after: 1)
        }
        library.changed.listen(self) { [weak self] in self?.keepOnDevice(after: 3) }
        keepOnDevice()
    }

    private static func pairing(at server: URL) -> URL {
        var c = URLComponents(url: server.appending(path: "ws/reader-sync"), resolvingAgainstBaseURL: false)!
        c.scheme = c.scheme == "http" ? "ws" : "wss"
        return c.url!
    }

    private func network(_ online: Bool, _ expensive: Bool, _ constrained: Bool) {
        originals.network(online: online, expensive: expensive, constrained: constrained)
        if online, !wasOnline {
            sync.comeForward()
            pair.hurry()
            Task { await library.refresh() }
            keepOnDevice(after: 1)
        }
        wasOnline = online
    }

    private var keeping: Task<Void, Never>?
    /// What should be on the device is still being looked up at the server.
    private var isListing = false

    /// Volumes that are on the device without being asked for.
    var automatic: [LibraryPath] {
        let reading = library.shelf.reading.prefix(3)
        return reading.map(\.spot.book) + reading.compactMap { $0.work.book(after: $0.spot.book)?.path }
    }

    /// The reader wants these volumes on the device, or no longer.
    func keep(_ books: [LibraryPath], _ on: Bool) async {
        keeping?.cancel()
        let store = store, stay = Set(automatic)
        await Task.detached { for b in books { store.setKept(b, on) } }.value
        if !on {
            for b in books where !stay.contains(b) {
                previews.drop(b)
                await originals.drop(b)
            }
        }
        keepOnDevice()
    }

    /// The open book was closed. It fetched its own pages until now, and what
    /// is being read may be another work than before.
    func putDown() {
        if var o = open { o.reading = false; open = o }
        keepOnDevice()
    }

    /// Bytes of every picture on the device, however small.
    func used() async -> Int {
        let store = store
        return await Task.detached { store.sizes().values.reduce(0, +) }.value + covers.size()
    }

    /// Fetch what is missing on the device: of the volumes being read, here or
    /// elsewhere, with the ones after them, and of those the reader asked for.
    func keepOnDevice(after seconds: Double = 0) {
        guard !closed else { return }
        keeping?.cancel()
        isListing = true
        keeping = Task {
            if seconds > 0 { try? await Task.sleep(for: .seconds(seconds)) }
            guard !Task.isCancelled else { return }
            let failed = await list()
            guard !Task.isCancelled else { return }
            await measure()
            guard !Task.isCancelled else { return }
            isListing = false
            if failed || !unmeasured.isEmpty { keepOnDevice(after: 60) }
        }
    }

    /// Volumes on the device that the server had not looked at in full.
    private var unmeasured: [LibraryPath] = []

    /// True when something could not be found out and is worth another try.
    private func list() async -> Bool {
        // Before that nobody seems to be reading anything.
        await library.restored()
        let store = store, named = await Task.detached { store.keptBooks() }.value
        var seen: Set<LibraryPath> = []
        let all = (automatic.map { ($0, Originals.Urgency.next) } + named.map { ($0, .kept) })
            .filter { seen.insert($0.0).inserted }
        var books: [LibraryPath: LoadedBook] = [:]
        func tell() {
            guard !Task.isCancelled else { return }
            originals.keep(all.flatMap { path, urgency in
                (books[path]?.refs ?? []).compactMap { $0 }.map { Originals.Want(ref: $0, urgency: urgency) }
            }, named: Set(named))
        }
        for (path, _) in all {
            books[path] = await Task.detached { store.book(path).map { LoadedBook($0.book, trims: false) } }.value
        }
        tell()
        // Some may have landed after their volume had changed.
        for (path, _) in all where books[path] != nil { await originals.tidy(path) }
        var failed = false
        unmeasured = []
        for (path, _) in all {
            guard !Task.isCancelled else { return true }
            let pages = library.work(with: path)?.books.first { $0.path == path }?.pages
            var etag: String?
            if let b = books[path], b.book.complete, pages == nil || pages == b.count {
                guard b.book.lacksSizes else {
                    previews.fetch(b)
                    continue
                }
                // The server could not read some of them. Perhaps it can now.
                etag = await Task.detached { store.book(path)?.etag }.value
            }
            do {
                if case .new(let b, let tag) = try await client.book(path, etag: etag, wait: 0) {
                    let fresh = await Task.detached {
                        LoadedBook(store.take(b, etag: b.complete ? tag : nil), trims: false)
                    }.value
                    let had = books.updateValue(fresh, forKey: path)
                    if had?.stamp != fresh.stamp {
                        tell()
                        await originals.tidy(path)
                    }
                    if !b.complete { unmeasured.append(path) }
                }
            } catch Client.Failure.status(404) {
                // It is not in the library any more; what is here stays.
            } catch {
                // Nothing is missing of one that was only asked about again.
                if etag == nil { failed = true }
            }
            if let b = books[path] { previews.fetch(b) }
        }
        return failed
    }

    /// Sizes and hints of all pages have to be here before the volume is
    /// opened out of reach of the server.
    private func measure() async {
        let store = store, app = UIApplication.shared
        for path in unmeasured {
            for _ in 0..<(isAway ? 3 : 10) where !Task.isCancelled && app.backgroundTimeRemaining > 12 {
                guard case .new(let b, let tag) = try? await client.book(path, etag: nil, wait: isAway ? 5000 : 25000) else { break }
                let fresh = await Task.detached {
                    LoadedBook(store.take(b, etag: b.complete ? tag : nil), trims: false)
                }.value
                guard b.complete else { continue }
                unmeasured.removeAll { $0 == path }
                previews.fetch(fresh)
                break
            }
        }
    }

    // MARK: Away from the screen

    private var isAway = false
    /// Counts comings and goings.
    private var trip = 0
    private var rounds = 0

    /// The app leaves the screen. It may go on for about half a minute, and
    /// what it fetches in that time comes sooner than what the system fetches
    /// for it. The system gets the rest.
    func leave() {
        sync.leave()
        pair.active(false)
        isAway = true
        trip += 1
        rounds = 0
        let app = UIApplication.shared, mine = trip
        var stay = UIBackgroundTaskIdentifier.invalid
        func go() {
            app.endBackgroundTask(stay)
            stay = .invalid
        }
        stay = app.beginBackgroundTask { go() }
        Courier.shared.whenDone = { [weak self] in await self?.goOn() }
        Task {
            let isWelcome = await credentials.prolong()
            while trip == mine, isListing || originals.isFetching, app.backgroundTimeRemaining > 10 {
                try? await Task.sleep(for: .milliseconds(500))
            }
            if trip == mine, isWelcome { await originals.handOver() }
            go()
        }
    }

    /// Everything that was handed over has come, or was refused because the
    /// sign-in ran out on the way.
    private func goOn() async {
        guard isAway, rounds < 6 else { return }
        rounds += 1
        let mine = trip
        await originals.look()
        guard await credentials.prolong(), trip == mine else { return }
        await originals.handOver()
        if trip == mine { await measure() }
    }

    func comeForward() {
        isAway = false
        trip += 1
        sync.comeForward()
        pair.active(true)
        Task { await originals.takeBack() }
        Task { await library.refresh() }
        // Whatever was cut short while away.
        keepOnDevice(after: 2)
    }

    func close() {
        closed = true
        trip += 1
        Task { await Courier.shared.recall() }
        keeping?.cancel()
        monitor.cancel()
        sync.close()
        pair.close()
        library.close()
        previews.close()
        covers.close()
        originals.close()
        client.cancelAll()
    }

    /// Why a page is not there yet, once it is worth a word.
    func excuse(for page: PageRef?, late: Bool) -> String? {
        if let page, originals.isMissing(page) { return "このページは読み込めませんでした" }
        if !originals.isOnline { return "圏外です。このページはまだ端末にありません" }
        if library.isStale || page.map(originals.isStuck) == true { return "サーバーにつながりません。このページはまだ端末にありません" }
        return late ? "ページが届くのを待っています" : nil
    }

    // MARK: Where to start next time

    struct Open: Codable {
        var spot: Spot
        var back: Spot?
        /// The reader was open, rather than the shelf.
        var reading: Bool
        /// The newest record of this work that the reader had seen the
        /// effect of.
        var stamp = 0
    }

    var open: Open? {
        get { store.value("open") }
        set { store.set("open", newValue) }
    }

    /// The book that was in front when the app ended. Not one that was hidden:
    /// the app starts as if there were none.
    var unfinished: (open: Open, work: Work)? {
        guard let o = open, o.reading, let work = openWork, work.index(of: o.spot.book) != nil,
              !library.isConcealed(o.spot.book) else { return nil }
        return (o, work)
    }

    /// The work being read, kept apart from the library so that the book can
    /// be on screen before the library has been read from disk.
    var openWork: Work? {
        get { store.value("openWork") }
        set { store.set("openWork", newValue) }
    }
}

enum Digest {
    static func of(_ text: String) -> String {
        Insecure.SHA1.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
