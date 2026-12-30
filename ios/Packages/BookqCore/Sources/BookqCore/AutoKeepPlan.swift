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
    /// in the order of the shelf, then the one the reader goes on to from
    /// each of them. `order`: the reading order around a volume.
    public static func targets(cards: [Card], order: (String) -> ReadingOrder) -> [String] {
        let shelf = cards.prefix(Self.cards)
        let next = shelf.compactMap { order($0.leaf).chapters(after: $0.leaf).first?.fullPath }
        var seen: ServerPathSet = []
        return (shelf.filter { !$0.isFinished }.map(\.leaf) + next).filter { seen.insert($0) }
    }
}
