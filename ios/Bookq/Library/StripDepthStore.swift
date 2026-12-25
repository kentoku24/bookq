import BookqCore
import Foundation

/// Where down a long-strip page the reader was, kept per server+account on
/// this device only (the server knows pages, not depth). One entry per
/// chapter folder (byte-equal path), newest 30 kept, keyed by page name.
@MainActor
final class StripDepthStore: ObservableObject {
    struct Entry: Codable, Equatable {
        var path: String
        var page: String
        var depth: Double
    }

    nonisolated static let storagePrefix = "bookq_strip_depth_v1"
    nonisolated static let limit = 30

    nonisolated static func storageKey(scope: String) -> String {
        "\(storagePrefix):\(scope)"
    }

    private let scopeProvider: () -> String
    private let defaults: UserDefaults
    private var loadedScope: String?
    /// Newest first; one entry per chapter path.
    private(set) var entries: [Entry] = []

    init(scopeProvider: @escaping () -> String = { "anon|anon" },
         defaults: UserDefaults = .standard) {
        self.scopeProvider = scopeProvider
        self.defaults = defaults
        loadIfNeeded()
    }

    var count: Int {
        loadIfNeeded()
        return entries.count
    }

    private func loadIfNeeded() {
        let scope = scopeProvider()
        if scope == loadedScope { return }
        loadedScope = scope
        guard let data = defaults.data(forKey: Self.storageKey(scope: scope)),
              let decoded = try? JSONDecoder().decode([Entry].self, from: data) else {
            entries = []
            return
        }
        entries = Array(decoded.prefix(Self.limit))
    }

    private func save() {
        guard let loadedScope,
              let data = try? JSONEncoder().encode(entries) else { return }
        defaults.set(data, forKey: Self.storageKey(scope: loadedScope))
    }

    /// The kept depth for this chapter's page, or nil when the page differs.
    /// Compare chapter path and page name by bytes.
    func depth(path: String, page: String) -> Double? {
        loadIfNeeded()
        guard let e = entries.first(where: { ServerPath.same($0.path, path) }) else {
            return nil
        }
        return ServerPath.same(e.page, page) ? e.depth : nil
    }

    /// Kept entry for the chapter regardless of page (tests).
    func entry(forPath path: String) -> Entry? {
        loadIfNeeded()
        return entries.first { ServerPath.same($0.path, path) }
    }

    /// Record the depth for this chapter/page, replacing the chapter's old
    /// entry and moving it to newest. Rounds away numerical noise.
    func record(path: String, page: String, depth: Double) {
        loadIfNeeded()
        guard depth.isFinite else { return }
        let clamped = min(max(depth, 0), 1)
        if let i = entries.firstIndex(where: { ServerPath.same($0.path, path) }) {
            if ServerPath.same(entries[i].page, page),
               abs(entries[i].depth - clamped) < 1e-9 {
                return
            }
            entries.remove(at: i)
        }
        entries.insert(Entry(path: path, page: page, depth: clamped), at: 0)
        if entries.count > Self.limit { entries = Array(entries.prefix(Self.limit)) }
        save()
    }

    func clear(path: String) {
        loadIfNeeded()
        let before = entries.count
        entries.removeAll { ServerPath.same($0.path, path) }
        if entries.count != before { save() }
    }

    func clearAll() {
        loadedScope = nil
        entries = []
        save()
    }

    func scopeChanged() {
        loadedScope = nil
        loadIfNeeded()
    }
}
