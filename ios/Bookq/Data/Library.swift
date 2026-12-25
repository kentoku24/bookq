import BookqCore
import Foundation

/// The works on the server and how far this reader is in them.
@MainActor
final class Library {
    private(set) var works: [Work] = []
    /// The list has been read from disk or from the server at least once.
    private(set) var isLoaded = false
    /// The last attempt to reach the server failed.
    private(set) var isStale = false
    private(set) var readings: [LibraryPath: Reading]
    let changed = Signal()
    /// Positions arrived that another device wrote, newer than those here or
    /// not.
    let moved = Event<[Reading]>()
    let notesChanged = Signal()

    private let store: Store
    private let client: Client
    private var seen: [LibraryPath: Int]
    private var places: [LibraryPath: Int] = [:]
    private var cached: Shelf?
    private var refreshing: Task<Void, Never>?
    /// What the server called the list in `works`. The one on disk may lag
    /// behind, and must not speak for it.
    private var tag: String?
    private var again: Task<Void, Never>?
    private var failures = 0
    private var closed = false
    private var restoring: Task<Void, Never>?
    /// The server answers again after it did not.
    var onReturn: (() -> Void)?

    init(store: Store, client: Client) {
        self.store = store
        self.client = client
        readings = store.readings()
        seen = store.seen()
        restoring = Task {
            let (saved, tag) = await Task.detached {
                (store.value("works", as: [Work].self), store.value("worksTag", as: String.self))
            }.value
            if !isLoaded, let saved { adopt(saved, tag) }
        }
    }

    private func adopt(_ new: [Work], _ tag: String?) {
        works = new
        self.tag = tag
        places = [:]
        for (i, w) in new.enumerated() { for b in w.books { places[b.path] = i } }
        cached = nil
        isLoaded = true
        changed.send()
    }

    /// Returns once the list on disk has been read.
    func restored() async { await restoring?.value }

    func refresh() async {
        guard !closed else { return }
        if let refreshing { return await refreshing.value }
        let task = Task {
            defer { refreshing = nil }
            do {
                switch try await client.works(etag: tag) {
                case .same: break
                case .new(let fresh, let tag):
                    adopt(fresh, tag)
                    let store = store
                    Task.detached { store.keepWorks(fresh, tag: tag) }
                }
                failures = 0
                if isStale { isStale = false; changed.send(); onReturn?() }
            } catch {
                guard !closed else { return }
                if !isStale { isStale = true; changed.send() }
                tryAgain()
            }
        }
        refreshing = task
        await task.value
    }

    /// For whoever has just changed what the list shows. The fetch under way
    /// may have begun before that; the next one has not, and serves all who
    /// waited for it.
    func refreshAfterChange() async {
        await refreshing?.value
        await refresh()
    }

    /// The reader looks for books that were just put into the folders. The
    /// server goes through them only when it is told to. False when it did not.
    func lookForMore() async -> Bool {
        let done = (try? await client.rescan()) != nil
        await refreshAfterChange()
        return done
    }

    /// The network can be up while the server is out of reach (Tailscale off,
    /// the server restarting), and nothing announces its return.
    private func tryAgain() {
        failures += 1
        again?.cancel()
        again = Task { [weak self, failures] in
            try? await Task.sleep(for: .seconds(1 << min(failures, 3)))
            if !Task.isCancelled { await self?.refresh() }
        }
    }

    func close() {
        closed = true
        again?.cancel()
        refreshing?.cancel()
    }

    func work(with book: LibraryPath) -> Work? { places[book].map { works[$0] } }

    var shelf: Shelf {
        if let cached { return cached }
        let s = Shelf(works: works, readings: readings, resting: store.value("resting") ?? [:])
        cached = s
        return s
    }

    /// Take a work off the list of those being read, until it is read again.
    func rest(_ work: Work) {
        var resting: [String: Int] = store.value("resting") ?? [:]
        resting[work.id] = Clock.stamp()
        store.set("resting", resting)
        cached = nil
        changed.send()
    }

    // MARK: Positions

    /// On disk when this returns.
    func record(_ part: Part, page: Int) {
        let now = Clock.stamp(), before = readings[part.path]?.ts ?? 0
        let ts = before >= now && before - now < Clock.future ? before + 1 : now
        let r = Reading(part: part.path, page: page, total: part.pages, ts: ts)
        store.write(r)
        readings[r.part] = r
        cached = nil
    }

    /// `r` is about to go to the server; it is not news when it comes back.
    /// Returns the time up to which this part was known before.
    func sending(_ r: Reading) -> Int {
        let before = seen[r.part] ?? 0
        seen[r.part] = max(before, r.ts)
        store.markSeen(r)
        return before
    }

    /// The server would not have `r`. What others write before the time it
    /// bears is still news.
    func refused(_ r: Reading, seenBefore before: Int) {
        guard seen[r.part] == r.ts else { return }
        seen[r.part] = before
        store.setSeen(r.part, before)
    }

    func adopt(_ incoming: [Reading]) {
        let news = incoming.filter { $0.ts > seen[$0.part] ?? 0 && $0 != readings[$0.part] }
        guard !news.isEmpty else { return }
        for r in news {
            seen[r.part] = r.ts
            if r.ts > readings[r.part]?.ts ?? 0 { readings[r.part] = r }
        }
        let store = store
        Task.detached { store.adopt(news) }
        cached = nil
        moved.send(news)
        changed.send()
    }

    // MARK: Bookmarks and corrected pairs

    private func key(_ kind: String, _ file: LibraryPath) -> String { "\(kind)/\(file.raw)" }

    /// Pages of `book` with a note of this kind, and its value.
    private func notes(_ kind: String, _ book: Book) -> [Int: String] {
        var out: [Int: String] = [:]
        var start = 0
        for p in book.parts {
            let prefix = "\(kind)/\(p.path.raw)/"
            let found = store.notes(prefix: prefix)
            if !found.isEmpty {
                var at: [LibraryPath: Int] = [:]
                for i in start..<min(start + p.pages, book.pages.count) {
                    at[LibraryPath(book.pages[i].name)] = i
                }
                for n in found {
                    if let i = at[LibraryPath(String(n.key.dropFirst(prefix.count)))], let v = n.value { out[i] = v }
                }
            }
            start += p.pages
        }
        return out
    }

    func marks(in book: Book) -> Set<Int> { Set(notes("mark", book).keys) }

    func setMark(_ on: Bool, _ page: Int, in book: Book) {
        guard let file = book.file(page) else { return }
        store.write(key("mark", file), on ? "{}" : nil)
        notesChanged.send()
    }

    func pins(in book: Book) -> [Int: Pin] {
        notes("pin", book).compactMapValues { $0 == "\"together\"" ? .together : $0 == "\"apart\"" ? .apart : nil }
    }

    func setPins(_ set: [Int: Pin], clear: [Int], in book: Book) {
        for (i, p) in set {
            guard let file = book.file(i) else { continue }
            store.write(key("pin", file), p == .together ? "\"together\"" : "\"apart\"")
        }
        for i in clear {
            guard let file = book.file(i) else { continue }
            store.write(key("pin", file), nil)
        }
        notesChanged.send()
    }
}
