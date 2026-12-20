import BookqCore
import Foundation
import os

/// Page aspect ratios (width / height) learned from image headers.
///
/// `/api/v1/images` returns names only, so before this store the reader
/// had to guess a page's shape until its bitmap arrived and then re-lay
/// the spread. `ImagePipeline` records every header it reads (prefetch
/// included), so pages the reader has not shown yet already have their
/// real shape. Reads are synchronous and lock-protected — layout code
/// can call them on the main thread without an actor hop.
///
/// Persisted as JSON with a 2 s debounced save, capped at
/// `capacity` entries (oldest insertions dropped first). Keys are the
/// decoded URL path compared by bytes (`ServerPathKey`): a `String` key
/// gave an NFD-named page its NFC twin's shape. The file stores the paths
/// as JSON strings, which keep their bytes, so its format is unchanged.
final class AspectRatioStore: Sendable {
    static let capacity = 20_000
    static let saveDelay: Duration = .seconds(2)

    private struct State: Sendable {
        var ratios: [ServerPathKey: Double] = [:]
        /// Insertion order; live keys are `order[head...]`. A moving head
        /// keeps eviction O(1) instead of shifting the array per drop.
        var order: [ServerPathKey] = []
        var head = 0
        /// The file has been merged in (always true without a file). A
        /// save before the load would overwrite the file with only this
        /// launch's entries.
        var loaded = false
        var dirty = false
        var saveScheduled = false
        /// Bumped by `removeAll`: a decode that started before it records
        /// nothing (its page belongs to what was cleared).
        var generation: UInt64 = 0
    }

    private struct Persisted: Codable, Sendable {
        var version: Int
        var paths: [String]
        var ratios: [Double]
    }

    private let state: OSAllocatedUnfairLock<State>
    /// Serializes snapshot+write so an older snapshot can never land on
    /// disk after a newer one.
    private let saveLock = NSLock()
    let fileURL: URL?

    /// `fileURL` nil = in-memory only (tests). The file is loaded on a
    /// background task — the shared pipeline is first touched on the main
    /// thread, and 20 000 entries of JSON must not parse there.
    init(fileURL: URL?) {
        self.fileURL = fileURL
        self.state = OSAllocatedUnfairLock(initialState: State(loaded: fileURL == nil))
        if fileURL != nil {
            Task.detached(priority: .utility) { [self] in
                self.loadNow()
            }
        }
    }

    /// `/view/<p>` and `/image/<p>` are the same page (normalized vs
    /// original rendition), so they share one entry. `/thumb/` keeps its
    /// own key: thumbnails are re-encoded and their rounding would
    /// overwrite the exact page ratio.
    static func key(for url: URL) -> ServerPathKey {
        let path = url.path
        if let page = ServerPath.relative(path, under: "/view") {
            return ServerPathKey("/image/" + page)
        }
        return ServerPathKey(path)
    }

    func ratio(for url: URL) -> Double? {
        let key = Self.key(for: url)
        return state.withLock { $0.ratios[key] }
    }

    /// The current generation, for `record(…, generation:)`.
    var generation: UInt64 { state.withLock { $0.generation } }

    /// `generation`: the store's generation when the work that measured
    /// the page began; a `removeAll` since then drops the record.
    func record(pixelSize: CGSize, for url: URL, generation: UInt64? = nil) {
        guard pixelSize.width > 0, pixelSize.height > 0 else { return }
        record(Double(pixelSize.width / pixelSize.height), for: url, generation: generation)
    }

    func record(_ ratio: Double, for url: URL, generation: UInt64? = nil) {
        guard ratio.isFinite, ratio > 0 else { return }
        let key = Self.key(for: url)
        let shouldSchedule = state.withLock { s -> Bool in
            if let generation, generation != s.generation { return false }
            if let old = s.ratios[key], abs(old - ratio) < 1e-6 { return false }
            if s.ratios[key] == nil { s.order.append(key) }
            s.ratios[key] = ratio
            Self.evictOverflow(&s)
            s.dirty = true
            guard s.loaded, !s.saveScheduled else { return false }
            s.saveScheduled = true
            return true
        }
        if shouldSchedule { scheduleSave() }
    }

    /// Reads and merges the file once. Entries recorded during this launch
    /// win over persisted ones and stay newest in the eviction order.
    func loadNow() {
        guard let fileURL else { return }
        if state.withLock({ $0.loaded }) { return }
        var persisted: Persisted?
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode(Persisted.self, from: data),
           decoded.paths.count == decoded.ratios.count {
            persisted = decoded
        }
        let fileEntries = persisted
        let shouldSchedule = state.withLock { s -> Bool in
            guard !s.loaded else { return false }
            s.loaded = true
            if let fileEntries {
                var ratios: [ServerPathKey: Double] = [:]
                var order: [ServerPathKey] = []
                for (path, ratio) in zip(fileEntries.paths, fileEntries.ratios) {
                    let key = ServerPathKey(path)
                    guard ratio.isFinite, ratio > 0, ratios[key] == nil else { continue }
                    ratios[key] = ratio
                    order.append(key)
                }
                for key in s.order[s.head...] {
                    if ratios[key] == nil { order.append(key) }
                    ratios[key] = s.ratios[key]
                }
                s.ratios = ratios
                s.order = order
                s.head = 0
                Self.evictOverflow(&s)
            }
            guard s.dirty, !s.saveScheduled else { return false }
            s.saveScheduled = true
            return true
        }
        if shouldSchedule { scheduleSave() }
    }

    /// Forgets every ratio and deletes the file. The entries are paths of
    /// pages viewed, kept for no account in particular, so they go with
    /// the image cache (「画像キャッシュを消去」) and with a logout — they
    /// outlived both. A load still pending finds nothing to merge (the
    /// file is gone) and a save still pending has nothing to write.
    func removeAll() {
        saveLock.lock()
        defer { saveLock.unlock() }
        state.withLock { s in
            s.ratios = [:]
            s.order = []
            s.head = 0
            s.loaded = true
            s.dirty = false
            s.generation &+= 1
        }
        if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
    }

    /// Writes the current entries now (the debounced save calls this).
    func saveNow() {
        guard let fileURL else { return }
        saveLock.lock()
        defer { saveLock.unlock() }
        let snapshot = state.withLock { s -> Persisted? in
            s.saveScheduled = false
            guard s.loaded, s.dirty else { return nil }
            s.dirty = false
            let keys = s.order[s.head...]
            return Persisted(version: 1, paths: keys.map(\.path),
                             ratios: keys.map { s.ratios[$0] ?? 0 })
        }
        guard let snapshot, let data = try? JSONEncoder().encode(snapshot) else { return }
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }

    private func scheduleSave() {
        Task.detached(priority: .utility) { [self] in
            try? await Task.sleep(for: Self.saveDelay)
            self.saveNow()
        }
    }

    private static func evictOverflow(_ s: inout State) {
        while s.ratios.count > capacity, s.head < s.order.count {
            s.ratios[s.order[s.head]] = nil
            s.head += 1
        }
        // Compact once the dead prefix dominates the array.
        if s.head > 4096, s.head * 2 > s.order.count {
            s.order.removeFirst(s.head)
            s.head = 0
        }
    }
}
