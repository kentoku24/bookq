import Foundation

// Pure rules behind the browse grid (`ios/Bookq/Browse/BrowseGrid.swift`,
// a UICollectionView + diffable data source). Everything here is plain
// arithmetic over ids and points so it can be tested without UIKit.

// MARK: - Geometry

/// Column count and cell width of the browse grid for one content width.
///
/// The cell width is floored to whole device pixels: an unrounded width
/// (say 117.333… pt) can round up when the layout snaps frames to the
/// pixel grid, and `columns × width + gaps` then no longer fits — the
/// last column wraps and the grid shows one column fewer (measured on
/// the c91d5d76 entry: 22 iPad widths where 7 columns became 6).
public struct BrowseGridGeometry: Equatable, Sendable {
    public let columns: Int
    public let cellWidth: CGFloat
    public let spacing: CGFloat

    /// - Parameters:
    ///   - availableWidth: content width between the side insets (pt).
    ///   - tile: tile layout fits as many `minimum`-wide columns as it can;
    ///     the row layouts (list / card) always use one column.
    ///   - scale: display scale; the width is floored to `1 / scale`.
    public init(availableWidth: CGFloat, tile: Bool, minimum: CGFloat,
                spacing: CGFloat, scale: CGFloat) {
        let width = availableWidth.isFinite ? max(availableWidth, 1) : 1
        let cols = max(BrowseModel.gridColumns(isTileLayout: tile, minimum: minimum,
                                               availableWidth: width, spacing: spacing), 1)
        let s = scale.isFinite && scale >= 1 ? scale : 1
        let raw = (width - spacing * CGFloat(cols - 1)) / CGFloat(cols)
        columns = cols
        cellWidth = max((raw * s).rounded(.down) / s, 1)
        self.spacing = spacing
    }

    /// Width the cells and gaps of one row actually take (≤ the available width).
    public var rowWidth: CGFloat {
        cellWidth * CGFloat(columns) + spacing * CGFloat(columns - 1)
    }
}

// MARK: - Cover prefetch

/// Which grid items to warm beyond what is on screen. Rows are whole:
/// the visible range's last row is completed first, then `rowsAhead`
/// more rows in the scroll direction, then `rowsBehind` rows the other
/// way. Nearest first, so the pipeline's FIFO-within-priority queue
/// fetches the covers the user reaches next before the far ones.
public enum BrowsePrefetchPlan {
    public static func indices(visible: ClosedRange<Int>, count: Int, columns: Int,
                               rowsAhead: Int = 3, rowsBehind: Int = 1,
                               scrollingDown: Bool = true) -> [Int] {
        guard count > 0 else { return [] }
        let cols = max(columns, 1)
        let first = min(max(visible.lowerBound, 0), count - 1)
        let last = min(max(visible.upperBound, first), count - 1)
        let firstRow = first / cols
        let lastRow = last / cols
        // Below the visible range: rest of the last row + N rows.
        func below(_ rows: Int) -> [Int] {
            let end = min((lastRow + rows + 1) * cols - 1, count - 1)
            return end > last ? Array((last + 1)...end) : []
        }
        // Above it: rest of the first row + N rows, nearest first.
        func above(_ rows: Int) -> [Int] {
            let start = max((firstRow - rows) * cols, 0)
            return start < first ? Array((start..<first).reversed()) : []
        }
        return scrollingDown
            ? below(max(rowsAhead, 0)) + above(max(rowsBehind, 0))
            : above(max(rowsAhead, 0)) + below(max(rowsBehind, 0))
    }
}

// MARK: - Snapshot diff

/// How a new item list relates to the one on screen. The grid applies a
/// new snapshot only when the ids or their order changed, and otherwise
/// reconfigures — in place, keeping the cell and its SwiftUI state —
/// just the items whose rendered content changed. Nothing is ever
/// reloaded (a reload swaps the cell out from under a finger).
public struct BrowseDiffPlan<ID: Hashable>: Equatable {
    /// The new ids in order, duplicates dropped (first occurrence wins —
    /// a diffable snapshot rejects repeated identifiers).
    public var ids: [ID]
    /// Membership or order differs from the old list.
    public var idsChanged: Bool
    /// Ids present in both lists whose signature changed, in new order.
    public var changed: [ID]

    public static func make<Signature: Equatable>(
        old: [(id: ID, signature: Signature)],
        new: [(id: ID, signature: Signature)]
    ) -> BrowseDiffPlan<ID> {
        var oldSignatures: [ID: Signature] = [:]
        oldSignatures.reserveCapacity(old.count)
        var oldIDs: [ID] = []
        oldIDs.reserveCapacity(old.count)
        for entry in old where oldSignatures[entry.id] == nil {
            oldSignatures[entry.id] = entry.signature
            oldIDs.append(entry.id)
        }
        var seen = Set<ID>()
        var ids: [ID] = []
        ids.reserveCapacity(new.count)
        var changed: [ID] = []
        for entry in new where seen.insert(entry.id).inserted {
            ids.append(entry.id)
            if let before = oldSignatures[entry.id], before != entry.signature {
                changed.append(entry.id)
            }
        }
        return BrowseDiffPlan(ids: ids, idsChanged: ids != oldIDs, changed: changed)
    }
}

// MARK: - Scroll position memory

/// Where a grid was scrolled to, by item id — never by position number:
/// a poll that inserts a work above, or a different account's library,
/// would make a stored index point at another item.
///
/// Several visible items are kept (top first) with the distance of each
/// item's top edge from the viewport's top, so the position survives the
/// first one disappearing: restoring uses the first entry still present.
public struct BrowseScrollAnchor: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public var id: String
        /// Item top minus viewport top (pt); negative = partly above.
        public var top: CGFloat

        public init(id: String, top: CGFloat) {
            self.id = id
            self.top = top
        }
    }

    public var entries: [Entry]

    public init(entries: [Entry]) {
        self.entries = entries
    }

    /// The anchor for a viewport whose top edge is at `viewportTop` in
    /// content coordinates, given the visible items' frames. Items that
    /// end at or above the viewport top are skipped; ties on `minY` keep
    /// the given order (left to right within a row). nil when nothing is
    /// visible.
    public static func capture(items: [(id: String, minY: CGFloat, maxY: CGFloat)],
                               viewportTop: CGFloat, limit: Int = 12) -> BrowseScrollAnchor? {
        let visible = items.enumerated()
            .filter { $0.element.maxY > viewportTop }
            .sorted { a, b in
                a.element.minY != b.element.minY
                    ? a.element.minY < b.element.minY : a.offset < b.offset
            }
            .prefix(max(limit, 1))
            .map { Entry(id: $0.element.id, top: $0.element.minY - viewportTop) }
        return visible.isEmpty ? nil : BrowseScrollAnchor(entries: Array(visible))
    }

    /// The viewport top (content coordinates) that puts the first entry
    /// still present back at its recorded distance, clamped to
    /// `range`. nil when none of the entries exists any more.
    public func restoredViewportTop(minY: (String) -> CGFloat?,
                                    range: ClosedRange<CGFloat>) -> CGFloat? {
        for entry in entries {
            guard let y = minY(entry.id) else { continue }
            return min(max(y - entry.top, range.lowerBound), range.upperBound)
        }
        return nil
    }
}

/// Per-level scroll anchors for one account on one server. `scope` is
/// the same "host|email" string the offline and image stores use: a
/// save or lookup under another scope first forgets everything, so a
/// position from one library is never applied to another.
public struct BrowseScrollMemory: Equatable, Sendable {
    public private(set) var scope: String?
    /// Per level path, by bytes (NFC and NFD levels keep their own).
    private var anchors: ServerPathMap<BrowseScrollAnchor> = [:]

    public init() {}

    /// Stores (or with nil, forgets) `level`'s anchor.
    public mutating func save(_ anchor: BrowseScrollAnchor?, level: String, scope: String) {
        adopt(scope)
        anchors[level] = anchor
    }

    public mutating func anchor(level: String, scope: String) -> BrowseScrollAnchor? {
        adopt(scope)
        return anchors[level]
    }

    public mutating func clear() {
        scope = nil
        anchors = [:]
    }

    public var isEmpty: Bool { anchors.isEmpty }

    private mutating func adopt(_ newScope: String) {
        guard scope != newScope else { return }
        anchors = [:]
        scope = newScope
    }
}
