import BookqCore
import Combine
import CryptoKit
import Foundation
import os

/// A leaf's volume with what the server measured on its pages, and where
/// in it the leaf lies.
struct LeafFacts: Sendable {
    let leaf: String
    let book: BookFacts
    /// The leaf's pages, as a range of `book.pages`.
    let range: Range<Int>

    /// nil when the volume no longer has the leaf.
    init?(leaf: String, book: BookFacts) {
        guard let range = book.range(ofLeaf: leaf) else { return nil }
        self.leaf = leaf
        self.book = book
        self.range = range
    }

    /// What is known about the leaf's page `name` (compared by bytes).
    func page(named name: String) -> PageFacts? {
        book.page(ofLeaf: leaf, name: name)
    }
}

/// `/api/v1/book` facts for the leaves the app opens, kept on the device
/// per server and account.
///
/// Nothing waits for them: pages show, turn and are remembered without.
/// `facts(for:)` answers from the kept copy at once and never sends a
/// request; `open(_:onScreen:)` … `close(_:)` brackets a reader's use of a
/// leaf, and only in between is the server asked — again and again until
/// it has measured every page. `changes` tells when a volume's kept copy
/// was replaced.
@MainActor
final class BookFactsStore {
    /// `path` of a volume (`BookFacts.path`) whose facts were replaced.
    let changes = PassthroughSubject<String, Never>()

    /// How long the server may hold an answer while it measures the volume
    /// on screen.
    static let onScreenWait = 25_000
    /// Between two questions about a volume that is not on screen.
    static let pause: TimeInterval = 2
    static let firstRetry: TimeInterval = 1
    static let longestRetry: TimeInterval = 30

    private let apiProvider: () -> BookqAPI?
    private let scopeProvider: () -> String
    /// 全表示モード: only then are hidden volumes looked up.
    private let showAll: () -> Bool
    /// Injectable for tests; must throw when its task is cancelled.
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let root: URL

    /// What this scope's directory holds, read once per scope.
    private struct Shelf {
        var scope: String
        /// Leaf → `path` of its volume, for every kept volume.
        var books: ServerPathMap<String>
        /// The regular `/api/v1/works` list, for when it cannot be read.
        /// The hidden list is never written to the device.
        var listing: WorksListing?
        /// The server's tag for `listing`, when this run fetched it.
        var listingTag: String?
    }
    private var shelf: Shelf?
    /// Kept volumes already read from disk.
    private var loaded: ServerPathMap<Kept> = [:]

    /// One volume's file.
    private struct Kept: Codable {
        var etag: String?
        var facts: BookFacts
    }

    /// A leaf some reader has open.
    private struct Open {
        var count = 0
        var onScreen = false
        /// Its volume, once known.
        var book: String?
        var finding: Task<Void, Never>?
    }
    private var opened: ServerPathMap<Open> = [:]
    /// Volumes being asked about. An entry stays after its task ended, so
    /// that a volume is asked about once per opening.
    private var asking: ServerPathMap<Task<Void, Never>> = [:]
    /// Tasks of a scope the app has left must not write into the new one.
    private var epoch = 0

    init(apiProvider: @escaping () -> BookqAPI?,
         scopeProvider: @escaping () -> String,
         showAll: @escaping () -> Bool = { false },
         root: URL? = nil,
         sleep: @escaping @Sendable (TimeInterval) async throws -> Void = {
             try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000))
         }) {
        self.apiProvider = apiProvider
        self.scopeProvider = scopeProvider
        self.showAll = showAll
        self.root = root ?? Self.defaultRoot
        self.sleep = sleep
    }

    nonisolated static var defaultRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("book-facts", isDirectory: true)
    }

    // MARK: - Kept facts

    /// The kept facts of the volume `leaf` lies in; nil without a copy.
    /// Never sends a request.
    func facts(for leaf: String) -> LeafFacts? {
        guard let book = bookPath(ofLeaf: leaf), let kept = kept(book) else { return nil }
        return LeafFacts(leaf: leaf, book: kept.facts)
    }

    /// `path` of the volume `leaf` lies in, as far as the device knows from
    /// the kept volumes. Never sends a request.
    func bookPath(ofLeaf leaf: String) -> String? {
        currentShelf().books[leaf]
    }

    // MARK: - Asking

    /// A reader opened `leaf`: ask about its volume until every page is
    /// measured, or until the last `close`. Of the volumes that are open the
    /// one on screen is measured first.
    func open(_ leaf: String, onScreen: Bool) {
        var entry = opened[leaf] ?? Open()
        entry.count += 1
        entry.onScreen = entry.onScreen || onScreen
        opened[leaf] = entry
        if entry.count == 1 { find(leaf) }
    }

    /// Moves the "on screen" mark as the reader crosses into another leaf.
    func setOnScreen(_ onScreen: Bool, for leaf: String) {
        opened[leaf]?.onScreen = onScreen
    }

    /// Balances one `open`. The volume's requests stop with the last of its
    /// leaves; opening one of them later asks again.
    func close(_ leaf: String) {
        guard var entry = opened[leaf] else { return }
        entry.count -= 1
        guard entry.count <= 0 else {
            opened[leaf] = entry
            return
        }
        entry.finding?.cancel()
        opened.removeValue(forKey: leaf)
        if let book = entry.book, !isOpen(book) {
            asking.removeValue(forKey: book)?.cancel()
        }
    }

    /// Server or account switched: nothing of the old scope is shown or
    /// asked about any more. What readers still have open is asked of the
    /// new one.
    func scopeChanged() {
        _ = currentShelf()
    }

    /// Whether a task that began in `epoch` may still act — also when the
    /// scope moved on and nobody has said so yet.
    private func isCurrent(_ epoch: Int) -> Bool {
        _ = currentShelf()
        return self.epoch == epoch && !Task.isCancelled
    }

    private func isOpen(_ book: String) -> Bool {
        opened.contains { $0.value.book.map { ServerPath.same($0, book) } ?? false }
    }

    private func isOnScreen(_ book: String) -> Bool {
        opened.contains {
            $0.value.onScreen && ($0.value.book.map { ServerPath.same($0, book) } ?? false)
        }
    }

    /// Finds `leaf`'s volume in `/api/v1/works`, then asks about it.
    private func find(_ leaf: String) {
        _ = currentShelf()
        let epoch = epoch
        opened[leaf]?.finding = Task { [weak self] in
            var retry = Self.firstRetry
            while !Task.isCancelled {
                guard let self, self.isCurrent(epoch) else { return }
                do {
                    let place = try await self.place(of: leaf, epoch: epoch)
                    guard let place, self.isCurrent(epoch) else { return }
                    self.opened[leaf]?.book = place.book
                    self.ask(place.book)
                    return
                } catch {
                    guard await self.pauses(retry) else { return }
                    retry = min(retry * 2, Self.longestRetry)
                }
            }
        }
    }

    /// nil: the library has no such volume. Throws when that is not known.
    private func place(of leaf: String, epoch: Int) async throws -> WorksListing.Place? {
        guard let api = apiProvider() else { throw APIError.protocolError }
        let listing: WorksListing
        do {
            listing = try await api.works()
            if isCurrent(epoch) { keep(listing, tag: api.worksETag()) }
        } catch {
            guard isCurrent(epoch),
                  let place = currentShelf().listing?.place(ofLeaf: leaf) else { throw error }
            return place
        }
        if let place = listing.place(ofLeaf: leaf) { return place }
        guard showAll() else { return nil }
        return try await api.works(hiddenOnly: true).place(ofLeaf: leaf)
    }

    private func ask(_ book: String) {
        guard asking[book] == nil else { return }
        let epoch = epoch
        asking[book] = Task { [weak self] in
            var retry = Self.firstRetry
            var asked = false
            while !Task.isCancelled {
                guard let self, self.isCurrent(epoch) else { return }
                guard let api = self.apiProvider() else {
                    guard await self.pauses(retry) else { return }
                    continue
                }
                // The first answer comes at once with what is known; only
                // then is the server asked to finish.
                let waits = asked && self.isOnScreen(book)
                let kept = self.kept(book)
                let sent = ContinuousClock.now
                do {
                    let result = try await api.bookFacts(
                        path: book, etag: kept?.etag, wait: waits ? Self.onScreenWait : nil)
                    guard self.isCurrent(epoch) else { return }
                    retry = Self.firstRetry
                    asked = true
                    if self.take(result, for: book) { return }
                    if !self.isOnScreen(book) {
                        guard await self.pauses(Self.pause) else { return }
                    } else if waits, sent.duration(to: .now) < .seconds(1) {
                        // It was asked to hold the answer and did not: do
                        // not hammer it.
                        guard await self.pauses(Self.firstRetry) else { return }
                    }
                } catch APIError.status(404) {
                    // Gone. The kept copy, if any, stays in use, and the
                    // next opening asks again.
                    return
                } catch {
                    guard self.isCurrent(epoch), await self.pauses(retry) else { return }
                    retry = min(retry * 2, Self.longestRetry)
                }
            }
        }
    }

    /// False when the task was cancelled meanwhile.
    private func pauses(_ seconds: TimeInterval) async -> Bool {
        do { try await sleep(seconds) } catch { return false }
        return !Task.isCancelled
    }

    /// Adopts one answer. True when there is nothing left to ask.
    private func take(_ result: BookFactsResult, for book: String) -> Bool {
        let old = kept(book)
        guard case .facts(let new, let etag) = result else {
            return old?.facts.complete ?? true
        }
        if let old, old.facts.complete, !new.complete, new.hasPages(of: old.facts) {
            // The server lost its measurements and starts over; the device
            // still has them, for the very same files.
            return true
        }
        let facts = old.map { new.keepingSizes(of: $0.facts) } ?? new
        keep(Kept(etag: etag, facts: facts), for: book)
        changes.send(book)
        return new.complete
    }

    // MARK: - Files

    private static let log = Logger(subsystem: "dev.bookq.reader", category: "book-facts")

    private func directory(scope: String) -> URL {
        root.appendingPathComponent(Self.fileName(scope), isDirectory: true)
    }

    /// Any string as a file name of fixed length, distinct by its bytes.
    nonisolated static func fileName(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func currentShelf() -> Shelf {
        let scope = scopeProvider()
        if let shelf, shelf.scope == scope { return shelf }
        let isSwitch = shelf != nil
        let dir = directory(scope: scope)
        var books: ServerPathMap<String> = [:]
        // Arrays of pairs, not a dictionary: JSON keys would come back
        // folded by `String` equality.
        if let data = try? Data(contentsOf: dir.appendingPathComponent("leaves.json")),
           let pairs = try? JSONDecoder().decode([[String]].self, from: data) {
            for pair in pairs where pair.count == 2 { books[pair[0]] = pair[1] }
        }
        let listing = (try? Data(contentsOf: dir.appendingPathComponent("works.json")))
            .flatMap { try? JSONDecoder().decode(WorksListing.self, from: $0) }
        let read = Shelf(scope: scope, books: books, listing: listing)
        shelf = read
        if isSwitch { startOver() }
        return read
    }

    /// Drops everything that belonged to the scope the app has left.
    private func startOver() {
        loaded = [:]
        epoch += 1
        for (_, task) in asking { task.cancel() }
        asking = [:]
        for (leaf, entry) in opened {
            entry.finding?.cancel()
            opened[leaf]?.book = nil
            find(leaf)
        }
    }

    private func kept(_ book: String) -> Kept? {
        let scope = currentShelf().scope
        if let hit = loaded[book] { return hit }
        let url = directory(scope: scope).appendingPathComponent(Self.fileName(book) + ".json")
        guard let data = try? Data(contentsOf: url),
              let read = try? JSONDecoder().decode(Kept.self, from: data) else { return nil }
        loaded[book] = read
        return read
    }

    private func keep(_ new: Kept, for book: String) {
        var shelf = currentShelf()
        loaded[book] = new
        let leaves = new.facts.parts.isEmpty ? [new.facts.path] : new.facts.parts.map(\.path)
        // A chapter the volume no longer has must not lead to it.
        for (leaf, path) in shelf.books where ServerPath.same(path, book) {
            shelf.books.removeValue(forKey: leaf)
        }
        for leaf in leaves { shelf.books[leaf] = book }
        self.shelf = shelf
        write(new, to: Self.fileName(book) + ".json", scope: shelf.scope)
        write(shelf.books.map { [$0.key, $0.value] }, to: "leaves.json", scope: shelf.scope)
    }

    private func keep(_ listing: WorksListing, tag: String?) {
        var shelf = currentShelf()
        // Asked at every opening; it rarely changes.
        if let tag, shelf.listingTag == tag { return }
        shelf.listing = listing
        shelf.listingTag = tag
        self.shelf = shelf
        write(listing, to: "works.json", scope: shelf.scope)
    }

    private func write(_ value: some Encodable, to name: String, scope: String) {
        do {
            var dir = directory(scope: scope)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            // Derived from the server, and it can be fetched again.
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? dir.setResourceValues(values)
            try JSONEncoder().encode(value)
                .write(to: dir.appendingPathComponent(name), options: .atomic)
        } catch {
            Self.log.error("cannot keep \(name, privacy: .public): \(error)")
        }
    }
}
