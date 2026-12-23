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
    private var again: Task<Void, Never>?
    private var failures = 0
    /// The server answers again after it did not.
    var onReturn: (() -> Void)?

    init(store: Store, client: Client) {
        self.store = store
        self.client = client
        readings = store.readings()
        seen = store.seen()
        Task {
            let saved = await Task.detached { store.value("works", as: [Work].self) }.value
            if !isLoaded, let saved { adopt(saved) }
        }
    }

    private func adopt(_ new: [Work]) {
        works = new
        places = [:]
        for (i, w) in new.enumerated() { for b in w.books { places[b.path] = i } }
        cached = nil
        isLoaded = true
        changed.send()
    }

    func refresh() async {
        if let refreshing { return await refreshing.value }
        let task = Task {
            do {
                let etag: String? = isLoaded ? store.value("worksTag") : nil
                switch try await client.works(etag: etag) {
                case .same: break
                case .new(let fresh, let tag):
                    adopt(fresh)
                    let store = store
                    Task.detached {
                        store.set("worksTag", String?.none)
                        store.set("works", fresh)
                        store.set("worksTag", tag)
                    }
                }
                failures = 0
                if isStale { isStale = false; changed.send(); onReturn?() }
            } catch {
                if !isStale { isStale = true; changed.send() }
                tryAgain()
            }
        }
        refreshing = task
        await task.value
        refreshing = nil
    }

    /// The network can be up while the server is out of reach (Tailscale off,
    /// the server restarting), and nothing announces its return.
    private func tryAgain() {
        failures += 1
        again?.cancel()
        again = Task { [weak self, failures] in
            try? await Task.sleep(for: .seconds(min(30, 1 << min(failures, 5))))
            if !Task.isCancelled { await self?.refresh() }
        }
    }

    func close() { again?.cancel(); refreshing?.cancel() }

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
    func sending(_ r: Reading) {
        seen[r.part] = max(seen[r.part] ?? 0, r.ts)
        store.markSeen(r)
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
