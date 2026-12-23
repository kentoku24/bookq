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
    private let monitor = NWPathMonitor()
    private var wasOnline = true

    init(credentials: Credentials) {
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
        library = Library(store: store, client: client)
        sync = Sync(store: store, client: client, library: library)
        originals = Originals(directory: home.appending(path: "pages"), store: store, client: client)
        covers = Covers(directory: home.appending(path: "covers"), client: client, originals: originals)
        previews = Previews(directory: home.appending(path: "previews"), client: client, originals: originals, covers: covers)

        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            let expensive = path.isExpensive, constrained = path.isConstrained
            Task { @MainActor in self?.network(online, expensive, constrained) }
        }
        monitor.start(queue: .main)
        library.onReturn = { [weak self] in
            self?.sync.comeForward()
            self?.originals.tryAgain()
        }
        library.changed.listen(self) { [weak self] in self?.keepOnDevice(after: 3) }
        keepOnDevice()
    }

    private func network(_ online: Bool, _ expensive: Bool, _ constrained: Bool) {
        originals.network(online: online, expensive: expensive, constrained: constrained)
        if online, !wasOnline {
            sync.comeForward()
            Task { await library.refresh() }
        }
        wasOnline = online
    }

    private var keeping: Task<Void, Never>?

    /// Volumes that are on the device without being asked for.
    var automatic: [LibraryPath] {
        let reading = library.shelf.reading.prefix(3)
        return reading.map(\.spot.book) + reading.compactMap { $0.work.book(after: $0.spot.book)?.path }
    }

    /// Fetch what is missing on the device: of the volumes being read, here or
    /// elsewhere, with the ones after them, and of those the reader asked for.
    func keepOnDevice(after seconds: Double = 0) {
        keeping?.cancel()
        keeping = Task {
            if seconds > 0 { try? await Task.sleep(for: .seconds(seconds)) }
            var wants: [Originals.Want] = []
            var seen: Set<LibraryPath> = []
            let store = store, named = await Task.detached { store.keptBooks() }.value
            for (path, urgency) in automatic.map({ ($0, Originals.Urgency.next) }) + named.map({ ($0, .kept) }) {
                guard !Task.isCancelled else { return }
                guard seen.insert(path).inserted else { continue }
                var book = await Task.detached { store.book(path).map { LoadedBook($0.book, trims: false) } }.value
                if book == nil, case .new(let b, let tag) = try? await client.book(path, etag: nil, wait: 0) {
                    book = await Task.detached {
                        store.keep(b, etag: b.complete ? tag : nil)
                        return LoadedBook(b, trims: false)
                    }.value
                }
                guard let book else { continue }
                previews.fetch(book)
                wants += book.refs.compactMap { $0 }.map { Originals.Want(ref: $0, urgency: urgency) }
            }
            if !Task.isCancelled { originals.keep(wants, named: Set(named)) }
        }
    }

    /// The app leaves the screen.
    func leave() {
        sync.leave()
        let app = UIApplication.shared
        var stay = UIBackgroundTaskIdentifier.invalid
        func go() {
            app.endBackgroundTask(stay)
            stay = .invalid
        }
        stay = app.beginBackgroundTask { go() }
        Task {
            await credentials.prolong()
            // Back already?
            if app.applicationState == .background { await originals.handOver() }
            go()
        }
    }

    func comeForward() {
        sync.comeForward()
        Task { await originals.takeBack() }
        Task { await library.refresh() }
    }

    func close() {
        Task { await Courier.shared.recall() }
        keeping?.cancel()
        monitor.cancel()
        sync.close()
        library.close()
        originals.close()
        client.cancelAll()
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
