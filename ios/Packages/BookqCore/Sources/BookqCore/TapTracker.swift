import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Tells taps from everything else fingers do on the reader, one finger at
/// a time.
///
/// Two thumbs drumming overlap: the second is down before the first is up.
/// A tap recognizer that looks at the hand as a whole takes that for a
/// two-finger touch and counts neither. Here every finger is judged on its
/// own when it lifts, so taps count in the order the fingers leave.
///
/// `ID` names a finger from its touch to its lift. Times are seconds on one
/// monotonic clock, points any fixed coordinate space.
public struct TapTracker<ID: Hashable> {
    /// A finger down this long or longer was resting or holding, not tapping.
    public static var holdTime: TimeInterval { 0.6 }
    /// How far a thumb may slide while it taps…
    public static var slop: CGFloat { 20 }
    /// …and while the page is enlarged, where a short slide pans it.
    public static var zoomedSlop: CGFloat { 12 }

    private struct Finger {
        var id: ID
        var point: CGPoint
        var time: TimeInterval
    }

    /// Fingers that may still turn out to tap, oldest first.
    private var down: [Finger] = []

    public init() {}

    /// The fingers on the glass that may still turn out to tap.
    public var candidates: [ID] { down.map(\.id) }

    public mutating func began(_ id: ID, at point: CGPoint, time: TimeInterval) {
        cancelled(id)
        down.append(Finger(id: id, point: point, time: time))
    }

    /// Too far once is too far for good: a finger that comes back to where
    /// it landed has still been dragged.
    public mutating func moved(_ id: ID, to point: CGPoint, zoomed: Bool) {
        guard let finger = down.first(where: { $0.id == id }) else { return }
        let travel = hypot(point.x - finger.point.x, point.y - finger.point.y)
        if travel > (zoomed ? Self.zoomedSlop : Self.slop) { cancelled(id) }
    }

    /// The finger lifted at `point`. Where it had landed when that was a
    /// tap, nil when it was not.
    public mutating func ended(_ id: ID, at point: CGPoint, time: TimeInterval,
                               zoomed: Bool) -> CGPoint? {
        moved(id, to: point, zoomed: zoomed)
        guard let finger = down.first(where: { $0.id == id }) else { return nil }
        cancelled(id)
        return time - finger.time < Self.holdTime ? finger.point : nil
    }

    /// The touch was taken away, or turned out to be something else.
    public mutating func cancelled(_ id: ID) {
        down.removeAll { $0.id == id }
    }

    /// The fingers on the glass are pinching: none of them is a tap any
    /// more, however short its touch. A finger that lands later is.
    public mutating func pinchBegan() {
        down = []
    }
}
