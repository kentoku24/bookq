import BookqCore
import CryptoKit
import Foundation
import Network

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
        previews = Previews(directory: home.appending(path: "previews"), client: client)
        covers = Covers(directory: home.appending(path: "covers"), client: client)

        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            let expensive = path.isExpensive, constrained = path.isConstrained
            Task { @MainActor in self?.network(online, expensive, constrained) }
        }
        monitor.start(queue: .main)
        library.onReturn = { [weak self] in self?.sync.comeForward() }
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

    /// Fetch what is missing of the volumes the reader wants on the device.
    func keepOnDevice() {
        keeping?.cancel()
        keeping = Task {
            var wants: [Originals.Want] = []
            for path in store.keptBooks() {
                var book = store.book(path)?.book
                if book == nil, case .new(let b, let tag) = try? await client.book(path, etag: nil, wait: 0) {
                    store.keep(b, etag: b.complete ? tag : nil)
                    book = b
                }
                if Task.isCancelled { return }
                guard let book else { continue }
                let loaded = LoadedBook(book, trims: false)
                previews.fetch(loaded)
                wants += loaded.refs.compactMap { $0 }.map { Originals.Want(ref: $0, urgency: .kept) }
            }
            originals.keep(wants)
        }
    }

    func close() {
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
