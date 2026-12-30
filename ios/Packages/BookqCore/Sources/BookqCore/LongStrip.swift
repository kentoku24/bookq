import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// A page far taller than it is wide (a webtoon): drawn at a width its
/// lettering can be read at and moved through downwards, instead of being
/// fitted whole into the screen.
///
/// One value describes one such page on one screen: how large it is drawn,
/// where a tap stops, and how a place on it translates to and from a depth
/// (the distance above the screen's top edge over the page's full height),
/// which means the same on every screen. All of that is counted on what is
/// left of the page where its margins are cut off (`crop`).
public struct LongStrip: Equatable, Sendable {
    /// Drawn width.
    public let width: CGFloat
    /// Drawn height of the whole page.
    public let height: CGFloat
    /// How much of the page the screen shows.
    public let screenHeight: CGFloat
    /// How much of it is read at a time: `screenHeight`, or less while
    /// another screen that shows less follows along.
    public let window: CGFloat
    /// Where the steps of a tap come to rest, from the top down; never empty.
    public let stops: [CGFloat]
    /// The part of the page that is drawn.
    public let crop: PageCrop

    // MARK: Which pages

    /// The widest a page may be, as a share of its height.
    public static let widestAspectRatio: CGFloat = 0.4

    /// A page without a known size is an ordinary one.
    public static func isLongStrip(width: Int, height: Int) -> Bool {
        guard width > 0, height > 0 else { return false }
        return isLongStrip(aspectRatio: CGFloat(width) / CGFloat(height))
    }

    public static func isLongStrip(aspectRatio: CGFloat?) -> Bool {
        guard let aspectRatio else { return false }
        return aspectRatio > 0 && aspectRatio <= widestAspectRatio
    }

    // MARK: Size

    /// The whole width of an upright screen. On a wide one that would leave
    /// less than half the width to be seen at a time, so the page is held to
    /// the screen's height there.
    public static func displayWidth(in screen: CGSize) -> CGFloat {
        min(screen.width, max(screen.height * 0.9, 480))
    }

    /// The page on `screen`. While `otherScreen` shows it too, a step only
    /// counts what both of them show. `cuts` are the gutters between panels,
    /// as fractions of the height, in order. `cut` is what the page loses of
    /// its margins here; the other screen shows them.
    public init(aspectRatio: CGFloat, screen: CGSize, cuts: [Double] = [],
                otherScreen: CGSize? = nil, cut: PageMargins? = nil) {
        let width = Self.displayWidth(in: screen)
        let page = SpreadPlacement.longStrip(.init(aspectRatio: aspectRatio, cut: cut), width: width)
        let height = page.frame.height
        var window = screen.height
        if let otherScreen, otherScreen.width > 0, otherScreen.height > 0, aspectRatio > 0 {
            let otherHeight = Self.displayWidth(in: otherScreen) / aspectRatio
            window = min(window, otherScreen.height / otherHeight / page.crop.height * height)
        }
        self.init(width: width, height: height, screenHeight: screen.height, window: window,
                  cuts: cuts.map(page.crop.heightShown(ofPage:)), crop: page.crop)
    }

    public init(width: CGFloat, height: CGFloat, screenHeight: CGFloat,
                window: CGFloat? = nil, cuts: [Double] = [], crop: PageCrop = .whole) {
        let window = window ?? screenHeight
        self.width = width
        self.height = height
        self.screenHeight = screenHeight
        self.window = window
        self.crop = crop
        stops = Self.stops(height: height, window: window, cuts: cuts)
    }

    // MARK: Depth

    public var maxOffset: CGFloat { max(height - window, 0) }

    public func depth(atOffset y: CGFloat) -> Double {
        guard height > 0 else { return 0 }
        return Double(min(max(y, 0), maxOffset) / height)
    }

    /// The same on the whole page.
    public func depthOnPage(atOffset y: CGFloat) -> Double {
        crop.heightOnPage(ofShown: depth(atOffset: y))
    }

    /// Within 0...`maxOffset`: a depth kept from a screen that sees less at a
    /// time can lie past the end of this one.
    public func offset(atDepth depth: Double) -> CGFloat {
        min(max(CGFloat(depth) * height, 0), maxOffset)
    }

    // MARK: Pieces

    /// The picture is held in this many equal pieces, none taller than the
    /// screen.
    public var pieceCount: Int {
        guard screenHeight > 0, height.isFinite else { return 1 }
        return max(Int((height / screenHeight).rounded(.up)), 1)
    }

    /// The pieces that lie at least partly between two heights.
    public func pieces(from top: CGFloat, to bottom: CGFloat) -> Range<Int> {
        let count = pieceCount
        guard height > 0, bottom > top else { return 0..<0 }
        let piece = height / CGFloat(count)
        let first = min(max(Int((top / piece).rounded(.down)), 0), count)
        let end = min(max(Int((bottom / piece).rounded(.up)), first), count)
        return first..<end
    }

    /// The pieces on a screen whose top edge is at `y`.
    public func piecesSeen(at y: CGFloat) -> Range<Int> {
        pieces(from: y, to: y + screenHeight)
    }

    /// The pieces to have ready there: one more screen ahead and half a
    /// screen back. Never more than five, and one more still fits in five
    /// screens.
    public func piecesKept(at y: CGFloat) -> Range<Int> {
        pieces(from: y - screenHeight / 2, to: y + screenHeight * 2)
    }

    /// The pieces to have while the page slides from `y` to `target`: all
    /// that comes by, and those already held that are to be kept there.
    /// Never more than five screens of them; a longer slide gives up where
    /// it comes from.
    public func pieces(slidingFrom y: CGFloat, to target: CGFloat,
                       holding isHeld: (Int) -> Bool) -> Range<Int> {
        let passing = pieces(from: min(y, target), to: max(y, target) + screenHeight)
        guard height > 0 else { return passing }
        let most = Int(5 * screenHeight * CGFloat(pieceCount) / height)
        guard passing.count <= most else {
            return target > y ? passing.upperBound - most..<passing.upperBound
                : passing.lowerBound..<passing.lowerBound + most
        }
        let kept = piecesKept(at: target)
        var first = passing.lowerBound, end = passing.upperBound
        while end - first < most, end < kept.upperBound, isHeld(end) { end += 1 }
        while end - first < most, first > kept.lowerBound, isHeld(first - 1) { first -= 1 }
        return first..<end
    }

    // MARK: Steps

    /// Where the next step rests, counted from what is on screen — a finger
    /// may have left the page anywhere. nil: the page is done, turn it.
    public func stop(after y: CGFloat) -> CGFloat? {
        if let next = stops.first(where: { $0 > y + leastMove }) { return next }
        // However little is left to see, it must not be passed over.
        guard let last = stops.last, last > y + Self.arrived else { return nil }
        return last
    }

    public func stop(before y: CGFloat) -> CGFloat? {
        if let previous = stops.last(where: { $0 < y - leastMove }) { return previous }
        guard let first = stops.first, first < y - Self.arrived else { return nil }
        return first
    }

    /// A step that moves the page by less than this looks like no step.
    private var leastMove: CGFloat { window * 0.08 }
    /// This close to a stop is at it.
    private static let arrived: CGFloat = 2

    /// The page read in rows of at most `window`. A row ends at the last
    /// gutter that leaves it at least 0.4 of a window; without one it takes
    /// the whole window and the next row repeats its last 15%, so that a line
    /// cut in two is seen whole. Each stop shows its row in the middle.
    private static func stops(height: CGFloat, window: CGFloat, cuts: [Double]) -> [CGFloat] {
        guard height.isFinite, window.isFinite, window > 0, height > window else { return [0] }
        let gutters = cuts.map { CGFloat($0) * height }
        var out: [CGFloat] = []
        func rest(on row: ClosedRange<CGFloat>) {
            let centred = (row.lowerBound + row.upperBound - window) / 2
            let y = whole(min(max(centred, 0), height - window))
            if out.last.map({ y - $0 >= arrived }) ?? true { out.append(y) }
        }
        var top: CGFloat = 0
        while height - top > window * 1.02 {
            let within = (top + window * 0.4)...(top + window)
            if let gutter = gutters.last(where: { within.contains($0) }) {
                rest(on: top...gutter)
                top = gutter
            } else {
                rest(on: top...within.upperBound)
                top = within.upperBound - window * 0.15
            }
        }
        rest(on: top...height)
        return out
    }

    /// Rounded, with the error of the sums above taken off first: a stop at
    /// exactly half a point must not depend on it.
    private static func whole(_ y: CGFloat) -> CGFloat {
        ((y * 1024).rounded() / 1024).rounded()
    }
}

extension PageFacts {
    public var isLongStrip: Bool { LongStrip.isLongStrip(width: width, height: height) }
}
