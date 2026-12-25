import BookqCore
import Foundation

/// The works on the server and how far this reader is in them.
@MainActor
final class Library {
    /// As far as the reader goes: with what is known already of volumes that
    /// the server cannot read just now, and with the hidden ones while they
    /// are revealed.
    private(set) var works: [Work] = []
    /// What the server says.
    private var listed: [Work] = []
    private var closedFiles = ClosedFiles()
    /// The volumes whose pages were known on the device when the list came.
    private var here: Set<LibraryPath> = []
    /// The list has been read from disk or from the server at least once.
    private(set) var isLoaded = false
    /// The last attempt to reach the server failed.
    private(set) var isStale = false
    private(set) var readings: [LibraryPath: Reading]
    /// Hidden works are on the shelf too, and can be put back. Whoever has not
    /// asked for that never learns that there are any. Not kept: the app
    /// starts without it.
    private(set) var isRevealed = false
    private var hidden: [Work] = []
    private var hiddenRoots: Set<LibraryPath>
    /// The list has changed since the server said which folders are hidden.
    private var isUnsure = true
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
    /// What the server called the list in `listed`. The one on disk may lag
    /// behind, and must not speak for it.
    private var tag: String?
    private var again: Task<Void, Never>?
    private var failures = 0
    private var closed = false
    private var restoring: Task<Void, Never>?
    /// Asks whether files that could not be read are damaged for good.
    private var asking: Task<Void, Never>?
    /// The server answers again after it did not.
    var onReturn: (() -> Void)?

    init(store: Store, client: Client) {
        self.store = store
        self.client = client
        readings = store.readings()
        seen = store.seen()
        hiddenRoots = Set(store.value("hiddenRoots") ?? [LibraryPath]())
        restoring = Task {
            let (saved, tag, files, here) = await Task.detached {
                (store.value("works", as: [Work].self), store.value("worksTag", as: String.self),
                 store.value("closedFiles", as: ClosedFiles.self), Set(store.knownBooks()))
            }.value
            guard let saved else { return }
            closedFiles = files ?? ClosedFiles()
            self.here = here
            adopt(saved, tag)
        }
    }

    private func adopt(_ new: [Work], _ tag: String?) {
        listed = new
        self.tag = tag
        fill()
        isLoaded = true
        changed.send()
    }

    private func fill() {
        works = closedFiles.fill(listed) { b in
            here.contains(b.path) || b.parts.contains { readings[$0.path] != nil }
        } + hidden
        places = [:]
        for (i, w) in works.enumerated() { for b in w.books { places[b.path] = i } }
        cached = nil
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
                    // The one on disk may say more about some files.
                    await restored()
                    let store = store
                    here = await Task.detached { Set(store.knownBooks()) }.value
                    guard !closed else { return }
                    closedFiles.learn(from: listed, to: fresh)
                    isUnsure = true
                    adopt(fresh, tag)
                    let files = closedFiles
                    Task.detached { store.keepWorks(fresh, tag: tag, closed: files) }
                }
                await learnRoots()
                if isRevealed { try await learnHidden() }
                guard !closed else { return }
                failures = 0
                if isStale { isStale = false; changed.send(); onReturn?() }
                askAboutClosed()
            } catch {
                guard !closed else { return }
                if !isStale { isStale = true; changed.send() }
                tryAgain()
            }
        }
        refreshing = task
        await task.value
    }

    // MARK: Hidden works

    func reveal(_ on: Bool) {
        guard on != isRevealed else { return }
        isRevealed = on
        hidden = on ? store.value("hiddenWorks") ?? [] : []
        fill()
        changed.send()
        if on { Task { await refreshAfterChange() } }
    }

    private func learnHidden() async throws {
        let new = try await client.hiddenWorks().map(\.asHidden)
        // It may be over in the meantime.
        guard !closed, isRevealed, new != hidden else { return }
        hidden = new
        store.set("hiddenWorks", new)
        fill()
        changed.send()
    }

    private func learnRoots() async {
        guard isUnsure, let new = try? await client.hiddenRoots(), !closed else { return }
        isUnsure = false
        guard Set(new) != hiddenRoots else { return }
        hiddenRoots = Set(new)
        store.set("hiddenRoots", new)
        changed.send()
    }

    /// This volume is hidden, and nothing may show that it exists. One that is
    /// only gone from the library is not.
    func isConcealed(_ book: LibraryPath) -> Bool {
        !isRevealed && places[book] == nil && hiddenRoots.contains(book.root)
    }

    /// On the list a file that is damaged for good looks the same as one that
    /// is only out of reach. Asked for its pages, the server tells them apart.
    private func askAboutClosed() {
        let files = Set(works.lazy.flatMap(\.books).compactMap(\.closed))
        guard asking == nil, !files.isEmpty else { return }
        asking = Task {
            defer { asking = nil }
            let before = closedFiles
            var isOpen = false
            for f in files.sorted() where !Task.isCancelled {
                do {
                    guard case .new(let book, _) = try await client.book(f, etag: nil, wait: 0) else { continue }
                    // The list may lag behind.
                    isOpen = true
                    closedFiles.opened(book, in: listed)
                } catch Client.Failure.status(404) {
                    closedFiles.giveUp(f)
                } catch {
                    // It still cannot say.
                }
            }
            guard !closed else { return }
            if closedFiles != before {
                store.set("closedFiles", closedFiles)
                fill()
                changed.send()
            }
            if isOpen { await refreshAfterChange() }
        }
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
        asking?.cancel()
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
        // One of them may be in a volume that nobody had begun here.
        if !closedFiles.isEmpty { fill() }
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

extension Work {
    private static let hiddenMark = "hidden\0"

    /// Taken off the shelf for everyone. When only some volumes of a work are,
    /// there are two works of that name, and the server has one id for both.
    var isHidden: Bool { id.hasPrefix(Self.hiddenMark) }

    fileprivate var asHidden: Work {
        var w = self
        w.id = Self.hiddenMark + id
        return w
    }
}
