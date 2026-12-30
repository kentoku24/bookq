import BookqCore
import Foundation

/// How deep in a long strip the reader was when they left a book there, so
/// that this device opens it at the same height. The reading position the
/// server keeps is a page; this stays on the device.
///
/// One entry per chapter, per server and account like the reading progress.
/// The account is the one the book was opened under: on a logout it changes
/// before the reader closes, and the last note must not go to the next one.
@MainActor
final class StripDepthStore {
    nonisolated static let storagePrefix = "bookq_strip_depth_v1"
    nonisolated static let maxEntries = 30

    private struct Entry: Codable {
        /// `ServerPath.key`s: compared by bytes.
        var leaf: String
        var page: String
        var depth: Double
    }

    private let defaults: UserDefaults
    private let storageKey: String

    init(defaults: UserDefaults = .standard, scope: String) {
        self.defaults = defaults
        storageKey = "\(Self.storagePrefix):\(scope)"
    }

    func depth(leaf: String, page: String) -> Double? {
        let (leaf, page) = (ServerPath.key(leaf), ServerPath.key(page))
        return entries.first { $0.leaf == leaf && $0.page == page }?.depth
    }

    func keep(_ depth: Double, leaf: String, page: String) {
        let new = Entry(leaf: ServerPath.key(leaf), page: ServerPath.key(page), depth: depth)
        let others = entries.filter { $0.leaf != new.leaf }
        entries = Array((others + [new]).suffix(Self.maxEntries))
    }

    func forget(leaf: String) {
        let leaf = ServerPath.key(leaf)
        let old = entries
        let rest = old.filter { $0.leaf != leaf }
        if rest.count != old.count { entries = rest }
    }

    /// Oldest first.
    private var entries: [Entry] {
        get {
            defaults.data(forKey: storageKey)
                .flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
        }
        set {
            defaults.set(try? JSONEncoder().encode(newValue), forKey: storageKey)
        }
    }
}
