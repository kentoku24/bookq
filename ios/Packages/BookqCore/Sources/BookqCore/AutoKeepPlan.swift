import Foundation

/// Which volumes the device keeps without being asked: the ones being read
/// and the ones that come after them.
public enum AutoKeepPlan {
    /// How many cards of the continue shelf count.
    public static let cards = 3

    /// A card of the continue shelf.
    public struct Card: Sendable {
        public var leaf: String
        /// Read to its end: only what follows it is wanted.
        public var isFinished: Bool

        public init(leaf: String, isFinished: Bool = false) {
            self.leaf = leaf
            self.isFinished = isFinished
        }
    }

    /// The volumes to keep, in the order they are fetched: those being read
    /// in the order of the shelf, then the one after each of them.
    public static func targets(cards: [Card], next: (String) -> String?) -> [String] {
        let shelf = cards.prefix(Self.cards)
        var seen: ServerPathSet = []
        return (shelf.filter { !$0.isFinished }.map(\.leaf) + shelf.compactMap { next($0.leaf) })
            .filter { seen.insert($0) }
    }

    /// The volume after `leaf` among those of the same work, which `leaves`
    /// lists in the order of the tree; it may list others as well. nil after
    /// the last one, and for a volume that is a work by itself.
    public static func next(after leaf: String, in leaves: [String],
                            workKey: (String) -> String) -> String? {
        let work = workKey(leaf)
        let volumes = leaves.filter { ServerPath.same(workKey($0), work) }
        guard let i = volumes.firstIndex(where: { ServerPath.same($0, leaf) }),
              i + 1 < volumes.count else { return nil }
        return volumes[i + 1]
    }
}
