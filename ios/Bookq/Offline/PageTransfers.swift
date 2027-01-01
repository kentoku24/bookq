import Foundation

/// How one transfer ended.
struct PageTransferEnd: Sendable {
    /// What was given along with the request.
    var note: String
    /// nil: there was no answer.
    var status: Int?
    /// The body, for the receiver to put away or remove.
    var file: URL?
}

/// Pages the system fetches by itself, also while the app is suspended or
/// gone. What ended is told whenever the app runs next, by whichever
/// process.
@MainActor
protocol PageTransfers: AnyObject {
    var receiver: (any PageTransfersReceiver)? { get set }
    func start(_ request: URLRequest, note: String)
    /// Returns once every transfer has ended and that has been told.
    func cancelAll() async
}

@MainActor
protocol PageTransfersReceiver: AnyObject {
    func transfersEnded(_ ends: [PageTransferEnd])
    /// The system woke the app for its transfers and has told about them all.
    func transfersDelivered()
}

/// The app's one background `URLSession`: a process may have one of a name.
final class BackgroundTransfers: PageTransfers {
    weak var receiver: (any PageTransfersReceiver)?
    private let inbox = Inbox()
    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.background(withIdentifier: "dev.bookq.reader.pages")
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.httpMaximumConnectionsPerHost = 4
        // What is not here by morning can wait until the app is opened.
        config.timeoutIntervalForResource = 6 * 3600
        session = URLSession(configuration: config, delegate: inbox, delegateQueue: nil)
        inbox.isWaiting = { [weak self] in self?.empty() }
    }

    func start(_ request: URLRequest, note: String) {
        let task = session.downloadTask(with: request)
        task.taskDescription = note
        task.resume()
    }

    func cancelAll() async {
        for task in await session.allTasks { task.cancel() }
        // One that has its page already tells that before it is gone.
        for _ in 0..<40 {
            if await session.allTasks.isEmpty { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        while deliver() {}
    }

    /// In portions: a night's pages must not hold up the screen.
    private func empty() {
        if deliver() { DispatchQueue.main.async { self.empty() } }
    }

    /// Tells one portion. False when that was all.
    private func deliver() -> Bool {
        let (ends, isLast, hasMore) = inbox.take(50)
        if !ends.isEmpty { receiver?.transfersEnded(ends) }
        if isLast { receiver?.transfersDelivered() }
        return hasMore
    }
}

/// Takes what the session tells, on the session's own queue, and puts the
/// files aside: they are gone when its call returns.
private final class Inbox: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var ends: [PageTransferEnd] = []
    private var isComplete = false
    /// Somebody is on the way to `take`.
    private var isExpected = false
    @MainActor var isWaiting: () -> Void = {}

    /// The oldest ends, whether they are the last the system had to tell,
    /// and whether to come again.
    func take(_ most: Int) -> (ends: [PageTransferEnd], isLast: Bool, hasMore: Bool) {
        lock.withLock {
            let taken = Array(ends.prefix(most))
            ends.removeFirst(taken.count)
            isExpected = !ends.isEmpty
            let isLast = ends.isEmpty && isComplete
            if isLast { isComplete = false }
            return (taken, isLast, !ends.isEmpty)
        }
    }

    private func put(_ change: () -> Void) {
        let isNew = lock.withLock {
            change()
            defer { isExpected = true }
            return !isExpected
        }
        if isNew { DispatchQueue.main.async { self.isWaiting() } }
    }

    func urlSession(_ session: URLSession, downloadTask task: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("page-transfers",
                                                                     isDirectory: true)
        let aside = folder.appendingPathComponent(UUID().uuidString)
        try? files.createDirectory(at: folder, withIntermediateDirectories: true)
        let isAside = (try? files.moveItem(at: location, to: aside)) != nil
        let end = PageTransferEnd(note: task.taskDescription ?? "",
                                  status: (task.response as? HTTPURLResponse)?.statusCode,
                                  file: isAside ? aside : nil)
        put { ends.append(end) }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        put { isComplete = true }
    }
}
