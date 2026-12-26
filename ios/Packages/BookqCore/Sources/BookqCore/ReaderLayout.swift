import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

// Pure layout / intent / prefetch math for the UIKit reader engine
// (iOS reader rewrite, spec 2026-12-15 §4). Everything here is
// deterministic and UIKit-free so `swift test` pins it on macOS and
// Linux; the engine only feeds it numbers and acts on the answers.

/// Reading direction of the pager. Raw values are what
/// `ReaderPreferences` persists, so they must never change.
@frozen public enum ReadingDirection: String, Codable, Sendable, CaseIterable {
    /// Manga order: spread 0 sits at the RIGHT end of the strip and the
    /// book advances leftwards.
    case rightToLeft = "rtl"
    case leftToRight = "ltr"
}

/// Slot geometry of the horizontal paging strip: `count` spreads laid
/// out side by side in slots of `pitch` points.
///
/// UIScrollView's `contentOffset.x` only grows rightwards, so the
/// direction lives entirely in the spread↔slot mapping. In RTL, spread 0
/// takes the rightmost slot; reaching the next spread then means the
/// offset decreases, which is a finger drag to the right — the manga
/// convention the web touch handler and `PageTurnMath` already use.
/// Keeping the mapping here (instead of e.g. flipping the scroll view
/// with a transform) leaves the native paging physics untouched.
public struct PagerStrip: Equatable, Sendable {
    public var count: Int
    public var pitch: CGFloat
    public var direction: ReadingDirection

    public init(count: Int, pitch: CGFloat, direction: ReadingDirection) {
        self.count = count
        self.pitch = pitch
        self.direction = direction
    }

    /// Scroll content width. 0 for an empty strip or a degenerate pitch
    /// so the scroll view never receives a negative content size.
    public var contentWidth: CGFloat {
        guard count > 0, pitch > 0 else { return 0 }
        return CGFloat(count) * pitch
    }

    /// Slot (left-to-right position) of `spread`. Not clamped: the
    /// mapping is pure arithmetic so it stays the exact inverse of
    /// `spreadPosition(atOffsetX:)` even outside the book.
    public func slot(of spread: Int) -> Int {
        switch direction {
        case .rightToLeft: return count - 1 - spread
        case .leftToRight: return spread
        }
    }

    /// `contentOffset.x` that shows `spread` settled in the viewport.
    public func offsetX(of spread: Int) -> CGFloat {
        CGFloat(slot(of: spread)) * pitch
    }

    /// Continuous spread position for a `contentOffset.x` (e.g. 2.4 while
    /// a turn is in flight). In RTL a growing x means a SHRINKING spread
    /// position. Offsets outside the content (bounce) extrapolate
    /// linearly instead of clamping, so the engine can still tell how far
    /// past an edge the user pulled. A non-positive pitch has no
    /// geometry and answers 0.
    public func spreadPosition(atOffsetX x: CGFloat) -> CGFloat {
        guard pitch > 0 else { return 0 }
        let slotPosition = x / pitch
        switch direction {
        case .rightToLeft: return CGFloat(count - 1) - slotPosition
        case .leftToRight: return slotPosition
        }
    }

    /// The spread whose slot holds content x-coordinate `x` — what a tap
    /// at `x` landed on — or nil outside the content (a margin with no
    /// page) or for a degenerate strip.
    public func spread(atContentX x: CGFloat) -> Int? {
        guard count > 0, pitch > 0, x.isFinite, x >= 0, x < contentWidth else { return nil }
        let slot = min(Int(x / pitch), count - 1)
        switch direction {
        case .rightToLeft: return count - 1 - slot
        case .leftToRight: return slot
        }
    }

    /// A tap on the page showing in the left (`onLeft`) or right margin of
    /// a peek strip: one turn toward that side. Judged by the side of the
    /// screen, not by comparing spreads — through a burst of taps the
    /// strip trails the target, so the page under the finger is often the
    /// target itself and the turn was lost to the centre zone.
    public func turn(towardMarginOnLeft onLeft: Bool) -> TapIntent {
        onLeft == (direction == .rightToLeft) ? .next : .previous
    }

    /// Spreads to keep built around continuous position `position`: ±2,
    /// so the next swipe finds its pages ready. A peek strip shows its
    /// slots in the margins and covers the screen beyond its neighbours:
    /// building only ±1 there made the page two away pop in at the edge
    /// when a turn began. nil for an empty strip.
    public func materializedSpreads(around position: CGFloat) -> ClosedRange<Int>? {
        guard count > 0, position.isFinite else { return nil }
        let p = min(max(position, -3), CGFloat(count + 2))
        let lo = max(Int(p.rounded(.down)) - 2, 0)
        let hi = min(Int(p.rounded(.up)) + 2, count - 1)
        return lo <= hi ? lo...hi : nil
    }

    /// Spread nearest to `x`, clamped to `0...count-1` (0 for an empty
    /// strip). The engine reports a spread change as soon as this flips,
    /// i.e. when a drag crosses the midpoint between two slots.
    public func nearestSpread(atOffsetX x: CGFloat) -> Int {
        guard count > 0 else { return 0 }
        let position = spreadPosition(atOffsetX: x)
        // NaN (a garbage offset) would otherwise trap in Int(_:).
        guard !position.isNaN else { return 0 }
        // Clamp in floating point first: a huge or infinite offset must
        // not trap in the Int conversion.
        let clamped = min(max(position.rounded(), 0), CGFloat(count - 1))
        return Int(clamped)
    }

    /// The spread a paging drag comes to rest on under the web's commit
    /// rule (`PageTurnMath.commitDirection`: a flick whose projected end
    /// covers half a slot, or travel of min(10% of a slot, 70 pt)), or nil
    /// when the rule does not commit — the scroll view's own paging then
    /// decides, as before.
    ///
    /// `startOffsetX` is where the drag began, `offsetX` where the finger
    /// let go and `velocityX` the release velocity (pt/s), all in
    /// `contentOffset.x` terms. Travel and the projected coast
    /// (`PageTurnMath.projectedDistance`) are measured towards higher
    /// spreads, so the rule reads the same in both reading directions,
    /// and against one slot (`pitch`) — the distance a turn moves the
    /// strip. A committed release settles on the first spread past the
    /// released position in the committed direction: a drag already more
    /// than a slot along goes on to the next spread, and a flick back
    /// against a short drag returns to the spread it started from.
    /// Clamped into the book; nil for an empty strip or garbage input.
    public func releaseSpread(startOffsetX: CGFloat, offsetX: CGFloat,
                              velocityX: CGFloat) -> Int? {
        guard count > 0, pitch > 0, startOffsetX.isFinite, offsetX.isFinite,
              velocityX.isFinite else { return nil }
        let start = spreadPosition(atOffsetX: startOffsetX)
        let position = spreadPosition(atOffsetX: offsetX)
        // Towards higher spreads: in RTL the offset shrinks as the book
        // advances.
        let forwardVelocity = direction == .rightToLeft ? -velocityX : velocityX
        let translation = (position - start) * pitch
        let predicted = translation + PageTurnMath.projectedDistance(velocity: forwardVelocity)
        guard let commit = PageTurnMath.commitDirection(translation: translation,
                                                        predicted: predicted,
                                                        viewWidth: pitch) else { return nil }
        // Within 0.1% of a slot is sitting on that spread (offset ÷ pitch
        // rounding noise must not push a release on to the next one).
        let tolerance: CGFloat = 0.001
        let rounded = position.rounded()
        let resting = abs(position - rounded) < tolerance ? rounded : position
        var target = commit > 0 ? resting.rounded(.up) : resting.rounded(.down)
        // A flick that has not moved the strip off its spread still turns.
        if target == resting, abs(resting - start) < tolerance { target += CGFloat(commit) }
        return Int(min(max(target, 0), CGFloat(count - 1)))
    }
}

/// Piecewise-linear centreline geometry of the landscape single-page
/// peek strip. The scroll view still pages in uniform slots (`PagerStrip`),
/// but neighbouring page centres are their real widths apart. These
/// conversions translate a continuous spread position into points along
/// the book's page-centre line and back, so render-server animations can
/// move the strip by the distance the eye actually travels.
///
/// `step(i)` is the centre-to-centre distance from spread `i` to
/// spread `i + 1` and is consulted only for valid neighbours. Positions
/// outside the book extrapolate at `endPitch`, the uniform distance the
/// strip uses while bouncing past either end. Degenerate input has no
/// geometry and maps to 0, matching `PagerStrip`.
public enum PeekStripCenterline {
    private static func validStep(_ step: CGFloat, endPitch: CGFloat) -> CGFloat {
        step.isFinite && step > 0 ? step : endPitch
    }

    /// Points along the centreline at continuous spread position
    /// `position`, with spread 0 at 0 and higher spreads in positive x.
    public static func centerlineOffset(
        atSpreadPosition position: CGFloat,
        count: Int,
        endPitch: CGFloat,
        step: (Int) -> CGFloat
    ) -> CGFloat {
        guard position.isFinite, count > 0, endPitch.isFinite, endPitch > 0 else { return 0 }
        if position <= 0 { return position * endPitch }
        let last = count - 1
        guard last > 0 else { return position * endPitch }

        if position >= CGFloat(last) {
            var offset: CGFloat = 0
            for i in 0..<last {
                offset += validStep(step(i), endPitch: endPitch)
            }
            return offset + (position - CGFloat(last)) * endPitch
        }
        // Positive and below `last`, so this floating-point position is
        // already inside the valid Int range.
        let whole = Int(position.rounded(.down))
        var offset: CGFloat = 0
        for i in 0..<whole {
            offset += validStep(step(i), endPitch: endPitch)
        }
        return offset + (position - CGFloat(whole))
            * validStep(step(whole), endPitch: endPitch)
    }

    /// Inverse of `centerlineOffset(atSpreadPosition:count:endPitch:step:)`.
    public static func spreadPosition(
        atCenterlineOffset offset: CGFloat,
        count: Int,
        endPitch: CGFloat,
        step: (Int) -> CGFloat
    ) -> CGFloat {
        guard offset.isFinite, count > 0, endPitch.isFinite, endPitch > 0 else { return 0 }
        if offset <= 0 { return offset / endPitch }
        let last = count - 1
        guard last > 0 else { return offset / endPitch }

        var centreline: CGFloat = 0
        for i in 0..<last {
            let width = validStep(step(i), endPitch: endPitch)
            let next = centreline + width
            if offset < next {
                return CGFloat(i) + (offset - centreline) / width
            }
            centreline = next
        }
        return CGFloat(last) + (offset - centreline) / endPitch
    }

    /// Signed centreline distance from spread position `from` to `to`
    /// (positive towards higher spread indices).
    public static func distance(
        fromSpreadPosition from: CGFloat,
        toSpreadPosition to: CGFloat,
        count: Int,
        endPitch: CGFloat,
        step: (Int) -> CGFloat
    ) -> CGFloat {
        centerlineOffset(atSpreadPosition: to, count: count, endPitch: endPitch, step: step)
            - centerlineOffset(atSpreadPosition: from, count: count, endPitch: endPitch, step: step)
    }
}

/// The critically damped spring that carries programmatic page turns
/// (taps, keys, VoiceOver) to their spread. The engine runs one `step`
/// per display-link frame on the strip's offset relative to the target
/// spread's offset; a new tap only moves the target, so the spring keeps
/// its velocity instead of restarting from rest.
///
/// Each step is the exact solution of x'' = -ω²x - 2ωx' over `dt`, not a
/// numeric integration, so it is stable at any frame rate. The spring
/// never crosses its target while `velocity + ω × displacement` has the
/// sign of `displacement` (or is 0): the spring only decays that sum, a
/// chase that starts from rest satisfies it, re-targeting further along
/// the way only grows it, and re-targeting behind the strip (a reversal)
/// satisfies it outright. The one move that can carry momentum briefly
/// past the target is pulling a queued target back short of the strip's
/// own travel (two quick turns, then one back).
public enum PagerSpring {
    /// Stiffness (rad/s). A one-spread turn visually lands in ≈ 0.25 s
    /// and comes fully to rest in ≈ 0.35–0.45 s, depending on the width.
    public static let omega: Double = 24
    /// Longest frame integrated in one step. A display-link hitch longer
    /// than this advances the turn by this much, so the strip slows down
    /// with the hitch instead of jumping.
    public static let maxFrameInterval: Double = 1.0 / 30
    /// The spring stops once it is closer than this (pt) to the target…
    public static let restDistance: Double = 0.5
    /// …and slower than this (pt/s).
    public static let restSpeed: Double = 20

    public struct State: Equatable, Sendable {
        /// Strip offset minus the target spread's offset (pt).
        public var displacement: Double
        /// d(displacement)/dt (pt/s).
        public var velocity: Double

        public init(displacement: Double, velocity: Double) {
            self.displacement = displacement
            self.velocity = velocity
        }

        /// Close and slow enough to snap onto the target and stop.
        public var isAtRest: Bool {
            abs(displacement) < PagerSpring.restDistance
                && abs(velocity) < PagerSpring.restSpeed
        }
    }

    /// `state` advanced by `dt` seconds. `dt` is clamped to
    /// `0...maxFrameInterval`; a non-finite or non-positive `dt` (a
    /// repeated or garbage frame timestamp) leaves the state unchanged.
    public static func step(_ state: State, dt: Double,
                            omega: Double = PagerSpring.omega) -> State {
        guard dt.isFinite, dt > 0, omega.isFinite, omega > 0 else { return state }
        let t = min(dt, maxFrameInterval)
        let x = state.displacement
        let v = state.velocity
        let decay = exp(-omega * t)
        let drive = v + omega * x
        return State(displacement: (x + drive * t) * decay,
                     velocity: (v - omega * drive * t) * decay)
    }
}

/// One programmatic turn in motion: the spring's exact state, kept here
/// instead of read back from the scroll view every frame. A scroll view
/// rounds its offset to device pixels, so fed back, the last steps — each
/// under a pixel — were rounded away: the strip sat a pixel or two short of
/// its page with the spring never at rest, and the turn never finished
/// (every turn on a 120 Hz screen; at any rate on a 1× one).
public struct PagerChase: Equatable, Sendable {
    /// The spread the turn heads for.
    public private(set) var target: Int
    /// d(offset)/dt (pt/s).
    public private(set) var velocity: Double
    /// Offset minus the target's offset (pt); nil until the next step takes
    /// it from where the strip is (a new turn, a new target, a jump).
    public private(set) var displacement: Double?

    public init(target: Int) {
        self.target = target
        velocity = 0
        displacement = nil
    }

    /// Farthest distance (spreads) a spring may carry the strip on its own;
    /// farther jumps are made instant to one spread short of the target.
    public static let maxAnimatedSpreads: Double = 2

    /// Where a turn to `target` starts: the current position, unless it is
    /// more than `maxDistance` spreads away — then one spread short of the
    /// target (farther pages are jumped over, not slid past).
    public static func startPosition(from current: Double, to target: Int,
                                     maxDistance: Double = maxAnimatedSpreads) -> Double {
        guard current.isFinite, maxDistance.isFinite, maxDistance >= 0 else { return current }
        let distance = Double(target) - current
        guard abs(distance) > maxDistance else { return current }
        return Double(target) - (distance > 0 ? 1 : -1)
    }

    /// A further turn while this one slides: the momentum carries over and
    /// the distance is measured anew from where the strip is.
    public mutating func retarget(_ spread: Int) {
        target = spread
        displacement = nil
    }

    /// The strip was moved by other means (a jump closer to the target):
    /// start over from rest where it now is.
    public mutating func restart() {
        velocity = 0
        displacement = nil
    }

    /// Advances by `dt`. `offset` (the strip's) is read only when no exact
    /// displacement is held. Returns the offset to show, or nil once at rest
    /// — the caller then snaps the strip onto `targetOffset`.
    public mutating func step(offset: Double, targetOffset: Double, dt: Double) -> Double? {
        let start = PagerSpring.State(displacement: displacement ?? (offset - targetOffset),
                                      velocity: velocity)
        let next = PagerSpring.step(start, dt: dt)
        guard !next.isAtRest else { return nil }
        displacement = next.displacement
        velocity = next.velocity
        return targetOffset + next.displacement
    }
}

/// What a single tap on the reader means.
@frozen public enum TapIntent: Equatable, Sendable {
    case next
    case previous
    case toggleChrome
    /// Back to 1× (a center tap while zoomed).
    case resetZoom
    /// Deliberately nothing (an edge tap while zoomed).
    case none
}

/// Tap verdict for the reader engine, built on `zoneAction` so the
/// 30/40/30 zones and the `tapForwardLeft` mapping stay byte-identical
/// to the web client (`zoneActionAt`); a tap exactly on 0.30 or 0.70 is
/// center. While zoomed an edge tap does nothing: the user is inspecting
/// a page and an accidental tap must not throw the zoom away by turning.
/// The center goes back to 1× — the web's zoomed center zone ("back to
/// 1.0") and, with no double-tap zoom, the one-handed way out of a zoom;
/// the next center tap toggles the chrome again.
public func tapIntent(frac: Double, tapForwardLeft: Bool, zoomed: Bool) -> TapIntent {
    switch zoneAction(frac: frac, tapForwardLeft: tapForwardLeft) {
    case .toggleChrome:
        return zoomed ? .resetZoom : .toggleChrome
    case .turn(let delta):
        if zoomed { return .none }
        if delta > 0 { return .next }
        if delta < 0 { return .previous }
        return .none
    }
}

/// Downscaled-decode sizing for the image pipeline. Decoding at display
/// size (instead of a full 4000px scan) is what keeps page turns from
/// paying for megabytes of bitmap the screen cannot show.
public enum DecodeMath {
    /// Most pixels one decode may produce: 12 MP, 48 MB as RGBA. The box
    /// alone has no ceiling — a 3× iPhone zoomed 3× asks for 3840×8064,
    /// and a 4000×6000 scan fits it at 22 MP (88 MB) a page, two of them
    /// in a spread. 12 MP keeps two zoomed pages within a third of the
    /// 288 MB page budget, so the 1× prefetch window is not evicted; no
    /// display-size (1×) decode reaches it — a 13" iPad's portrait page
    /// is about 6 MP — so only deep zoom is capped.
    public static let maxDecodePixels: CGFloat = 12_000_000

    /// Pixel size of `source` aspect-fitted into `box` (both in pixels),
    /// at most `maxDecodePixels`. Never upscales — upscaling costs memory
    /// and adds no detail. The result is rounded to whole pixels and at
    /// least 1×1. When either size has a non-positive (or non-finite)
    /// dimension there is nothing meaningful to fit, so `source` comes
    /// back unchanged.
    public static func fitPixelSize(source: CGSize, box: CGSize) -> CGSize {
        let dims = [source.width, source.height, box.width, box.height]
        guard dims.allSatisfy({ $0.isFinite && $0 > 0 }) else { return source }
        let pixelCap = (maxDecodePixels / (source.width * source.height)).squareRoot()
        let scale = min(box.width / source.width, box.height / source.height, 1, pixelCap)
        var width = max((source.width * scale).rounded(), 1)
        var height = max((source.height * scale).rounded(), 1)
        if width * height > maxDecodePixels {
            // Rounding up on both sides can cross the cap by a row.
            width = max((source.width * scale).rounded(.down), 1)
            height = max((source.height * scale).rounded(.down), 1)
        }
        return CGSize(width: width, height: height)
    }

    /// Value for ImageIO's `kCGImageSourceThumbnailMaxPixelSize`: the
    /// longer side of the fitted size, rounded up, at least 1. ImageIO
    /// sizes thumbnails by their longest edge, so this one number
    /// reproduces `fitPixelSize` exactly.
    public static func maxPixelSize(source: CGSize, box: CGSize) -> Int {
        let fit = fitPixelSize(source: source, box: box)
        let longest = max(fit.width, fit.height).rounded(.up)
        guard longest.isFinite, longest >= 1 else { return 1 }
        // A corrupt header can claim absurd dimensions; clamp before the
        // Int conversion so it degrades instead of trapping.
        return Int(min(longest, CGFloat(Int32.max)))
    }

    /// Largest multiple of the display-size decode box used while zoomed.
    /// Past 3× the extra pixels cost far more memory than the eye gains.
    public static let maxZoomResolutionFactor: CGFloat = 3

    /// Decode-box multiplier for a page held at `zoomScale`: a page settled
    /// at 1.5× or more is decoded again at box × min(zoom, 3) so detail
    /// holds up; below that the display-size decode is sharp enough. Both
    /// readers (solo engine and paired view) use this one rule.
    public static func zoomResolutionFactor(forZoomScale zoomScale: CGFloat) -> CGFloat {
        guard zoomScale.isFinite, zoomScale >= 1.5 else { return 1 }
        return min(zoomScale, maxZoomResolutionFactor)
    }
}

/// Which pages to warm around the spread being read.
public enum PrefetchPlan {
    /// Which way through the book the reader last turned — not the page
    /// layout (`ReadingDirection`). The prefetch window leans this way, so
    /// paging back through a book warms the pages before it as eagerly as
    /// reading on warms the pages after it.
    @frozen public enum Heading: Equatable, Sendable {
        /// Towards higher spread indices (reading on).
        case forward
        /// Towards lower spread indices (paging back).
        case backward

        /// The heading of a move from spread `from` to spread `to`; nil
        /// when the spread did not change.
        public init?(from: Int, to: Int) {
            if to > from {
                self = .forward
            } else if to < from {
                self = .backward
            } else {
                return nil
            }
        }

        /// +1 towards higher spread indices, -1 towards lower ones.
        public var step: Int { self == .forward ? 1 : -1 }
    }

    /// Global page indices to prefetch around `spread`, nearest first.
    /// `ahead` and `behind` count spreads relative to `heading`: `s`,
    /// then for k = 1, 2, …: the k-th spread in the heading (while
    /// k ≤ ahead) followed by the k-th spread against it (while
    /// k ≤ behind). Heading forward with the defaults that is s, s+1,
    /// s-1, s+2, s-2, s+3, s+4; heading backward it is the mirror image
    /// s, s-1, s+1, s-2, s+2, s-3, s-4. Each step checks the heading
    /// side first because the next turn most likely continues the last
    /// one, and the pipeline serves equal-priority work in submission
    /// order. `spread` is clamped into the book first, out-of-range
    /// neighbours are skipped, and each spread contributes its pages in
    /// order (spreads never hold spacers). Duplicates are dropped keeping
    /// the first occurrence. Empty for a work with no spreads.
    public static func pages(around spread: Int, in work: ReaderWork,
                             heading: Heading = .forward,
                             ahead: Int = 4, behind: Int = 2) -> [Int] {
        let n = work.spreads.count
        guard n > 0 else { return [] }
        let s = min(max(spread, 0), n - 1)
        let lead = max(ahead, 0)
        let trail = max(behind, 0)
        let step = heading.step

        var order = [s]
        let reach = max(lead, trail)
        if reach > 0 {
            for k in 1...reach {
                if k <= lead { order.append(s + k * step) }
                if k <= trail { order.append(s - k * step) }
            }
        }

        var seen = Set<Int>()
        var result: [Int] = []
        for sp in order where sp >= 0 && sp < n {
            for page in work.spreads[sp] where seen.insert(page).inserted {
                result.append(page)
            }
        }
        return result
    }
}

extension ReaderWork {
    /// First real page (global index) of the chapter after the one
    /// `globalIdx` belongs to; nil on the last chapter. `assemble` puts a
    /// padding spacer BEFORE a boundary, so `boundaries[c]` normally is
    /// the chapter's first real page already; the scan only matters for
    /// a chapter without pages, which is skipped so the jump always lands
    /// on something readable.
    public func nextChapterFirstPage(after globalIdx: Int) -> Int? {
        let ci = chapterInfo(at: globalIdx).chapterIdx
        var c = ci + 1
        while c < boundaries.count {
            if let page = firstRealPage(ofChapter: c) { return page }
            c += 1
        }
        return nil
    }

    /// First real page (global index) of the chapter before the one
    /// `globalIdx` belongs to; nil on the first chapter. Page-less
    /// chapters are skipped, mirroring `nextChapterFirstPage(after:)`.
    public func previousChapterFirstPage(before globalIdx: Int) -> Int? {
        let ci = chapterInfo(at: globalIdx).chapterIdx
        var c = ci - 1
        while c >= 0 {
            if let page = firstRealPage(ofChapter: c) { return page }
            c -= 1
        }
        return nil
    }

    /// True on the final spread (or past it, or for an empty work) —
    /// where "next" means the end of the book rather than a page turn.
    public func isLastSpread(_ s: Int) -> Bool {
        s >= spreads.count - 1
    }

    /// First non-spacer global index inside chapter `c`'s range
    /// `[boundaries[c], boundaries[c+1])` (the last chapter runs to the
    /// end of `images`). nil when the chapter holds no real page.
    private func firstRealPage(ofChapter c: Int) -> Int? {
        guard boundaries.indices.contains(c) else { return nil }
        let start = max(boundaries[c], 0)
        let end = min(c + 1 < boundaries.count ? boundaries[c + 1] : images.count,
                      images.count)
        guard start < end else { return nil }
        for i in start..<end where !images[i].isSpacer { return i }
        return nil
    }
}
