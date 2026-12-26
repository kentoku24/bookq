import Foundation

/// How much the volumes take that the device keeps by itself, and which of
/// them go when that is too much. Volumes the user downloaded take no room
/// here and never go.
public struct AutoKeepRoom: Sendable {
    public struct Volume: Sendable {
        public var leaf: String
        /// The book the volume lies in, as the device knows it: the previews
        /// belong to it. nil when it does not know.
        public var book: String?
        /// Its saved pages.
        public var bytes: Int64
        /// Nobody asked for it.
        public var isAutomatic: Bool
        public var lastReadAt: Int64

        public init(leaf: String, book: String? = nil, bytes: Int64, isAutomatic: Bool,
                    lastReadAt: Int64) {
            self.leaf = leaf
            self.book = book
            self.bytes = bytes
            self.isAutomatic = isAutomatic
            self.lastReadAt = lastReadAt
        }
    }

    /// Room is made down to this part of the limit, so that not every page
    /// makes room for itself …
    private static let refill = 0.95
    /// … and the wanted volumes give way only beyond this part of it.
    private static let farOver = 1.1

    public var limit: Int64
    public private(set) var volumes: [Volume]
    /// Bytes of the previews of a book.
    public var previews: ServerPathMap<Int64>

    public init(limit: Int64, volumes: [Volume], previews: ServerPathMap<Int64> = [:]) {
        self.limit = limit
        self.volumes = volumes
        self.previews = previews
    }

    /// Pages of automatic volumes, and once per book the previews of those
    /// that hold no other volume: they go with a book's last volume.
    public var total: Int64 {
        var manual: ServerPathSet = [], automatic: ServerPathSet = []
        var sum: Int64 = 0
        for volume in volumes {
            if volume.isAutomatic { sum += volume.bytes }
            guard let book = volume.book else { continue }
            if volume.isAutomatic { automatic.insert(book) } else { manual.insert(book) }
        }
        for book in automatic where !manual.contains(book) { sum += previews[book] ?? 0 }
        return sum
    }

    /// No further page is fetched.
    public var isFull: Bool { total >= limit }

    /// Bytes that fit once every volume has given way that may: neither among
    /// `targets` nor in `reading`.
    public func spare(targets: [String], reading: ServerPathSet = []) -> Int64 {
        let wanted = ServerPathSet(targets)
        var left = self
        left.volumes.removeAll {
            $0.isAutomatic && !wanted.contains($0.leaf) && !reading.contains($0.leaf)
        }
        return max(0, limit - left.total)
    }

    /// `leaf` has `bytes` now.
    public mutating func setBytes(_ bytes: Int64, of leaf: String) {
        guard let i = index(of: leaf) else { return }
        volumes[i].bytes = bytes
    }

    /// `leaf` does not fit by itself. `isWhole` tells that no page of it is
    /// missing: one that fills the room already will not fit with more.
    public func isTooLarge(_ leaf: String, isWhole: Bool) -> Bool {
        guard let i = index(of: leaf), volumes[i].isAutomatic else { return false }
        let alone = AutoKeepRoom(limit: limit, volumes: [volumes[i]], previews: previews).total
        return isWhole ? alone > limit : alone > 0 && alone >= limit
    }

    /// The volumes to remove, none while there is room. First those that are
    /// not among `targets`, the longest unread first; then, when what is left
    /// is still far too much, the targets from the last one on. `reading` is
    /// never removed.
    public func evictions(targets: [String], reading: ServerPathSet = []) -> [String] {
        guard isFull else { return [] }
        let wanted = ServerPathSet(targets)
        let unwanted = volumes
            .filter { $0.isAutomatic && !wanted.contains($0.leaf) }
            .sorted { $0.lastReadAt < $1.lastReadAt }
        var left = self
        var out = left.remove(unwanted.map(\.leaf), except: reading)
        if Double(left.total) > Double(limit) * Self.farOver {
            out += left.remove(targets.reversed(), except: reading)
        }
        return out
    }

    /// Takes automatic volumes out in this order until the room is refilled.
    private mutating func remove(_ leaves: [String], except reading: ServerPathSet) -> [String] {
        var out: [String] = []
        for leaf in leaves where !reading.contains(leaf) {
            guard Double(total) > Double(limit) * Self.refill else { break }
            guard let i = index(of: leaf), volumes[i].isAutomatic else { continue }
            volumes.remove(at: i)
            out.append(leaf)
        }
        return out
    }

    private func index(of leaf: String) -> Int? {
        volumes.firstIndex { ServerPath.same($0.leaf, leaf) }
    }
}
