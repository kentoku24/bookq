import BookqCore
import Combine
import Foundation

/// Reads `/api/v1/works` and `/api/v1/book` for the reader and keeps the
/// answers per server+account on disk. It resolves an opened leaf to its
/// volume and the page's facts (dimensions, trim, lean/join, cuts).
///
/// A missing answer never blocks the reader: callers get nil or a cached
/// clue, while this store retries incomplete volumes and transient failures
/// while the book remains open.
@MainActor
final class BookFactsStore: ObservableObject {
    struct Clue: Equatable {
        var volumePath: String
        var partPath: String
        /// First page of the chapter inside the volume (from the book's own
        /// `parts`, never the shelf's possibly stale list).
        var start: Int
        /// Page index inside the volume.
        var index: Int
        var page: PageFacts
        var complete: Bool
    }

    nonisolated static let storagePrefix = "bookq_book_facts_v1"
    nonisolated static func storageKey(scope: String) -> String {
        "\(storagePrefix):\(scope)"
    }

    private struct CachedBook: Codable {
        var path: String
        var facts: BookFacts
        var etag: String?
    }

    private struct Persisted: Codable {
        var works: WorksListing?
        var worksETag: String?
        var hiddenWorks: WorksListing?
        var hiddenETag: String?
        var books: [CachedBook] = []
    }

    private let apiProvider: () -> BookqAPI?
    private let scopeProvider: () -> String
    private let showAll: () -> Bool
    private let defaults: UserDefaults
    /// Injected by tests to advance retries deterministically.
    var sleep: (Double) async -> Void

    private var state = Persisted()
    private var loadedScope: String?
    /// Volumes that answered 404: not asked for again until the book closes.
    private var missing: ServerPathSet = []
    /// Bumped by `close()` and scope changes; old loops stop.
    private var generation = 0
    @ObservationIgnored private var polling: [String: Task<Void, Never>] = [:]
    /// A volume's facts changed (more facts arrived, or a revision replaced
    /// them). The argument is the volume's path.
    var onFactsChanged: ((String) -> Void)?

    init(apiProvider: @escaping () -> BookqAPI? = { nil },
         scopeProvider: @escaping () -> String = { "anon|anon" },
         showAll: @escaping () -> Bool = { false },
         defaults: UserDefaults = .standard,
         sleep: @escaping (Double) async -> Void = { seconds in
             guard seconds > 0 else { return }
             try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
         }) {
        self.apiProvider = apiProvider
        self.scopeProvider = scopeProvider
        self.showAll = showAll
        self.defaults = defaults
        self.sleep = sleep
        loadIfNeeded()
    }

    convenience init(api: BookqAPI?, scope: String, defaults: UserDefaults = .standard,
                     showAll: @escaping () -> Bool = { false },
                     sleep: @escaping (Double) async -> Void = { seconds in
                         guard seconds > 0 else { return }
                         try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                     }) {
        self.init(apiProvider: { api }, scopeProvider: { scope }, showAll: showAll,
                  defaults: defaults, sleep: sleep)
    }

    // MARK: - Scope / persistence

    private func loadIfNeeded() {
        let scope = scopeProvider()
        if scope == loadedScope { return }
        loadedScope = scope
        missing = []
        if let data = defaults.data(forKey: Self.storageKey(scope: scope)),
           let decoded = try? JSONDecoder().decode(Persisted.self, from: data) {
            state = decoded
        } else {
            state = Persisted()
        }
    }

    /// The account/server changed: drop in-memory work and read the new scope.
    func scopeChanged() {
        loadedScope = nil
        stopPolling()
        generation += 1
        loadIfNeeded()
    }

    private func save() {
        guard let scope = loadedScope,
              let data = try? JSONEncoder().encode(state) else { return }
        defaults.set(data, forKey: Self.storageKey(scope: scope))
    }

    private func cachedBook(_ volume: String) -> CachedBook? {
        state.books.first { ServerPath.same($0.path, volume) }
    }

    func putBook(_ volume: String, facts: BookFacts, etag: String?) {
        if let old = cachedBook(volume) {
            // Same page composition and the incoming facts are not more
            // complete: never lose what was already known.
            if old.facts.complete && !facts.complete
                && Self.sameComposition(old.facts, facts) {
                return
            }
            if Self.keepMore(old.facts, over: facts) { return }
            state.books.removeAll { ServerPath.same($0.path, volume) }
        }
        state.books.append(CachedBook(path: volume, facts: facts, etag: etag))
        save()
    }

    /// Store a server's facts and return what is actually kept. A lesser
    /// answer can be refused by `putBook`; callers must continue with the
    /// kept facts, and observers only hear about a real change.
    private func acceptFacts(_ facts: BookFacts, etag: String?,
                             volume: String) -> BookFacts {
        let before = cachedBook(volume)?.facts
        putBook(volume, facts: facts, etag: etag)
        let kept = cachedBook(volume)?.facts ?? facts
        if before != kept { onFactsChanged?(volume) }
        return kept
    }

    private static func sameComposition(_ a: BookFacts, _ b: BookFacts) -> Bool {
        guard ServerPath.same(a.path, b.path), a.pages.count == b.pages.count else {
            return false
        }
        let pa = a.parts ?? []
        let pb = b.parts ?? []
        guard pa.count == pb.count else { return false }
        for (x, y) in zip(pa, pb) where !ServerPath.same(x.path, y.path) || x.pages != y.pages {
            return false
        }
        for (x, y) in zip(a.pages, b.pages)
        where !ServerPath.same(x.name, y.name) || !ServerPath.same(x.version, y.version) {
            return false
        }
        return true
    }

    private static func knownFields(_ page: PageFacts) -> Int {
        var n = 0
        if page.width > 0 && page.height > 0 { n += 1 }
        if page.trim != .none { n += 1 }
        if page.lean != 0 { n += 1 }
        if page.join != 0 { n += 1 }
        if !page.cuts.isEmpty { n += 1 }
        return n
    }

    /// True when `old` is known to be at least as full as `new` for the same
    /// composition (complete is never replaced by incomplete).
    private static func keepMore(_ old: BookFacts, over new: BookFacts) -> Bool {
        guard sameComposition(old, new) else { return false }
        if old.complete && !new.complete { return true }
        if old.complete && new.complete { return false }
        let oldKnown = old.pages.reduce(0) { $0 + knownFields($1) }
        let newKnown = new.pages.reduce(0) { $0 + knownFields($1) }
        return oldKnown > newKnown && !new.complete
    }

    // MARK: - Cached access (no network)

    /// A clue from what is already on this device; never sends a request.
    func cachedClue(forLeaf leaf: String, page: String) -> Clue? {
        loadIfNeeded()
        guard let volume = volumePath(forLeaf: leaf) else { return nil }
        guard let cached = cachedBook(volume) else { return nil }
        return clue(from: cached.facts, leaf: leaf, page: page, volumePath: volume)
    }

    /// The same cached facts for a volume, if kept.
    func cachedFacts(forVolume volume: String) -> BookFacts? {
        loadIfNeeded()
        return cachedBook(volume)?.facts
    }

    /// Cached facts for whichever volume contains `leaf`, without network.
    func cachedVolumeFacts(forLeaf leaf: String) -> BookFacts? {
        loadIfNeeded()
        guard let volume = volumePath(forLeaf: leaf) else { return nil }
        return cachedBook(volume)?.facts
    }

    private func volumePath(forLeaf leaf: String) -> String? {
        if let p = state.works?.place(ofLeaf: leaf) { return p.volume.path }
        if let h = state.hiddenWorks?.place(ofLeaf: leaf) { return h.volume.path }
        return nil
    }

    private func clue(from facts: BookFacts, leaf: String, page: String,
                      volumePath: String) -> Clue? {
        if let parts = facts.parts, !parts.isEmpty {
            guard facts.start(ofPart: leaf) != nil,
                  let place = facts.pagePlace(part: leaf, name: page) else { return nil }
            return Clue(volumePath: volumePath, partPath: leaf, start: place.start,
                        index: place.page, page: place.facts, complete: facts.complete)
        }
        guard let place = facts.pagePlace(part: leaf, name: page) else { return nil }
        return Clue(volumePath: volumePath, partPath: leaf, start: 0,
                    index: place.page, page: place.facts, complete: facts.complete)
    }

    // MARK: - Reading

    /// Fetch (or reuse cached) facts for the leaf and page. `shown` marks
    /// the volume on screen: it waits up to 25 s on subsequent requests
    /// while incomplete; others poll every 2 s. Never blocks a page from
    /// drawing — callers run this beside the reader.
    func clue(forLeaf leaf: String, page: String, shown: Bool) async -> Clue? {
        loadIfNeeded()
        guard let resolved = await resolveFacts(forLeaf: leaf, shown: shown) else {
            return cachedClue(forLeaf: leaf, page: page)
        }
        return clue(from: resolved.facts, leaf: leaf, page: page,
                    volumePath: resolved.volume)
    }

    /// Whole-volume facts for a leaf (all pages), with the same caching and
    /// polling as `clue`.
    func volumeFacts(forLeaf leaf: String, shown: Bool) async -> BookFacts? {
        loadIfNeeded()
        if let resolved = await resolveFacts(forLeaf: leaf, shown: shown) {
            return resolved.facts
        }
        return cachedVolumeFacts(forLeaf: leaf)
    }

    private func resolveFacts(forLeaf leaf: String, shown: Bool)
        async -> (volume: String, facts: BookFacts)? {
        let startGeneration = generation
        guard let api = apiProvider() else { return nil }

        // Resolve the volume from `/api/v1/works` (normal list first; the
        // hidden-only list only while all works are shown). A 503 or
        // unreachable server retries with 1 s doubling to 30 s.
        var pause = 1.0
        var volume: String?
        while !Task.isCancelled && generation == startGeneration {
            do {
                volume = try await ensureVolumePath(api: api, leaf: leaf,
                                                    generation: startGeneration)
                break
            } catch is CancellationError {
                return nil
            } catch {
                guard generation == startGeneration else { return nil }
                await sleep(pause)
                guard !Task.isCancelled, generation == startGeneration else { return nil }
                pause = min(30, pause * 2)
            }
        }
        guard let volume, !Task.isCancelled, generation == startGeneration else { return nil }
        if missing.contains(volume) { return nil }

        var isFirst = true
        pause = 1.0
        while !Task.isCancelled && generation == startGeneration {
            if missing.contains(volume) { return nil }
            do {
                let result = try await api.bookFacts(
                    path: volume, etag: cachedBook(volume)?.etag,
                    wait: isFirst ? nil : (shown ? 25000 : nil))
                guard generation == startGeneration else { return nil }
                let facts: BookFacts
                switch result {
                case .facts(let f, let etag):
                    facts = acceptFacts(f, etag: etag, volume: volume)
                case .notModified:
                    guard let cached = cachedBook(volume) else { return nil }
                    facts = cached.facts
                }
                if facts.complete {
                    stopPolling(volume: volume)
                    return (volume, facts)
                }
                if isFirst {
                    // Incomplete: the first answer is returned now and the
                    // rest is asked for while the book stays open.
                    startPolling(volume: volume, shown: shown, api: api,
                                 generation: startGeneration)
                    return (volume, facts)
                }
                // A retried call that got another incomplete answer: spawn
                // the poll loop from the current state.
                startPolling(volume: volume, shown: shown, api: api,
                             generation: startGeneration)
                return (volume, facts)
            } catch let APIError.status(code) where code == 404 {
                stopPolling(volume: volume)
                missing.insert(volume)
                return nil
            } catch is CancellationError {
                return nil
            } catch {
                guard generation == startGeneration else { return nil }
                // Keep a usable cached answer while failures retry. A
                // complete cache's revalidation is only a freshness check:
                // it does not start a retry loop for the whole session.
                if isFirst, let cached = cachedBook(volume) {
                    if !cached.facts.complete {
                        startRetryAfterFailure(volume: volume, shown: shown, api: api,
                                               generation: startGeneration, pause: pause)
                    }
                    return (volume, cached.facts)
                }
                await sleep(pause)
                guard !Task.isCancelled, generation == startGeneration else { return nil }
                pause = min(30, pause * 2)
                isFirst = false
            }
        }
        return nil
    }

    /// One attempt to resolve the leaf's volume from `/api/v1/works`, with
    /// the hidden-only fallback only while all works are shown.
    private func ensureVolumePath(api: BookqAPI, leaf: String,
                                  generation: Int) async throws -> String? {
        if let place = state.works?.place(ofLeaf: leaf) { return place.volume.path }
        // A cached listing can predate a chapter the library tree already
        // shows. Revalidate it with its ETag before deciding the leaf has
        // no normal-list volume; a 304 is cheap and leaves the cache in use.
        var normalError: Error?
        if state.works == nil || state.works?.place(ofLeaf: leaf) == nil {
            do {
                let result = try await api.works(hiddenOnly: false, etag: state.worksETag)
                guard generation == self.generation else { throw CancellationError() }
                switch result {
                case .listing(let listing, let etag):
                    state.works = listing
                    state.worksETag = etag
                    save()
                case .notModified:
                    break
                }
            } catch {
                if error is CancellationError { throw error }
                normalError = error
            }
        }
        if let place = state.works?.place(ofLeaf: leaf) { return place.volume.path }
        // The leaf is not in the normal list. Only the all-shown mode may
        // use the hidden-only list. A failed normal revalidation must not
        // block this fallback: offline, the cached hidden resolution is
        // still the best answer the device has.
        guard showAll() else {
            if let normalError { throw normalError }
            return nil
        }
        if let place = state.hiddenWorks?.place(ofLeaf: leaf) { return place.volume.path }
        var hiddenError: Error?
        if state.hiddenWorks == nil || state.hiddenWorks?.place(ofLeaf: leaf) == nil {
            do {
                let hidden = try await api.works(hiddenOnly: true, etag: state.hiddenETag)
                guard generation == self.generation else { throw CancellationError() }
                switch hidden {
                case .listing(let listing, let etag):
                    state.hiddenWorks = listing
                    state.hiddenETag = etag
                    save()
                case .notModified:
                    break
                }
            } catch {
                if error is CancellationError { throw error }
                hiddenError = error
            }
        }
        if let place = state.hiddenWorks?.place(ofLeaf: leaf) { return place.volume.path }
        // When the normal revalidation failed, an empty hidden list does not
        // prove the leaf absent: it may be the new normal-list chapter the
        // first request could not see. Retry rather than caching "missing".
        if let normalError { throw normalError }
        if let hiddenError { throw hiddenError }
        return nil
    }

    // MARK: - Background polling

    private func startPolling(volume: String, shown: Bool,
                              api: BookqAPI, generation: Int) {
        stopPolling(volume: volume)
        let key = ServerPath.key(volume)
        polling[key] = Task { [weak self] in
            var pause = 1.0
            while let self, !Task.isCancelled, self.generation == generation {
                if shown {
                    // The next request carries wait=25000 and follows at once.
                } else {
                    await self.sleep(2)
                    guard !Task.isCancelled, self.generation == generation else { return }
                }
                do {
                    let result = try await api.bookFacts(
                        path: volume, etag: self.cachedBook(volume)?.etag,
                        wait: shown ? 25000 : nil)
                    guard self.generation == generation else { return }
                    let facts: BookFacts
                    switch result {
                    case .facts(let f, let etag):
                        facts = self.acceptFacts(f, etag: etag, volume: volume)
                    case .notModified:
                        guard let cached = self.cachedBook(volume) else { return }
                        facts = cached.facts
                    }
                    pause = 1.0
                    if facts.complete {
                        self.polling[key] = nil
                        return
                    }
                } catch let APIError.status(code) where code == 404 {
                    self.missing.insert(volume)
                    self.polling[key] = nil
                    return
                } catch is CancellationError {
                    return
                } catch {
                    if self.generation != generation { return }
                    await self.sleep(pause)
                    pause = min(30, pause * 2)
                }
            }
        }
    }

    private func startRetryAfterFailure(volume: String, shown: Bool, api: BookqAPI,
                                        generation: Int, pause: Double) {
        stopPolling(volume: volume)
        let key = ServerPath.key(volume)
        polling[key] = Task { [weak self] in
            var delay = pause
            while let self, !Task.isCancelled, self.generation == generation {
                await self.sleep(delay)
                guard !Task.isCancelled, self.generation == generation else { return }
                delay = min(30, delay * 2)
                do {
                    let result = try await api.bookFacts(
                        path: volume, etag: self.cachedBook(volume)?.etag,
                        wait: shown ? 25000 : nil)
                    guard self.generation == generation else { return }
                    let facts: BookFacts
                    switch result {
                    case .facts(let f, let etag):
                        facts = self.acceptFacts(f, etag: etag, volume: volume)
                    case .notModified:
                        guard let cached = self.cachedBook(volume) else { return }
                        facts = cached.facts
                    }
                    if facts.complete {
                        self.polling[key] = nil
                        return
                    }
                    self.polling[key] = nil
                    self.startPolling(volume: volume, shown: shown, api: api,
                                      generation: generation)
                    return
                } catch let APIError.status(code) where code == 404 {
                    self.missing.insert(volume)
                    self.polling[key] = nil
                    return
                } catch {
                    continue
                }
            }
        }
    }

    private func stopPolling(volume: String) {
        let key = ServerPath.key(volume)
        polling[key]?.cancel()
        polling[key] = nil
    }

    private func stopPolling() {
        for task in polling.values { task.cancel() }
        polling.removeAll()
    }

    /// Wait for background retries to finish (tests).
    func waitForPolling() async {
        while true {
            let tasks = Array(polling.values)
            if tasks.isEmpty { return }
            for task in tasks { await task.value }
        }
    }

    /// The book closed: stop retries and let a 404 volume be asked for again
    /// next time it is opened.
    func close() {
        generation += 1
        stopPolling()
        missing = []
    }
}
