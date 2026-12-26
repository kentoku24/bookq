import Foundation

/// The reader's own word on a page and the one after it. The raw value is
/// what `/api/v1/reader-state` keeps under the first of the two
/// (`PageNote.pin`).
@frozen public enum PagePin: String, Sendable {
    /// They face each other.
    case together
    /// They do not.
    case apart
}

/// How the pages of a chapter pair up. A face is what is on screen at once:
/// one page or two, as a range of the chapter's pages counted from 0.
///
/// The cover stands alone, and a double-page scan or a long strip fills a
/// face by itself, but nothing marks inserted title pages, missing blanks or
/// drawings split over two files; counting pages alone gets those wrong for
/// the rest of the chapter. So every way of pairing all pages is scored by
/// how well they sit where it puts them — margins and panels lean toward one
/// hand, a split drawing runs across the gutter — and the best one wins.
/// Leaving a page without a partner costs, except at the ends, where it is
/// normal.
public enum Spreads {
    static let loneCost = 2.6
    static let loneCostAtEnds = 0.4
    /// More than all that the server measures could ever weigh against it.
    static let pinWeight = 100.0

    /// What counts about a page here.
    public struct Page: Equatable, Sendable {
        /// `PageFacts.lean` and `PageFacts.join`, positive for the first
        /// page of a pair (`PairEvidence.direction`).
        public var lean: Double
        public var join: Double
        /// Shares a face with no other page.
        public var isLone: Bool

        public init(lean: Double = 0, join: Double = 0, isLone: Bool = false) {
            self.lean = lean
            self.join = join
            self.isLone = isLone
        }
    }

    /// - Parameters:
    ///   - hasCover: page 0 is the cover of a volume.
    ///   - pins: `pins[i]` speaks about page `i` and the page after it.
    public static func faces(_ pages: [Page], hasCover: Bool, pins: [Int: PagePin] = [:]) -> [Range<Int>] {
        let n = pages.count
        // The best score of the pages before `i`, and how many the last face
        // of that pairing has.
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
            let here = best[i], page = pages[i]
            if page.isLone {
                reach(i + 1, here, 1)
                continue
            }
            if i == 0, hasCover {
                reach(1, here + 0.6, 1)
                reach(1, here - page.lean - 0.2, 1)
            } else {
                // A lone last page is commoner than one near the start.
                let cost = i == n - 1 ? loneCostAtEnds : i <= 1 ? loneCostAtEnds + 0.05 : loneCost
                reach(i + 1, here - cost - 0.3, 1)
                reach(i + 1, here - page.lean - cost, 1)
                reach(i + 1, here + page.lean - cost - 0.3, 1)
            }
            guard i + 1 < n, !pages[i + 1].isLone else { continue }
            var score = page.lean - pages[i + 1].lean + page.join
            switch pins[i] {
            case .together: score += pinWeight
            case .apart: score -= pinWeight
            case nil: break
            }
            reach(i + 2, here + score, 2)
        }

        var faces: [Range<Int>] = []
        var end = n
        while end > 0 {
            faces.append(end - width[end]..<end)
            end -= width[end]
        }
        return faces.reversed()
    }

    /// The pins that make `face` stand, and the pages whose own would
    /// contradict it.
    public static func correction(to face: Range<Int>,
                                  pageCount: Int) -> (set: [Int: PagePin], clear: [Int]) {
        let first = face.lowerBound
        if face.count == 2 {
            return ([first: .together],
                    [first - 1, first + 1].filter { $0 >= 0 && $0 < pageCount })
        }
        var set: [Int: PagePin] = [:]
        if first > 0 { set[first - 1] = .apart }
        if first + 1 < pageCount { set[first] = .apart }
        return (set, [])
    }

    /// The faces the pages of `now` could stand in, `now` first; at most
    /// four.
    public static func alternatives(to now: Range<Int>, in pages: [Page]) -> [Range<Int>] {
        var out = [now]
        func offer(_ face: Range<Int>) {
            guard face.lowerBound >= 0, face.upperBound <= pages.count, !out.contains(face),
                  face.count == 1 || !pages[face].contains(where: \.isLone) else { return }
            out.append(face)
        }
        for page in now { offer(page..<page + 2) }
        offer(now.lowerBound - 1..<now.lowerBound + 1)
        for page in now { offer(page..<page + 1) }
        return Array(out.prefix(4))
    }
}

extension Spreads {
    /// A scan of two pages at once. A little wider than high does not make
    /// it one.
    public static func isDoublePage(aspectRatio: CGFloat) -> Bool {
        aspectRatio > 1.05
    }
}

extension PageFacts {
    public var isDoublePage: Bool {
        width > 0 && height > 0
            && Spreads.isDoublePage(aspectRatio: CGFloat(width) / CGFloat(height))
    }
}
