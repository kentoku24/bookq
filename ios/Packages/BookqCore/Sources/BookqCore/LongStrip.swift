import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Pure rules for very tall pages (webtoon strips): recognition, display
/// width, stage stops, and the depth kept across rotation and devices.
public enum LongStrip {
    /// Width at or below this fraction of the height is a strip.
    public static let maxAspectRatio: CGFloat = 0.4
    /// Overlap between consecutive stages without a panel cut.
    public static let overlapFraction: CGFloat = 0.15
    /// A stage whose cut lies in [0.4, 1.0] × the window ends at that cut.
    public static let cutLowerFraction: CGFloat = 0.4
    /// A page within this much beyond one window is a single stage.
    public static let singleStageAllowance: CGFloat = 1.02
    /// Stages that move less than this fraction of the window are skipped.
    public static let skipFraction: CGFloat = 0.08
    /// A remainder of at most this many points is "at the end".
    public static let endTolerance: CGFloat = 2

    public static func isLong(width: CGFloat, height: CGFloat) -> Bool {
        width.isFinite && height.isFinite && width > 0 && height > 0
            && width <= height * maxAspectRatio
    }

    public static func isLong(width: Int, height: Int) -> Bool {
        isLong(width: CGFloat(width), height: CGFloat(height))
    }

    /// Display width of a strip: at most the screen width, and on a screen
    /// lying on its side no wider than leaves a whole panel in view.
    public static func displayWidth(in screen: CGSize) -> CGFloat {
        min(screen.width, max(screen.height * 0.9, 480))
    }

    public static func displayHeight(sourceWidth: CGFloat, sourceHeight: CGFloat,
                                     in screen: CGSize) -> CGFloat {
        guard sourceWidth > 0, sourceHeight > 0, sourceWidth.isFinite, sourceHeight.isFinite
        else { return 0 }
        return displayWidth(in: screen) * sourceHeight / sourceWidth
    }

    public static func displaySize(sourceWidth: CGFloat, sourceHeight: CGFloat,
                                   in screen: CGSize) -> CGSize {
        CGSize(width: displayWidth(in: screen),
               height: displayHeight(sourceWidth: sourceWidth, sourceHeight: sourceHeight,
                                     in: screen))
    }

    /// Resting positions (points) of the stages for a strip of `height`
    /// shown through `window`, at `cuts` (fractions of the height).
    public static func stageStops(height: CGFloat, cuts: [Double] = [],
                                  window: CGFloat) -> [CGFloat] {
        guard height > 0, window > 0, height.isFinite, window.isFinite else { return [] }
        let maxScroll = max(0, height - window)
        let cutPositions = cuts
            .filter { $0.isFinite && $0 >= 0 && $0 <= 1 }
            .map { CGFloat($0) * height }
            .sorted()
        var stops: [CGFloat] = []
        func add(top: CGFloat, bottom: CGFloat) {
            let centered = (top + bottom - window) / 2
            let clamped = min(max(centered, 0), maxScroll)
            let r = clamped.rounded()
            if stops.last != r { stops.append(r) }
        }
        if height <= window * singleStageAllowance {
            add(top: 0, bottom: height)
            return stops
        }
        var top: CGFloat = 0
        while height - top > window * singleStageAllowance {
            let hi = top + window
            let lo = top + window * cutLowerFraction
            let reach = cutPositions.last { $0 <= hi && $0 >= lo }
            let bottom = reach ?? hi
            add(top: top, bottom: bottom)
            top = reach ?? (bottom - window * overlapFraction)
        }
        add(top: top, bottom: height)
        return stops
    }

    public static func stageStops(sourceWidth: CGFloat, sourceHeight: CGFloat,
                                  cuts: [Double], in screen: CGSize) -> [CGFloat] {
        stageStops(height: displayHeight(sourceWidth: sourceWidth, sourceHeight: sourceHeight,
                                         in: screen),
                   cuts: cuts, window: screen.height)
    }

    /// The next stage towards the end from a hand-moved `position`, or nil
    /// when the page turns. Stages that move at most 8% of the window are
    /// skipped; the last stage is never skipped while more than 2 pt remains.
    public static func next(from position: CGFloat, stops: [CGFloat],
                            window: CGFloat) -> CGFloat? {
        guard let last = stops.last else { return nil }
        if position >= last - endTolerance { return nil }
        let skip = window * skipFraction
        for stop in stops where stop > position + endTolerance {
            if stop == last { return stop }
            if stop - position <= skip { continue }
            return stop
        }
        return nil
    }

    /// The previous stage towards the start, or nil when the page turns.
    public static func previous(from position: CGFloat, stops: [CGFloat],
                                window: CGFloat) -> CGFloat? {
        guard let first = stops.first, stops.count > 0 else { return nil }
        if position <= first + endTolerance { return nil }
        let skip = window * skipFraction
        for stop in stops.reversed() where stop < position - endTolerance {
            if stop == first { return stop }
            if position - stop <= skip { continue }
            return stop
        }
        return first < position ? first : nil
    }

    /// The device-window length whose visible fraction of the device strip
    /// is no larger than the fraction visible on an external screen. Stage
    /// steps use this smaller window so the projection cannot jump over a
    /// band neither screen has shown. The result is in the device strip's
    /// points, not the external screen's.
    public static func stageWindow(deviceWindow: CGFloat, deviceFullHeight: CGFloat,
                                   externalWindow: CGFloat,
                                   externalFullHeight: CGFloat) -> CGFloat {
        guard deviceWindow > 0, deviceFullHeight > 0,
              externalWindow > 0, externalFullHeight > 0,
              deviceWindow.isFinite, deviceFullHeight.isFinite,
              externalWindow.isFinite, externalFullHeight.isFinite
        else { return deviceWindow }
        let deviceFraction = deviceWindow / deviceFullHeight
        let externalFraction = externalWindow / externalFullHeight
        return min(deviceWindow, min(deviceFraction, externalFraction) * deviceFullHeight)
    }

    /// Depth is the top of the window as a fraction of the strip's full height.
    public static func depth(position: CGFloat, fullHeight: CGFloat) -> Double {
        guard fullHeight > 0, fullHeight.isFinite, position.isFinite else { return 0 }
        return Double(min(max(position, 0), fullHeight) / fullHeight)
    }

    /// Logical position for a chosen depth, clamped only to the strip
    /// itself (0...fullHeight) and rounded to whole points. This is the
    /// value rotations preserve; whether a window can actually place its
    /// top there is a separate, visual question.
    public static func logicalPosition(depth: Double, fullHeight: CGFloat) -> CGFloat {
        guard fullHeight > 0, fullHeight.isFinite, depth.isFinite else { return 0 }
        let raw = CGFloat(depth) * fullHeight
        return min(max(raw, 0), fullHeight).rounded()
    }

    /// Position for a stored depth, clamped to 0...fullHeight − window and
    /// rounded to whole points.
    public static func position(depth: Double, fullHeight: CGFloat,
                                window: CGFloat) -> CGFloat {
        guard fullHeight > 0, fullHeight.isFinite, depth.isFinite else { return 0 }
        let maxScroll = max(0, fullHeight - max(window, 0))
        let raw = CGFloat(depth) * fullHeight
        return min(max(raw, 0), maxScroll).rounded()
    }

    /// "12パーセント" — the depth rounded to whole percent.
    public static func percent(depth: Double) -> Int {
        guard depth.isFinite else { return 0 }
        return Int((min(max(depth, 0), 1) * 100).rounded())
    }

    /// Offset of a long strip on an external screen at `depth` for a source
    /// of `sourceWidth` × `sourceHeight`.
    public static func externalOffset(depth: Double, sourceWidth: CGFloat,
                                      sourceHeight: CGFloat, in screen: CGSize) -> CGFloat {
        let height = displayHeight(sourceWidth: sourceWidth, sourceHeight: sourceHeight,
                                   in: screen)
        return position(depth: depth, fullHeight: height, window: screen.height)
    }
}
