import BookqCore
import Foundation

/// Goes on fetching pages after the app has left the screen.
///
/// The system does the work, even while the app is suspended or gone; this
/// tells it what to fetch and puts each file where `Originals` looks for it.
/// It serves one account at a time.
final class Courier: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = Courier()

    /// Where a file belongs, carried along with the transfer: this may be
    /// another process than the one that asked.
    private struct Slip: Codable {
        var home: String
        var name: String
        var book: LibraryPath
    }

    struct Parcel: Sendable {
        var request: URLRequest
        var name: String
        var book: LibraryPath
    }

    /// A page has come, for whoever has this account open.
    @MainActor static let landed = Event<(home: String, name: String)>()
    /// Everything that was asked for has come or failed; the app may run for
    /// a moment.
    @MainActor var whenDone: (() async -> Void)?

    private let lock = NSLock()
    /// Changes with every recall.
    private var turn = 0
    private var stores: [String: Store] = [:]
    private var done: (@Sendable () -> Void)?
    private var session: URLSession!

    private override init() {
        super.init()
        let c = URLSessionConfiguration.background(withIdentifier: "dev.bookq.reader.pages")
        c.httpCookieStorage = nil
        c.urlCache = nil
        c.isDiscretionary = false
        c.sessionSendsLaunchEvents = true
        c.httpMaximumConnectionsPerHost = 4
        // What is not here by morning can wait until the app is opened.
        c.timeoutIntervalForResource = 6 * 3600
        session = URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }

    var now: Int { lock.withLock { turn } }

    /// `home`: the account's folder. Stops when the app has taken over again
    /// since `turn`.
    func send(_ parcels: [Parcel], home: URL, turn mine: Int) {
        for p in parcels {
            let slip = Slip(home: home.lastPathComponent, name: p.name, book: p.book)
            guard let data = try? JSONEncoder().encode(slip) else { continue }
            let sent = lock.withLock { () -> Bool in
                guard turn == mine else { return false }
                let t = session.downloadTask(with: p.request)
                t.taskDescription = String(decoding: data, as: UTF8.self)
                t.resume()
                return true
            }
            if !sent { return }
        }
    }

    /// The app takes over again.
    @MainActor func recall() async {
        let mine = lock.withLock { () -> Int in
            turn += 1
            return turn
        }
        let all = await session.allTasks
        if now == mine { for t in all { t.cancel() } }
    }

    /// The app was woken because everything has arrived.
    func woken(_ completion: @escaping @Sendable () -> Void) { lock.withLock { done = completion } }

    private func store(_ home: String) -> Store {
        lock.withLock {
            if let s = stores[home] { return s }
            let s = Store(directory: .applicationSupportDirectory.appending(path: "accounts/\(home)"))
            stores[home] = s
            return s
        }
    }

    func urlSession(_ session: URLSession, downloadTask t: URLSessionDownloadTask, didFinishDownloadingTo temp: URL) {
        guard (t.response as? HTTPURLResponse)?.statusCode == 200,
              let slip = try? JSONDecoder().decode(Slip.self, from: Data((t.taskDescription ?? "").utf8)) else { return }
        let home = URL.applicationSupportDirectory.appending(path: "accounts/\(slip.home)")
        let target = home.appending(path: "pages/\(slip.name)")
        let files = FileManager.default
        // The account may have been removed in the meantime.
        guard files.fileExists(atPath: home.path(percentEncoded: false)),
              let size = try? temp.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 else { return }
        try? files.removeItem(at: target)
        guard (try? files.moveItem(at: temp, to: target)) != nil else { return }
        store(slip.home).addFile(slip.name, book: slip.book, bytes: size)
        Task { @MainActor in Self.landed.send((slip.home, slip.name)) }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let done = lock.withLock { () -> (@Sendable () -> Void)? in
            defer { self.done = nil }
            return self.done
        }
        guard let done else { return }
        Task { @MainActor in
            await whenDone?()
            done()
        }
    }
}
