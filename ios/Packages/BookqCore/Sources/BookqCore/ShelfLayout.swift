import Foundation

// Where every book stands on the walkable shelf (`ios/Bookq/Browse/Shelf/`).
// Plain arithmetic in "wall units": one cover is 1.0 wide and 1.5 high,
// x runs right, y runs DOWN from the top of the wall (the same way as the
// scroll view's content, so a book's rect here is its tap rect there).

/// Sizes of the furniture, in wall units.
public enum ShelfMetrics {
    public static let coverWidth: CGFloat = 1.0
    public static let coverHeight: CGFloat = 1.5
    /// Covers per row of one bookcase. A room with little in it has a
    /// narrower one, which the view then shows larger: four works are not
    /// lost on three long shelves.
    public static let columns = 3
    public static func columns(for count: Int) -> Int { count <= 1 ? 1 : (count <= 4 ? 2 : columns) }
    /// Width between the two uprights. Wider than three covers: the rest
    /// is where a series' spines stand.
    public static func bayInnerWidth(columns: Int) -> CGFloat { 1.3 * CGFloat(columns) }
    public static let postWidth: CGFloat = 0.16
    /// Bare wall left of the first and right of the last bookcase.
    public static let sideMargin: CGFloat = 0.07
    /// Wall above the bookcase.
    public static let topMargin: CGFloat = 0.34
    /// The board that carries a sign ("続きを読む").
    public static let signHeight: CGFloat = 0.40
    /// Light and air between a board and the book tops below it.
    public static let headroom: CGFloat = 0.17
    /// Front edge of the board the books stand on (it carries the titles).
    public static let lipHeight: CGFloat = 0.42
    public static let plinthHeight: CGFloat = 0.50
    /// Floor visible in front of the bookcase.
    public static let floorHeight: CGFloat = 0.62
    public static let minimumGap: CGFloat = 0.10
    public static let spineGap: CGFloat = 0.012

    public static let rowHeight = headroom + coverHeight + lipHeight
    public static func bayPitch(columns: Int) -> CGFloat { bayInnerWidth(columns: columns) + postWidth }
}

/// What the layout needs to know about one item.
public struct ShelfBook: Equatable, Sendable {
    public var id: String
    /// Volumes behind the front cover; 0 for a single work.
    public var volumes: Int

    public init(id: String, volumes: Int = 0) {
        self.id = id
        self.volumes = volumes
    }
}

public struct ShelfRect: Equatable, Sendable {
    public var x, y, width, height: CGFloat

    public init(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var maxX: CGFloat { x + width }
    public var maxY: CGFloat { y + height }
    public var midX: CGFloat { x + width / 2 }
    public var midY: CGFloat { y + height / 2 }

    public func contains(x px: CGFloat, y py: CGFloat) -> Bool {
        px >= x && px < maxX && py >= y && py < maxY
    }

    public func intersects(_ o: ShelfRect) -> Bool {
        x < o.maxX && o.x < maxX && y < o.maxY && o.y < maxY
    }
}

/// The spine of one volume of a series, standing right of its cover.
public struct ShelfSpine: Equatable, Sendable {
    /// Left edge and thickness.
    public var x, width: CGFloat
    /// 1 = full cover height.
    public var height: CGFloat
    /// 1-based volume number it stands for (the front cover is volume 1).
    public var volume: Int
}

public struct ShelfSlot: Equatable, Sendable {
    public var id: String
    /// Position in the list the layout was made from (all sections).
    public var index: Int
    public var section: Int
    public var bay, row: Int
    /// The front cover.
    public var cover: ShelfRect
    public var spines: [ShelfSpine]
    /// Cover, spines and title — what a finger may hit.
    public var hit: ShelfRect
}

/// One board with books on it.
public struct ShelfRow: Equatable, Sendable {
    public var section: Int
    /// Underside of the board above (where the light is).
    public var top: CGFloat
    /// The surface the books stand on.
    public var base: CGFloat
}

/// A board with a sign, above a section's (or a bookcase's) first row.
public struct ShelfSignBoard: Equatable, Sendable {
    public var section: Int
    public var y: CGFloat
    /// The section starts here (its title); otherwise a continuation
    /// (the range of titles this bookcase holds).
    public var opensSection: Bool
}

public struct ShelfBay: Equatable, Sendable {
    /// Inner left edge (right side of the left upright).
    public var x: CGFloat
    public var innerWidth: CGFloat
    public var rows: [ShelfRow]
    public var signs: [ShelfSignBoard]
    /// Slots standing in this bookcase (a range into `ShelfLayout.slots`).
    public var slots: Range<Int>

    public var midX: CGFloat { x + innerWidth / 2 }
    public var maxX: CGFloat { x + innerWidth }
}

public struct ShelfLayout: Equatable, Sendable {
    public var bays: [ShelfBay]
    public var slots: [ShelfSlot]
    public var columns: Int
    public var rowsPerBay: Int
    public var width, height: CGFloat

    /// From one bookcase to the next.
    public var bayPitch: CGFloat { ShelfMetrics.bayPitch(columns: columns) }

    /// Reading order is that of a real bookcase: left to right, then down,
    /// then the next bookcase. Every section starts on a new row under its
    /// own sign.
    ///
    /// - Parameter fittingRows: rows the screen shows at the default zoom.
    public static func make(sections: [[ShelfBook]], columns: Int = ShelfMetrics.columns,
                            fittingRows: Int) -> ShelfLayout {
        let m = ShelfMetrics.self
        let pitch = m.bayPitch(columns: columns)
        let filled = sections.enumerated().filter { !$0.element.isEmpty }
        // All rows of the wall, in order.
        var lines: [(section: Int, first: Bool, books: ArraySlice<(offset: Int, element: ShelfBook)>)] = []
        var offset = 0
        for (s, books) in filled {
            let numbered = books.enumerated().map { (offset: offset + $0.offset, element: $0.element) }
            offset += books.count
            var start = 0
            while start < numbered.count {
                let end = min(start + columns, numbered.count)
                lines.append((s, start == 0, numbered[start..<end]))
                start = end
            }
        }
        // Never fewer rows than the bookcase's own miniature shows.
        let rows = rowsPerBay(lines: lines.count, fitting: max(fittingRows, columns))
        let bayCount = max(1, (lines.count + rows - 1) / rows)
        // A second section inside a bookcase needs a second sign; the
        // plinth gives up the height, so every bookcase stays level.
        let bodyHeight = m.signHeight + CGFloat(rows) * m.rowHeight + m.plinthHeight
        var bays: [ShelfBay] = []
        var slots: [ShelfSlot] = []
        for b in 0..<bayCount {
            let x = m.sideMargin + m.postWidth + CGFloat(b) * pitch
            var y = m.topMargin
            var bay = ShelfBay(x: x, innerWidth: m.bayInnerWidth(columns: columns), rows: [], signs: [],
                               slots: slots.count..<slots.count)
            let firstSlot = slots.count
            for r in 0..<rows {
                let i = b * rows + r
                let line = lines.indices.contains(i) ? lines[i] : nil
                let section = line?.section ?? bay.rows.last?.section ?? filled.last?.offset ?? 0
                if r == 0 || line?.first == true {
                    bay.signs.append(ShelfSignBoard(section: section, y: y,
                                                    opensSection: line?.first == true))
                    y += m.signHeight
                }
                let row = ShelfRow(section: section, top: y,
                                   base: y + m.headroom + m.coverHeight)
                bay.rows.append(row)
                if let line {
                    slots += place(line.books, columns: columns, section: section, bay: b, row: r,
                                   x: x, base: row.base)
                }
                y = row.base + m.lipHeight
            }
            bay.slots = firstSlot..<slots.count
            bays.append(bay)
        }
        return ShelfLayout(
            bays: bays, slots: slots, columns: columns, rowsPerBay: rows,
            width: 2 * m.sideMargin + m.postWidth + CGFloat(bayCount) * pitch,
            height: m.topMargin + bodyHeight + m.floorHeight)
    }

    /// A small level is one bookcase as tall as it needs (at least what
    /// the screen shows, at most two rows more). A large one gets two rows
    /// more than the screen shows — something to look up and down at —
    /// and goes on to the side.
    static func rowsPerBay(lines: Int, fitting: Int) -> Int {
        let fit = max(fitting, 1)
        return min(max(lines, fit), fit + 2)
    }

    /// One row: covers at equal gaps, a series' spines right of its cover.
    /// The space left over by the covers is shared by the row's series.
    private static func place(_ books: ArraySlice<(offset: Int, element: ShelfBook)>,
                              columns count: Int, section: Int, bay: Int, row: Int,
                              x: CGFloat, base: CGFloat) -> [ShelfSlot] {
        let m = ShelfMetrics.self
        let columns = CGFloat(count), inner = m.bayInnerWidth(columns: count)
        let free = inner - columns * m.coverWidth - (columns + 1) * m.minimumGap
        // Shared by the series of a FULL row, so a row's look does not
        // jump when a neighbour is added.
        let seriesCount = max(books.filter { $0.element.volumes > 1 }.count, 1)
        let share = free / CGFloat(seriesCount)
        let spines = books.map { spineWidths(volumes: $0.element.volumes, seed: $0.element.id,
                                             available: share) }
        let used = spines.flatMap { $0 }.reduce(0) { $0 + $1 + m.spineGap }
        let gap = (inner - columns * m.coverWidth - used) / (columns + 1)
        var cursor = x + gap
        var out: [ShelfSlot] = []
        for (book, widths) in zip(books, spines) {
            let cover = ShelfRect(x: cursor, y: base - m.coverHeight,
                                  width: m.coverWidth, height: m.coverHeight)
            cursor += m.coverWidth
            var list: [ShelfSpine] = []
            for (n, width) in widths.enumerated() {
                cursor += m.spineGap
                list.append(ShelfSpine(x: cursor, width: width,
                                       height: 0.94 + 0.05 * unit(book.element.id, salt: n + 31),
                                       volume: n + 2))
                cursor += width
            }
            out.append(ShelfSlot(
                id: book.element.id, index: book.offset, section: section, bay: bay, row: row,
                cover: cover, spines: list,
                hit: ShelfRect(x: cover.x - gap / 2, y: cover.y - m.headroom / 2,
                               width: cursor - cover.x + gap,
                               height: m.coverHeight + m.headroom / 2 + m.lipHeight)))
            cursor += gap
        }
        return out
    }

    /// Spine thicknesses for the volumes after the first, as many as fit.
    static func spineWidths(volumes: Int, seed: String, available: CGFloat) -> [CGFloat] {
        guard volumes > 1 else { return [] }
        var out: [CGFloat] = []
        var used: CGFloat = 0
        for n in 0..<(volumes - 1) {
            let width = 0.085 + 0.035 * unit(seed, salt: n)
            guard used + width + ShelfMetrics.spineGap <= available else { break }
            used += width + ShelfMetrics.spineGap
            out.append(width)
        }
        return out
    }

    /// A stable 0…1 for a string: the same book looks the same every time
    /// (`hashValue` is seeded per process).
    public static func unit(_ string: String, salt: Int = 0) -> CGFloat {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325 &+ UInt64(truncatingIfNeeded: salt) &* 0x9e37_79b9
        for byte in string.utf8 { h = (h ^ UInt64(byte)) &* 0x0000_0100_0000_01b3 }
        h ^= h >> 32
        return CGFloat(h % 10_000) / 9_999
    }

    // MARK: - Lookup

    /// Bookcases touching the x range, with `margin` more on both sides.
    public func bays(from minX: CGFloat, to maxX: CGFloat, margin: Int = 0) -> Range<Int> {
        guard !bays.isEmpty else { return 0..<0 }
        func index(_ x: CGFloat) -> Int {
            let raw = ((x - ShelfMetrics.sideMargin) / bayPitch).rounded(.down)
            guard raw.isFinite else { return 0 }
            return Int(min(max(raw, -1), CGFloat(bays.count)))
        }
        let lo = min(max(index(minX) - margin, 0), bays.count - 1)
        let hi = min(max(index(maxX) + margin, lo), bays.count - 1)
        return lo..<(hi + 1)
    }

    public func slot(atX x: CGFloat, y: CGFloat) -> ShelfSlot? {
        for b in bays(from: x, to: x) {
            if let hit = slots[bays[b].slots].first(where: { $0.hit.contains(x: x, y: y) }) {
                return hit
            }
        }
        return nil
    }

    public func bay(atX x: CGFloat) -> Int? {
        guard x >= 0, x <= width else { return nil }
        return bays(from: x, to: x).first
    }
}

// MARK: - Where a walk stops

public enum ShelfSnap {
    /// The horizontal stop nearest to `proposed` (left edge of the view, in
    /// wall units) for a view `visible` wide. Bookcases come to rest whole:
    /// the first of them at the view's left edge, so no cover is cut.
    /// Wider than the wall: centred (nil bound). `direction` (−1, 0, +1) is
    /// the way of a deliberate flick — it never ends on the bookcase it
    /// started from.
    public static func restX(proposed: CGFloat, start: CGFloat, direction: Int,
                             visible: CGFloat, layout: ShelfLayout) -> CGFloat {
        let maxX = layout.width - visible
        guard maxX > 0 else { return maxX / 2 }
        let stops = stops(visible: visible, layout: layout)
        var best = nearest(proposed, in: stops)
        if direction != 0 {
            let from = nearest(start, in: stops)
            if best == from { best = min(max(from + direction, 0), stops.count - 1) }
        }
        return stops[best]
    }

    /// All resting positions, ascending. The last one shows the wall's end.
    public static func stops(visible: CGFloat, layout: ShelfLayout) -> [CGFloat] {
        let maxX = max(layout.width - visible, 0)
        // Bookcases that fit whole side by side share the leftover evenly.
        let m = ShelfMetrics.self
        let whole = max(1, ((visible - m.postWidth) / layout.bayPitch + 0.001).rounded(.down))
        let slack = visible - (whole * layout.bayPitch + m.postWidth)
        var out: [CGFloat] = []
        for bay in layout.bays {
            let x = min(max(bay.x - m.postWidth - slack / 2, 0), maxX)
            if out.last.map({ x - $0 > 0.01 }) ?? true { out.append(x) }
        }
        return out
    }

    private static func nearest(_ x: CGFloat, in stops: [CGFloat]) -> Int {
        stops.indices.min { abs(stops[$0] - x) < abs(stops[$1] - x) } ?? 0
    }

    /// The vertical stop nearest to `proposed` (top edge of the view, wall
    /// units) for a view `visible` high: a row's light at the view's top
    /// edge, or either end.
    public static func restY(proposed: CGFloat, visible: CGFloat, bay: ShelfBay,
                             height: CGFloat) -> CGFloat {
        let maxY = height - visible
        guard maxY > 0 else { return maxY / 2 }
        var stops: [CGFloat] = [0, maxY]
        for row in bay.rows.dropFirst() where row.top < maxY { stops.append(row.top - 0.02) }
        return stops.min { abs($0 - proposed) < abs($1 - proposed) } ?? 0
    }
}

// MARK: - Signs

public enum ShelfSign {
    /// What a bookcase in the middle of a section says: the first
    /// characters of its first and last title ("さ 〜 た"), or the item
    /// numbers when those do not tell the bookcases apart ("16 〜 30").
    public static func range(first: String, last: String, numbers: ClosedRange<Int>) -> String {
        func initial(_ s: String) -> String? {
            s.first { $0.isLetter || $0.isNumber }.map { String($0).uppercased() }
        }
        if let a = initial(first), let b = initial(last), a != b { return "\(a) 〜 \(b)" }
        return numbers.lowerBound == numbers.upperBound
            ? "\(numbers.lowerBound)" : "\(numbers.lowerBound) 〜 \(numbers.upperBound)"
    }
}

/// How thick a book of `pages` pages is (wall units).
public enum ShelfThickness {
    public static func of(pages: Int) -> CGFloat {
        min(0.05 + 0.0013 * CGFloat(max(pages, 0)), 0.36)
    }
}
