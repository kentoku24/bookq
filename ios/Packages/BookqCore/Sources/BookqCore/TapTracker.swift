import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Decides which fingers on the glass were taps.
///
/// One `UITapGestureRecognizer` counts one finger: if a second lands before
/// the first lifts, neither is a tap — a drum roll of two thumbs loses
/// taps. Here every finger is judged on its own, from the moment it lands
/// to the moment it lifts:
///
/// - down: remembers where and when;
/// - moved: further than the slack (`slack`, or `zoomedSlack` while the page
///   is enlarged) from the start means it is dragging, not tapping;
/// - lifted: a touch shorter than `maxDuration` is a tap at the place it
///   landed; taps come out in the order fingers lift;
/// - cancelled: never a tap;
/// - pinch began: every finger already down was part of something else, so
///   none of them count; fingers that land afterwards are judged anew.
///
/// Pure Foundation/CoreGraphics so the rules can be pinned by `swift test`.
public struct TapTracker {
    public struct Limits: Equatable, Sendable {
        /// A touch held at least this long (seconds) is not a tap.
        public var maxDuration: TimeInterval
        /// How far a finger may travel (pt) and still be a tap at 1×.
        public var slack: CGFloat
        /// The same while the page is enlarged (12 pt, as in #747).
        public var zoomedSlack: CGFloat

        public init(maxDuration: TimeInterval = 0.6, slack: CGFloat = 20,
                    zoomedSlack: CGFloat = 12) {
            self.maxDuration = maxDuration
            self.slack = slack
            self.zoomedSlack = zoomedSlack
        }
    }

    /// One counted tap: the finger and where it landed.
    public struct Tap: Equatable {
        public var id: AnyHashable
        public var location: CGPoint

        public init(id: AnyHashable, location: CGPoint) {
            self.id = id
            self.location = location
        }
    }

    public var limits: Limits
    /// Whether the page is enlarged now: a tap may not slide more than
    /// `limits.zoomedSlack` instead of `limits.slack`.
    public var zoomed: Bool

    private struct Touch {
        var start: CGPoint
        var time: TimeInterval
    }
    private var down: [AnyHashable: Touch] = [:]

    public init(limits: Limits = Limits(), zoomed: Bool = false) {
        self.limits = limits
        self.zoomed = zoomed
    }

    /// A finger touched the glass at `location`.
    public mutating func touchBegan(_ id: AnyHashable, at location: CGPoint,
                                    time: TimeInterval) {
        down[id] = Touch(start: location, time: time)
    }

    /// A finger moved; past the slack it stops being a candidate tap.
    public mutating func touchMoved(_ id: AnyHashable, to location: CGPoint) {
        guard let touch = down[id] else { return }
        let slack = zoomed ? limits.zoomedSlack : limits.slack
        let dx = location.x - touch.start.x
        let dy = location.y - touch.start.y
        if hypot(dx, dy) > slack {
            down[id] = nil
        }
    }

    /// A finger lifted at `time`; a tap when it stayed within slack and
    /// was held for less than `limits.maxDuration`.
    public mutating func touchEnded(_ id: AnyHashable, time: TimeInterval) -> Tap? {
        guard let touch = down.removeValue(forKey: id) else { return nil }
        let elapsed = time - touch.time
        guard elapsed >= 0, elapsed < limits.maxDuration else { return nil }
        return Tap(id: id, location: touch.start)
    }

    /// UIKit cancelled the touch (a gesture took it over): never a tap.
    public mutating func touchCancelled(_ id: AnyHashable) {
        down[id] = nil
    }

    /// A pinch began: every finger down now belongs to it. New touches
    /// after this are judged on their own.
    public mutating func pinchBegan() {
        down.removeAll()
    }

    /// Forget every finger (for instance after a drag took over).
    public mutating func forget() {
        down.removeAll()
    }
}
