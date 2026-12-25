import Foundation

// How a folder stands on its parent's shelf (`ios/Bookq/Browse/Shelf/`):
// one element of the parent always represents one child folder, at any
// depth. Pages → a book. Numbered volumes → their first cover with the
// spines behind it. Anything else → a small bookcase holding what the
// child's own level shows, whose elements follow the same rule again.

extension BrowseModel {
    public enum ShelfForm: Equatable, Sendable {
        case book, volumes, bookcase
    }

    /// The form of one folder, from its subfolders alone.
    public static func shelfForm(_ node: TreeNode) -> ShelfForm {
        guard drillsDown(node) else { return .book }
        let inside = (node.children ?? []).filter(\.isFolder)
        guard inside.allSatisfy(hasOnlyImages),
              areVolumes(inside.map(\.name)) else { return .bookcase }
        return .volumes
    }

    /// Whether sibling folders are the parts of one work ("第01巻",
    /// "vol.2", "作品名 03") and not works of their own. Most of them must
    /// carry a number where a part's number goes; "番外編" among volumes
    /// changes nothing. A long list is judged by a sample: this runs for
    /// every folder of a level.
    public static func areVolumes(_ names: [String]) -> Bool {
        guard !names.isEmpty else { return false }
        let step = max(1, names.count / 8)
        let sample = stride(from: 0, to: names.count, by: step).prefix(8)
            .map { Array(splitDisplayName(names[$0]).leaf.precomposedStringWithCompatibilityMapping
                .lowercased()) }
        // What all of them start with ("作品名 "), up to the number: "vol1"
        // and "vol12" share "vol", not "vol1".
        var shared = 0
        if sample.count > 1, let first = sample.first {
            shared = sample.dropFirst().reduce(first.count) { n, name in
                min(n, zip(first, name).prefix { $0 == $1 }.count)
            }
            while shared > 0, first[shared - 1].isASCIIDigit { shared -= 1 }
        }
        let numbered = sample.filter { isNumbered($0, after: sample.count > 1 ? shared : nil) }.count
        return numbered * 2 > sample.count || (sample.count > 1 && numbered * 2 == sample.count)
    }

    private static let units: Set<Character> = ["巻", "話", "部", "章", "冊", "集", "号", "回", "編", "篇", "幕"]
    private static let kanjiDigits: Set<Character> = Set("〇一二三四五六七八九十百")
    private static let prefixes = ["volume", "vol", "v", "chapter", "chap", "ch", "episode", "ep", "part",
                                   "book", "no", "#"]

    /// `name` in lower case and compatibility form (full-width digits are
    /// plain ones). `after`: the length of what its siblings share.
    private static func isNumbered(_ name: [Character], after shared: Int?) -> Bool {
        // The number comes right after what the siblings share, or is all
        // there is.
        if let shared, shared < name.count, name[shared].isASCIIDigit { return true }
        if !name.isEmpty, name.allSatisfy(\.isASCIIDigit) { return true }
        // 第3巻, 3話, 第十二話 — a unit with a number before it. Kanji
        // numbers only behind 第: 千尋 and 六本木 are names.
        for i in name.indices where units.contains(name[i]) && i > 0 {
            var j = i
            while j > 0, name[j - 1] == " " { j -= 1 }
            let end = j
            while j > 0, name[j - 1].isASCIIDigit || name[j - 1] == "." { j -= 1 }
            if j < end { return true }
            while j > 0, kanjiDigits.contains(name[j - 1]) { j -= 1 }
            if j < end, j > 0, name[j - 1] == "第" { return true }
        }
        // 上巻, 下: the parts of a short work.
        if let first = name.first, "上中下前後".contains(first),
           name.count == 1 || units.contains(name[1]) { return true }
        // vol.3, ch-10 — at the start of a word.
        for i in name.indices where i == 0 || !name[i - 1].isASCIILetter {
            for prefix in prefixes where name[i...].starts(with: prefix) {
                let rest = name[(i + prefix.count)...].drop { " ._-#".contains($0) }
                if rest.first?.isASCIIDigit == true { return true }
            }
        }
        return false
    }
}

private extension Character {
    var isASCIIDigit: Bool { ("0"..."9").contains(self) }
    var isASCIILetter: Bool { ("a"..."z").contains(self) || ("A"..."Z").contains(self) }
}

/// A bookcase the size of a cover: the first bookcase of the child's own
/// level, drawn to scale. Opening it is walking up to it until it is that
/// bookcase — so what it holds, and where, must be exactly what the level
/// lays out.
public struct ShelfMiniature: Equatable, Sendable {
    /// How far the crown reaches above the first board.
    public static let crown: CGFloat = 0.11

    /// As many rows as columns (1, 2 or 3): that has the shape of a cover.
    public static func rows(columns: Int) -> Int { columns }
    /// The most any of them holds.
    public static let capacity = ShelfMetrics.columns * rows(columns: ShelfMetrics.columns)

    public let columns: Int
    /// Its size against the real bookcase: as high as a cover, or as wide.
    public let scale: CGFloat
    /// Where the child level's (0, 0) lies in the parent's units.
    public let x, y: CGFloat

    /// The bookcase of a level of `count` items, standing in a slot on the
    /// board in place of a cover.
    public init(in cover: ShelfRect, count: Int) {
        let m = ShelfMetrics.self
        columns = m.columns(for: count)
        let bottom = m.topMargin + m.signHeight + CGFloat(Self.rows(columns: columns)) * m.rowHeight
        let height = bottom - m.topMargin + Self.crown
        let width = m.bayPitch(columns: columns) + m.postWidth
        scale = min(m.coverHeight / height, m.coverWidth / width)
        x = cover.midX - (m.sideMargin + width / 2) * scale
        y = cover.maxY - bottom * scale
    }

    /// The child level's layout as far as the bookcase shows it. `books`:
    /// its first items, `count`: how many it has.
    public static func layout(_ books: [ShelfBook], count: Int) -> ShelfLayout {
        let columns = ShelfMetrics.columns(for: count), rows = rows(columns: columns)
        return ShelfLayout.make(sections: [Array(books.prefix(columns * rows))], columns: columns,
                                fittingRows: rows)
    }

    /// A rectangle of the child level, in the parent's units.
    public func outer(_ r: ShelfRect) -> ShelfRect {
        ShelfRect(x: x + r.x * scale, y: y + r.y * scale, width: r.width * scale, height: r.height * scale)
    }

    /// The other way round.
    public func inner(_ r: ShelfRect) -> ShelfRect {
        ShelfRect(x: (r.x - x) / scale, y: (r.y - y) / scale, width: r.width / scale, height: r.height / scale)
    }

    /// What a view `width` × `height` (the level's wall units) shows of a
    /// level of `count` items when one comes in: its start, centred where
    /// it is smaller than the view.
    public static func arrival(count: Int, width: CGFloat, height: CGFloat, fittingRows: Int) -> ShelfRect {
        let layout = ShelfLayout.make(
            sections: [(0..<count).map { ShelfBook(id: "\($0)") }],
            columns: ShelfMetrics.columns(for: count), fittingRows: fittingRows)
        return ShelfRect(x: min((layout.width - width) / 2, 0), y: min((layout.height - height) / 2, 0),
                         width: width, height: height)
    }
}
