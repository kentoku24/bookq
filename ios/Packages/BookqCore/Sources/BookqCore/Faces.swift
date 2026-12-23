import Foundation

/// What is on screen at once: one page, or a right and a left page.
public struct Face: Hashable, Sendable {
    /// The page read first; the right-hand one of a pair.
    public let first: Int
    public let count: Int

    public init(first: Int, count: Int) {
        self.first = first
        self.count = count
    }

    public var pages: Range<Int> { first..<(first + count) }
    public var last: Int { first + count - 1 }
}

/// The reader's own word on a page and the one after it.
@frozen public enum Pin: Sendable, Hashable {
    /// They face each other.
    case together
    /// They do not.
    case apart
}

/// How the pages of a volume pair up.
///
/// The cover stands alone and a double-page scan fills a face by itself, but
/// nothing marks inserted title pages, missing blanks or drawings split over
/// two files; counting pages alone gets those wrong for the rest of the
/// volume. So every way of pairing the whole volume is scored by how well the
/// pages sit where it puts them — margins and panels lean toward one hand, a
/// split drawing runs across the gutter — and the best one wins. Leaving a
/// page without a partner costs, except at the ends where it is normal.
public enum Spreads {
    static let loneCost = 2.6
    static let loneCostAtEnds = 0.4
    static let pinWeight = 100.0

    public static func singles(_ count: Int) -> [Face] {
        (0..<count).map { Face(first: $0, count: 1) }
    }

    /// `pins[i]` speaks about page `i` and the page after it.
    public static func faces(_ pages: [Page], measured: Bool, pins: [Int: Pin] = [:]) -> [Face] {
        let n = pages.count
        guard n > 0 else { return [] }
        let lean = pages.map { measured && !$0.isWide ? $0.lean : 0 }
        var best = [Double](repeating: -.infinity, count: n + 1)
        var width = [Int](repeating: 0, count: n + 1)
        best[0] = 0

        func reach(_ j: Int, _ score: Double, _ count: Int) {
            if width[j] == 0 || score > best[j] + 1e-9 {
                best[j] = score
                width[j] = count
            }
        }
        for i in 0..<n {
            let here = best[i]
            if pages[i].isWide {
                reach(i + 1, here, 1)
                continue
            }
            // A lone last page is commoner than a lone page after the cover.
            let cost = i == n - 1 ? loneCostAtEnds : i <= 1 ? loneCostAtEnds + 0.05 : loneCost
            if i == 0 {
                reach(1, here + 0.6, 1)
                reach(1, here - lean[0] - 0.2, 1)
            } else {
                reach(i + 1, here - cost - 0.3, 1)
                reach(i + 1, here - lean[i] - cost, 1)
                reach(i + 1, here + lean[i] - cost - 0.3, 1)
            }
            if i + 1 < n, !pages[i + 1].isWide {
                var score = lean[i] - lean[i + 1] + (measured ? pages[i].join : 0)
                switch pins[i] {
                case .together: score += pinWeight
                case .apart: score -= pinWeight
                case nil: break
                }
                reach(i + 2, here + score, 2)
            }
        }
        var faces: [Face] = []
        var end = n
        while end > 0 {
            faces.append(Face(first: end - width[end], count: width[end]))
            end -= width[end]
        }
        return faces.reversed()
    }

    /// Whether `face` can be shown at all: a double-page scan takes no partner.
    public static func allows(_ face: Face, in pages: [Page]) -> Bool {
        face.first >= 0 && face.last < pages.count
            && (face.count == 1 || !face.pages.contains { pages[$0].isWide })
    }

    /// The pins that make `face` stand, and the ones that would contradict it.
    public static func correction(_ face: Face, pageCount: Int) -> (set: [Int: Pin], clear: [Int]) {
        if face.count == 2 {
            return ([face.first: .together], [face.first - 1, face.first + 1].filter { $0 >= 0 })
        }
        var set: [Int: Pin] = [:]
        if face.first > 0 { set[face.first - 1] = .apart }
        if face.first + 1 < pageCount { set[face.first] = .apart }
        return (set, [])
    }

    /// The faces page `page` could belong to instead, the current one first.
    public static func alternatives(for page: Int, in pages: [Page], now: Face) -> [Face] {
        var out = [now]
        func offer(_ f: Face) {
            if allows(f, in: pages), !out.contains(f) { out.append(f) }
        }
        for p in now.pages { offer(Face(first: p, count: 2)) }
        offer(Face(first: now.first - 1, count: 2))
        for p in now.pages { offer(Face(first: p, count: 1)) }
        return out
    }
}
