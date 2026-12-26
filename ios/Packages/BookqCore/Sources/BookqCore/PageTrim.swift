import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// The part of a page that is shown, in fractions of the page.
public struct PageCrop: Hashable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public static let whole = PageCrop(x: 0, y: 0, width: 1, height: 1)

    /// A height given as a fraction of the page (a gutter between panels),
    /// as a fraction of what is shown. Outside 0...1 it was cut off.
    public func heightShown(ofPage y: Double) -> Double { (y - self.y) / height }

    /// The way back, for a screen that shows the whole page.
    public func heightOnPage(ofShown y: Double) -> Double { self.y + y * height }

    /// All of `other` is shown, too.
    public func contains(_ other: PageCrop) -> Bool {
        let slack = 1e-9
        return other.x >= x - slack && other.x + other.width <= x + width + slack
            && other.y >= y - slack && other.y + other.height <= y + height + slack
    }

    /// Where `other` lies while this part of the page fills `frame`: a
    /// picture of another part is put there, and what the two have in common
    /// stays in place.
    public func place(of other: PageCrop, in frame: CGRect) -> CGRect {
        let across = frame.width / width, down = frame.height / height
        return CGRect(x: frame.minX + (other.x - x) * across, y: frame.minY + (other.y - y) * down,
                      width: other.width * across, height: other.height * down)
    }
}

/// How much blank margin is cut off the pages of one volume.
///
/// Every page loses what it has, but never more than is usual for the
/// volume: a page with one small panel in the middle keeps its size next to
/// the others, and a page printed to the edge loses nothing.
public struct PageTrim: Hashable, Sendable {
    /// Paper left standing, so that the art does not touch the glass.
    static let air = 0.012
    static let most = 0.12
    /// A margin up to this is none.
    static let least = 0.01

    /// The most each side may lose, the same for the whole volume. nil:
    /// margins are left alone, and pages lie as they did before there was
    /// anything known about them.
    public let limit: PageMargins?

    public static let off = PageTrim(limit: nil)

    private init(limit: PageMargins?) { self.limit = limit }

    /// Facts that are still being measured cut nothing: the pages would
    /// change their size again and again while they are read.
    public init(facts: BookFacts?, isOn: Bool = true) {
        guard isOn, let facts, facts.complete else {
            self = .off
            return
        }
        func usual(_ side: (PageMargins) -> Double) -> Double {
            let given = facts.pages.map { side($0.trim) }.filter { $0 > Self.least }.sorted()
            guard !given.isEmpty, given.count * 4 >= facts.pages.count else { return 0 }
            // What nearly all pages have, not the middle one: then they are
            // all cut alike, and the art keeps its size from turn to turn.
            return min(given[given.count / 5] + 0.005, Self.most)
        }
        self.init(limit: PageMargins(left: usual(\.left), top: usual(\.top),
                                     right: usual(\.right), bottom: usual(\.bottom)))
    }

    /// What a page with `margins` loses; nil when nothing is cut at all.
    public func cut(_ margins: PageMargins) -> PageMargins? {
        guard let limit else { return nil }
        func cut(_ own: Double, _ limit: Double) -> Double { max(0, min(own, limit) - Self.air) }
        return PageMargins(left: cut(margins.left, limit.left), top: cut(margins.top, limit.top),
                           right: cut(margins.right, limit.right),
                           bottom: cut(margins.bottom, limit.bottom))
    }
}

/// Where the pages of a spread lie, and which part of each is shown.
///
/// The one place this is worked out: the frame on screen, the picture asked
/// for and the one drawn ahead have to agree to the pixel, or the picture is
/// stretched once more on its way to the screen.
public struct SpreadPlacement: Equatable, Sendable {
    public struct Page: Equatable, Sendable {
        /// From the spread's own top left corner.
        public var frame: CGRect
        public var crop: PageCrop
    }

    /// What there is to place.
    public struct Source: Equatable, Sendable {
        /// Width over height of the whole page.
        public var aspectRatio: CGFloat
        /// `PageTrim.cut`.
        public var cut: PageMargins?

        public init(aspectRatio: CGFloat, cut: PageMargins?) {
            self.aspectRatio = aspectRatio
            self.cut = cut
        }
    }

    public var size: CGSize
    /// In reading order, like the sources.
    public var pages: [Page]

    /// Fits `sources` (in reading order) into `screen`, `gap` between two
    /// pages. `amongPairs`: a page that stands alone between pairs is shown
    /// at their scale, unless that wastes the screen.
    public init(_ sources: [Source], direction: ReadingDirection, gap: CGFloat,
                in screen: CGSize, amongPairs: Bool = false) {
        let width = screen.width - gap * CGFloat(max(sources.count - 1, 0))
        guard !sources.isEmpty, width > 0, screen.height > 0,
              sources.allSatisfy({ $0.aspectRatio.isFinite && $0.aspectRatio > 0 }) else {
            size = .zero
            pages = sources.map { _ in Page(frame: .zero, crop: .whole) }
            return
        }
        // From here on in units of the page height, from left to right.
        let row = direction == .rightToLeft ? sources.reversed() : sources
        let ratios = row.map(\.aspectRatio)
        let cuts = row.map { $0.cut ?? .none }
        let whole = ratios.reduce(0, +)
        var left = cuts[0].left, right = cuts[row.count - 1].right
        if row.count > 1 {
            // Alike on both sides, so that the gutter stays in the middle.
            left = min(left, right)
            right = left
        }
        // The top and the bottom go together: rows of panels stay level.
        let top = cuts.map(\.top).min() ?? 0, bottom = cuts.map(\.bottom).min() ?? 0
        var x = Span(from: left * ratios[0], to: whole - right * ratios[row.count - 1])
        var y = Span(from: top, to: 1 - bottom)
        var scale = min(width / x.length, screen.height / y.length)
        if amongPairs, row.count == 1, row[0].cut != nil, whole < 1 {
            let paired = (screen.width - gap) / 2 / (whole * (1 - min(left, right)))
            if paired < scale, paired > scale * 0.8 { scale = paired }
        }
        // Paper is better than a black bar where there is room for it.
        x.grow(to: width / scale, within: whole)
        y.grow(to: screen.height / scale, within: 1)

        var placed: [Page] = []
        var edge: CGFloat = 0
        for (i, ratio) in ratios.enumerated() {
            let from = i == 0 ? x.from / ratio : 0
            let to = i == ratios.count - 1 ? 1 - (whole - x.to) / ratio : 1
            let shown = CGRect(x: edge, y: 0, width: (to - from) * ratio * scale,
                               height: y.length * scale)
            placed.append(Page(frame: shown, crop: PageCrop(x: from, y: y.from, width: to - from,
                                                            height: y.length)))
            edge = shown.maxX + gap
        }
        size = CGSize(width: edge - gap, height: y.length * scale)
        pages = direction == .rightToLeft ? placed.reversed() : placed
    }

    /// The same with every edge on a whole pixel. Two pages that meet between
    /// pixels then differ by one in width, and together still fit the screen.
    public func aligned(toScale scale: CGFloat) -> SpreadPlacement {
        func align(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
        var out = self
        out.size = CGSize(width: align(size.width), height: align(size.height))
        for i in pages.indices {
            let frame = pages[i].frame
            let left = align(frame.minX), top = align(frame.minY)
            out.pages[i].frame = CGRect(x: left, y: top, width: align(frame.maxX) - left,
                                        height: align(frame.maxY) - top)
        }
        return out
    }

    /// A page read downwards: what is left of it, `width` wide. Paper is not
    /// brought back.
    public static func longStrip(_ source: Source, width: CGFloat) -> Page {
        guard source.aspectRatio.isFinite, source.aspectRatio > 0 else {
            return Page(frame: .zero, crop: .whole)
        }
        let cut = source.cut ?? .none
        let crop = PageCrop(x: cut.left, y: cut.top, width: 1 - cut.left - cut.right,
                            height: 1 - cut.top - cut.bottom)
        let height = width / (source.aspectRatio * crop.width) * crop.height
        return Page(frame: CGRect(x: 0, y: 0, width: width, height: height), crop: crop)
    }

    private struct Span {
        var from: CGFloat
        var to: CGFloat
        var length: CGFloat { to - from }

        /// Widens around the middle toward `wanted`, staying in 0...`limit`.
        mutating func grow(to wanted: CGFloat, within limit: CGFloat) {
            guard wanted < limit else {
                from = 0
                to = limit
                return
            }
            let extra = wanted - length
            guard extra > 0 else { return }
            from -= min(from, max(extra / 2, extra - (limit - to)))
            to = min(limit, from + wanted)
        }
    }
}
