import CoreGraphics
import Foundation

/// How much margin may be cut off, the same for the whole volume.
///
/// Every page is cut by what it has, but never by more than is usual for the
/// volume: a page with one small panel in the middle keeps its size next to
/// the others, and pages printed to the edge lose nothing.
public struct Cropping: Hashable, Sendable {
    /// Margins left standing so that the art does not touch the glass.
    static let air = 0.012
    static let most = 0.12

    public let limit: Margins

    public static let off = Cropping(limit: .none)

    public init(limit: Margins) { self.limit = limit }

    public init(pages: [Page]) {
        func usual(_ side: (Margins) -> Double) -> Double {
            let given = pages.map { side($0.trim) }.filter { $0 > 0.01 }.sorted()
            guard given.count * 4 >= pages.count, !given.isEmpty else { return 0 }
            // What nearly all pages have, not the middle one: then they are all
            // cut alike, and the art does not grow and shrink from turn to turn.
            return min(given[given.count / 5] + 0.005, Self.most)
        }
        limit = Margins(left: usual(\.left), top: usual(\.top),
                        right: usual(\.right), bottom: usual(\.bottom))
    }

    func margins(of page: Page) -> Margins {
        func cut(_ own: Double, _ most: Double) -> Double { max(0, min(own, most) - Self.air) }
        return Margins(left: cut(page.trim.left, limit.left), top: cut(page.trim.top, limit.top),
                       right: cut(page.trim.right, limit.right),
                       bottom: cut(page.trim.bottom, limit.bottom))
    }
}

/// Where one page goes on a face, and which part of it is shown.
public struct PageFrame: Hashable, Sendable {
    public let page: Int
    public let frame: CGRect
    /// Fractions of the page.
    public let crop: CGRect
}

/// A face fitted to the screen. Coordinates start at the face's own corner.
public struct FaceLayout: Hashable, Sendable {
    /// Right-hand page first, as read.
    public let pages: [PageFrame]
    public let size: CGSize

    /// `hairline` goes between two pages that only happen to face each other;
    /// the halves of one drawing touch. `amongPairs`: a page that stands alone
    /// between pairs is shown at their size, unless that wastes the screen.
    public init(face: Face, pages all: [Page], cropping: Cropping, in screen: CGSize,
                hairline: CGFloat, amongPairs: Bool = false) {
        guard screen.width > 0, screen.height > 0, all.indices.contains(face.first),
              all.indices.contains(face.last) else {
            pages = []
            size = .zero
            return
        }
        if face.count == 1 {
            let page = all[face.first]
            let m = cropping.margins(of: page)
            // Work in units of the page height.
            let a = page.aspect
            var x0 = m.left * a, x1 = (1 - m.right) * a
            var y0 = m.top, y1 = 1 - m.bottom
            if page.isStrip {
                // As wide as the screen, but on one that lies on its side no
                // wider than leaves a whole panel in view.
                let width = min(screen.width, max(screen.height * 0.9, 480))
                let scale = width / (x1 - x0)
                size = CGSize(width: width, height: (y1 - y0) * scale)
                pages = [PageFrame(page: face.first, frame: CGRect(origin: .zero, size: size),
                                   crop: CGRect(x: x0 / a, y: y0, width: (x1 - x0) / a, height: y1 - y0))]
                return
            }
            var scale = min(screen.width / (x1 - x0), screen.height / (y1 - y0))
            if amongPairs, !page.isWide {
                let paired = screen.width / 2 / (a * (1 - min(m.left, m.right)))
                if paired < scale, paired > scale * 0.8 { scale = paired }
            }
            // Paper is better than a black bar where there is room for it.
            Self.grow(&x0, &x1, to: screen.width / scale, limit: a)
            Self.grow(&y0, &y1, to: screen.height / scale, limit: 1)
            size = CGSize(width: (x1 - x0) * scale, height: (y1 - y0) * scale)
            pages = [PageFrame(page: face.first, frame: CGRect(origin: .zero, size: size),
                               crop: CGRect(x: x0 / a, y: y0, width: (x1 - x0) / a, height: y1 - y0))]
            return
        }
        // Two pages at the same height; only the outer margins may go, both
        // alike so that the gutter stays in the middle of the screen, and
        // top and bottom together so that the lines of panels stay level.
        let right = all[face.first], left = all[face.last]
        let mr = cropping.margins(of: right), ml = cropping.margins(of: left)
        let ar = right.aspect, al = left.aspect
        let outer = min(ml.left, mr.right)
        var x0 = outer * al, x1 = al + (1 - outer) * ar
        var y0 = min(mr.top, ml.top), y1 = 1 - min(mr.bottom, ml.bottom)
        let gap = right.join > 1 ? 0 : hairline
        let scale = min((screen.width - gap) / (x1 - x0), screen.height / (y1 - y0))
        Self.grow(&x0, &x1, to: (screen.width - gap) / scale, limit: al + ar)
        Self.grow(&y0, &y1, to: screen.height / scale, limit: 1)
        let h = (y1 - y0) * scale
        let wl = (al - x0) * scale, wr = (x1 - al) * scale
        size = CGSize(width: wl + gap + wr, height: h)
        pages = [
            PageFrame(page: face.first, frame: CGRect(x: wl + gap, y: 0, width: wr, height: h),
                      crop: CGRect(x: 0, y: y0, width: (x1 - al) / ar, height: y1 - y0)),
            PageFrame(page: face.last, frame: CGRect(x: 0, y: 0, width: wl, height: h),
                      crop: CGRect(x: x0 / al, y: y0, width: 1 - x0 / al, height: y1 - y0)),
        ]
    }

    /// Widen a...b around its middle toward `length`, staying in 0...limit.
    private static func grow(_ a: inout Double, _ b: inout Double, to length: Double, limit: Double) {
        guard length > b - a else { return }
        let want = min(length, limit)
        let extra = want - (b - a)
        let before = min(a, max(extra / 2, extra - (limit - b)))
        a -= before
        b = min(limit, a + want)
    }

    /// The scroll offsets a zoomed reader goes through: right page before
    /// left, upper tiers before lower, right before left. Steps end at the
    /// gutters between tiers when the page has any within reach.
    public func stops(zoom: CGFloat, in screen: CGSize, pages all: [Page]) -> [CGPoint] {
        let content = CGSize(width: size.width * zoom, height: size.height * zoom)
        let maxX = max(0, content.width - screen.width), maxY = max(0, content.height - screen.height)
        guard maxX > 0.5 || maxY > 0.5 else { return [.zero] }
        var out: [CGPoint] = []
        for p in pages {
            let f = CGRect(x: p.frame.minX * zoom, y: p.frame.minY * zoom,
                           width: p.frame.width * zoom, height: p.frame.height * zoom)
            let cuts = all[p.page].cuts
                .map { ($0 - p.crop.minY) / p.crop.height * f.height }
                .filter { $0 > 0 && $0 < f.height }
            for row in Self.rows(height: f.height, window: screen.height, cuts: cuts) {
                let y = min(max(f.minY + (row.lowerBound + row.upperBound - screen.height) / 2, 0), maxY)
                for x in Self.columns(f, window: screen.width) {
                    let stop = CGPoint(x: min(max(x, 0), maxX).rounded(), y: y.rounded())
                    if let l = out.last, abs(l.x - stop.x) < 2, abs(l.y - stop.y) < 2 { continue }
                    out.append(stop)
                }
            }
        }
        return out
    }

    /// `f` in pieces about as high as `window`, for a page too long to be drawn
    /// in one. They meet between panels where they can, and always on a line
    /// of the original, so that no seam shows.
    public static func pieces(of f: PageFrame, page: Page, window: CGFloat) -> [PageFrame] {
        guard page.isStrip, window > 0, f.frame.height > window * 1.5 else { return [f] }
        let lines = Double(page.height)
        func line(_ y: Double) -> Double { (y * lines).rounded() / lines }
        let step = window / f.frame.height * f.crop.height
        var edges = [f.crop.minY]
        while f.crop.maxY - edges.last! > step * 1.5 {
            let from = edges.last!
            let cut = page.cuts.last { $0 <= from + step * 1.3 && $0 >= from + step * 0.7 }
            edges.append(line(cut ?? from + step))
        }
        edges.append(f.crop.maxY)
        return zip(edges, edges.dropFirst()).map { a, b in
            func y(_ v: Double) -> Double { f.frame.minY + (v - f.crop.minY) / f.crop.height * f.frame.height }
            return PageFrame(page: f.page, frame: CGRect(x: f.frame.minX, y: y(a), width: f.frame.width, height: y(b) - y(a)),
                             crop: CGRect(x: f.crop.minX, y: a, width: f.crop.width, height: b - a))
        }
    }

    private static func rows(height: Double, window: Double, cuts: [Double]) -> [ClosedRange<Double>] {
        guard height > window * 1.02 else { return [0...height] }
        var out: [ClosedRange<Double>] = []
        var top = 0.0
        while height - top > window * 1.02 {
            // A step shorter than this wastes a tap; prefer cutting a panel.
            let reach = cuts.last { $0 <= top + window && $0 >= top + window * 0.4 }
            let bottom = reach ?? top + window
            out.append(top...bottom)
            // Without a gutter to stop at, show the last lines again.
            top = reach ?? bottom - window * 0.15
        }
        out.append(top...height)
        return out
    }

    /// Left edges of the window, right to left.
    private static func columns(_ f: CGRect, window: Double) -> [Double] {
        guard f.width > window * 1.02 else { return [f.midX - window / 2] }
        let n = Int((f.width / window - 0.02).rounded(.up))
        let step = (f.width - window) / Double(n - 1)
        return (0..<n).map { f.maxX - window - Double($0) * step }
    }
}
