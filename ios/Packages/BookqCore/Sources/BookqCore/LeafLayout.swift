import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Where a spread's pages lie: fitted with `ReaderWork.spreadFit` (one
/// height, width = ratio × height), centred in `box`, on whole pixels. In a
/// right-to-left book the spread's first page is on the right, as on paper.
///
/// The strip's `SpreadView` and the page turn both place pages with this, so
/// a page does not move when the one hands over to the other.
public enum SpreadPlacement {
    /// One frame per page, in the order of the pages. Empty when there is
    /// nothing to place.
    public static func frames(aspectRatios: [CGFloat], direction: ReadingDirection,
                              in box: CGRect, gap: CGFloat, scale: CGFloat) -> [CGRect] {
        guard box.width > 0, box.height > 0, !aspectRatios.isEmpty else { return [] }
        let scale = max(scale, 1)
        let fit = ReaderWork.spreadFit(ars: aspectRatios, gap: gap, in: box.size)
        func align(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
        var x = box.minX + (box.width - fit.width) / 2
        let y = align(box.minY + (box.height - fit.height) / 2)
        let height = align(fit.height)
        var frames = [CGRect](repeating: .zero, count: aspectRatios.count)
        // Left-to-right placement order: manga puts the first page right.
        let order = direction == .rightToLeft
            ? Array(aspectRatios.indices.reversed()) : Array(aspectRatios.indices)
        for i in order {
            let width = aspectRatios[i] * fit.height
            let minX = align(x)
            frames[i] = CGRect(x: minX, y: y, width: align(x + width) - minX, height: height)
            x += width + gap
        }
        return frames
    }
}

/// A page seen from the spine: `u` is the distance from it, whichever side
/// the page lies on; `y` is the screen's.
public struct LeafPrint: Equatable, Sendable {
    public let page: Int
    public let minU: Double
    public let maxU: Double
    public let minY: Double
    public let maxY: Double
    /// The page's left edge, as it is read, is the one at the spine.
    public let leftAtSpine: Bool

    public var width: Double { maxU - minU }
    public var height: Double { maxY - minY }

    /// `share` of the way from this page's outline to `other`'s.
    fileprivate func outline(to other: LeafPrint, _ share: Double)
        -> (minU: Double, maxU: Double, minY: Double, maxY: Double) {
        func mix(_ a: Double, _ b: Double) -> Double { a + (b - a) * share }
        return (mix(minU, other.minU), mix(maxU, other.maxU),
                mix(minY, other.minY), mix(maxY, other.maxY))
    }

    /// The part of the page inside an outline.
    fileprivate func cut(to o: (minU: Double, maxU: Double, minY: Double, maxY: Double)) -> LeafPrint? {
        let cut = LeafPrint(page: page, minU: max(minU, o.minU), maxU: min(maxU, o.maxU),
                            minY: max(minY, o.minY), maxY: min(maxY, o.maxY),
                            leftAtSpine: leftAtSpine)
        return cut.width > 0 && cut.height > 0 ? cut : nil
    }
}

/// The sheet between two spreads: what is on its two faces, what lies under
/// it on either side, and where the spine is before and after the turn.
///
/// Two kinds of sheets:
/// - **Bound**, when either spread is a double one: the spine is between the
///   pages, and the next spread's first page is on the back. A single page
///   among double spreads (the cover, the last page of a chapter) is shown
///   in the middle of the screen, so the whole book shifts while the sheet
///   turns, as it does when a book is opened.
/// - **Loose**, from single page to single page: the pages behind each other
///   as in a pad, bound at the screen's edge. The back is blank, and a
///   turned sheet leaves the screen.
///
/// Horizontal positions are measured along the turn: they grow the way the
/// pages go over, to the right in a right-to-left book.
///
/// Pages are not all of one size: scans differ by a few points, and the
/// cover alone is shown larger than the two pages after it. The sheet
/// starts as large as the page on its front and lands as large as the one
/// on its back; what lies under it shows as much as the sheet would not
/// have hidden. So nothing pops in or out at either end of a turn.
public struct LeafLayout: Equatable, Sendable {
    /// A spread at rest: its pages and where they are on screen.
    public struct Spread: Equatable, Sendable {
        public var pages: [Int]
        public var frames: [CGRect]

        public init(pages: [Int], frames: [CGRect]) {
            self.pages = pages
            self.frames = frames
        }
    }

    /// The roll of paper in a turn, as a share of the page's width.
    static let roll = 0.55
    /// Travel over which a page under the sheet comes out to its full size,
    /// and at the end of which one goes: a tapped sheet has made it before
    /// the next tap, whose sheet shows the page in full.
    static let reveal = 0.35

    /// Where the spine is while the spread in front lies open, and when the
    /// one behind does.
    public let spineStart: Double
    public let spineEnd: Double
    /// Facing the reader before the turn.
    public let front: LeafPrint
    /// Facing the reader after it; nil is blank paper.
    public let back: LeafPrint?
    /// Under the sheet on the side it leaves.
    public let revealed: LeafPrint?
    /// On the side it comes down on.
    public let covered: LeafPrint?

    /// nil when a spread has no pages or no frames for them.
    public init?(from low: Spread, to high: Spread, direction: ReadingDirection,
                 screenWidth: CGFloat, gap: CGFloat) {
        guard let lowFirst = low.frames.first, let highFirst = high.frames.first,
              low.frames.count == low.pages.count, high.frames.count == high.pages.count,
              (low.frames + high.frames).allSatisfy({ $0.width > 0 && $0.height > 0 })
        else { return nil }
        let rightToLeft = direction == .rightToLeft
        let screen = Double(screenWidth)
        let halfGap = Double(gap) / 2

        func along(_ frame: CGRect) -> ClosedRange<Double> {
            let minX = Double(frame.minX), maxX = Double(frame.maxX)
            return rightToLeft ? minX...maxX : (screen - maxX)...(screen - minX)
        }
        // The first page of a double spread is on the side the sheets come
        // down on, the second on the side they leave.
        func spine(_ spread: Spread) -> Double {
            (along(spread.frames[0]).lowerBound + along(spread.frames[1]).upperBound) / 2
        }
        func print(_ spread: Spread, _ i: Int, spine: Double, turned: Bool) -> LeafPrint {
            let frame = spread.frames[i], range = along(frame)
            return LeafPrint(page: spread.pages[i],
                             minU: turned ? range.lowerBound - spine : spine - range.upperBound,
                             maxU: turned ? range.upperBound - spine : spine - range.lowerBound,
                             minY: Double(frame.minY), maxY: Double(frame.maxY),
                             leftAtSpine: turned == rightToLeft)
        }

        let lowIsDouble = low.pages.count > 1
        let highIsDouble = high.pages.count > 1
        let isBound = lowIsDouble || highIsDouble
        let start: Double, end: Double
        if isBound {
            start = lowIsDouble ? spine(low) : along(lowFirst).upperBound + halfGap
            end = highIsDouble ? spine(high) : along(highFirst).lowerBound - halfGap
        } else {
            start = screen
            end = screen
        }
        spineStart = start
        spineEnd = end
        front = print(low, lowIsDouble ? 1 : 0, spine: start, turned: false)
        back = isBound ? print(high, 0, spine: end, turned: true) : nil
        if highIsDouble {
            revealed = print(high, 1, spine: end, turned: false)
        } else {
            revealed = isBound ? nil : print(high, 0, spine: end, turned: false)
        }
        covered = lowIsDouble ? print(low, 0, spine: start, turned: true) : nil
    }

    // MARK: On its way

    /// The sheet with `leaf` where it is now.
    public struct Pose: Equatable, Sendable {
        public let sheet: CurlSheet
        /// Screen y of the sheet's top edge.
        public let top: Double
        public let fold: PaperFold
    }

    public func pose(of leaf: CurlLeaf) -> Pose {
        let outline = front.outline(to: back ?? front, leaf.travel)
        let sheet = CurlSheet(width: outline.maxU, height: outline.maxY - outline.minY,
                              roll: Self.roll * (outline.maxU - outline.minU),
                              margin: max(outline.minU, 0))
        return Pose(sheet: sheet, top: outline.minY,
                    fold: PaperFold(sheet: sheet, edge: leaf.edge * sheet.width,
                                    hold: leaf.hold * sheet.height,
                                    lean: PaperFold.lead(hold: leaf.hold) + leaf.lean))
    }

    /// What there is to see of the page under the sheet, when the sheet has
    /// made `travel` of its way: at first no more than the sheet hides.
    public func revealed(at travel: Double) -> LeafPrint? {
        revealed.flatMap { $0.cut(to: front.outline(to: $0, min(travel / Self.reveal, 1))) }
    }

    /// The same of the page the sheet comes down on: at last no more than
    /// the sheet hides.
    public func covered(at travel: Double) -> LeafPrint? {
        guard let back else { return covered }
        return covered.flatMap { $0.cut(to: $0.outline(to: back, max(1 - (1 - travel) / Self.reveal, 0))) }
    }

    /// The way of the sheet's outer edge.
    public var path: CurlPath {
        let end = back ?? front
        return CurlPath(start: spineStart - front.maxU, end: spineEnd + end.maxU,
                        widening: end.maxU - front.maxU)
    }

    /// Where the spine is now: every sheet in the air shifts the book by its
    /// share of the way (nothing, between two double spreads of one size).
    public static func spine(of run: [(layout: LeafLayout, leaf: CurlLeaf)]) -> Double {
        guard let first = run.first else { return 0 }
        return run.reduce(first.layout.spineStart) { x, item in
            x + item.leaf.travel * (item.layout.spineEnd - item.layout.spineStart)
        }
    }
}
