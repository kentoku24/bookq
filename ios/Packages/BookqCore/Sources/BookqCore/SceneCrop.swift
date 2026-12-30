import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Which 16:9 strip of a page stands for the scene the reader stopped at:
/// a tier of panels, as wide as the drawing. All lengths are fractions of
/// the page, from its top left.
public struct SceneCrop: Equatable, Sendable {
    /// Width over height of the strip, in pixels.
    public static let aspect = 16.0 / 9
    /// Edges closer than this belong to one tier.
    private static let shortestTier = 0.12
    /// The first tier is what the eye looks for; another one has to have
    /// this many times as much in it to be shown instead.
    private static let clearlyMore = 1.35

    let left: Double
    let width: Double
    let height: Double
    /// Where the strip may start: once per tier, top to bottom, never empty.
    let tops: [Double]
    /// How much of the page the picture shows, from the top.
    private let visible: Double

    /// `opensBook`: the first page of a volume, a cover rather than panels.
    /// `visible` is below 1 for a picture that stops before the page's foot.
    public init(pageWidth: Double, pageHeight: Double, trim: PageMargins = .none,
                cuts: [Double] = [], opensBook: Bool = false, visible: Double = 1) {
        func fraction(_ x: Double) -> Double { min(max(x, 0), 1) }
        let page = pageWidth > 0 && pageHeight > 0 ? pageWidth / pageHeight : 1
        let visible = visible > 0 ? min(visible, 1) : 1

        var margins = (left: fraction(trim.left), right: fraction(trim.right))
        // A nearly blank page: its one small mark would fill the card.
        if 1 - margins.left - margins.right < 0.5 { margins = (0, 0) }
        let drawn = 1 - margins.left - margins.right
        var width = drawn
        var height = drawn * page / Self.aspect
        if height > visible {
            // A page wider than the strip is narrowed, not squeezed.
            width *= visible / height
            height = visible
        }
        self.left = margins.left + (drawn - width) / 2
        self.width = width
        self.height = height
        self.visible = visible

        if opensBook {
            tops = [(visible - height) * 0.28]
            return
        }
        let top = fraction(trim.top)
        var edges = [top]
        var last = top
        for cut in cuts + [1 - fraction(trim.bottom)] where cut - last > Self.shortestTier {
            edges.append(cut)
            last = cut
        }
        if edges.count < 3 {
            edges = [top] + [top + height, top + height * 2].filter { $0 < 1 } + [1]
        }
        let all = zip(edges, edges.dropFirst()).map { from, to in
            let start = to - from > height ? from : (from + to - height) / 2
            return min(max(start, 0), 1 - height)
        }
        let shown = all.filter { $0 + height <= visible + 1e-9 }
        tops = shown.isEmpty ? [0] : shown
    }

    /// The strip to show. `change` says how much changes in each row of the
    /// picture, top to bottom; without it the first tier is shown.
    public func rect(change: [Double] = []) -> CGRect {
        var top = tops[0]
        if tops.count > 1, !change.isEmpty {
            let amounts = tops.map { amount(change, from: $0) }
            var most = 0
            for i in amounts.indices where amounts[i] > amounts[most] { most = i }
            if amounts[most] > amounts[0] * Self.clearlyMore { top = tops[most] }
        }
        return CGRect(x: left, y: top, width: width, height: height)
    }

    /// The mean of the rows the strip starting at `top` covers.
    private func amount(_ change: [Double], from top: Double) -> Double {
        let rows = Double(change.count) / visible
        let from = min(max(Int(top * rows), 0), change.count - 1)
        let to = min(max(Int((top + height) * rows), from + 1), change.count)
        return change[from..<to].reduce(0, +) / Double(to - from)
    }
}
