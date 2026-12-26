import BookqCore
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Reports the taps of every finger on its own (`TapTracker`).
///
/// It only watches: it recognizes nothing, so it neither holds back nor
/// cancels the scroll views' pans and the pinches beside it. `onTap` runs
/// inside the finger's touch-up, with nothing left to wait for.
final class FingerTapRecognizer: UIGestureRecognizer {
    /// A finger tapped. `landed` is where it came down — what the reader
    /// aimed at — and `lifted` where it left, both in the view's coordinates.
    var onTap: ((_ landed: CGPoint, _ lifted: CGPoint) -> Void)?
    /// The page is enlarged: a short slide pans it.
    var isZoomed: () -> Bool = { false }
    /// Asked once for every finger that lands: it has stopped content that
    /// was moving by itself. That is all this finger does; the others tap.
    var stopsContent: () -> Bool = { false }

    /// The last finger has just lifted, and UIKit is still handing that round:
    /// a drag a scroll view reports now has no finger behind it.
    private(set) var isReleasing = false

    private var tracker = TapTracker<UITouch>()

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesEnded = false
    }

    /// The finger at `point` is dragging content: its touch-up is no tap.
    func fingerDragged(at point: CGPoint) {
        let distances = tracker.candidates.map { touch in
            let p = touch.location(in: view)
            return (touch, hypot(p.x - point.x, p.y - point.y))
        }
        // The dragging finger may be out of the running already; another
        // one that is just tapping must not take its place.
        guard let (touch, distance) = distances.min(by: { $0.1 < $1.1 }),
              distance <= TapTracker<UITouch>.slop else { return }
        tracker.cancelled(touch)
    }

    func pinchBegan() {
        tracker.pinchBegan()
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        // A secondary click of an iPad's pointer is no tap (nor was it one
        // to a tap recognizer).
        guard !event.buttonMask.contains(.secondary) else { return }
        for touch in touches where !stopsContent() {
            tracker.began(touch, at: touch.location(in: view), time: touch.timestamp)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches {
            tracker.moved(touch, to: touch.location(in: view), zoomed: isZoomed())
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        isReleasing = areAllUp(event)
        for touch in touches.sorted(by: { $0.timestamp < $1.timestamp }) {
            let lifted = touch.location(in: view)
            if let landed = tracker.ended(touch, at: lifted, time: touch.timestamp,
                                          zoomed: isZoomed()) {
                onTap?(landed, lifted)
            }
        }
        failOnceReleased()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        isReleasing = areAllUp(event)
        for touch in touches { tracker.cancelled(touch) }
        failOnceReleased()
    }

    override func reset() {
        super.reset()
        tracker = TapTracker()
        isReleasing = false
    }

    /// Also the fingers that are no tap any more count.
    private func areAllUp(_ event: UIEvent) -> Bool {
        event.touches(for: self)?.allSatisfy { $0.phase == .ended || $0.phase == .cancelled } ?? true
    }

    /// Failing ends this round for every finger still down, so it waits for
    /// the last one.
    private func failOnceReleased() {
        if isReleasing { state = .failed }
    }
}

extension UIPanGestureRecognizer {
    /// Whether the finger that lifts at `point` of `view` is the one that
    /// pans, and fast enough for a flick.
    func isFlicked(along axis: KeyPath<CGPoint, CGFloat>, byFingerAt point: CGPoint,
                   in view: UIView) -> Bool {
        let finger = location(in: view)
        return [.began, .changed, .ended].contains(state)
            && abs(velocity(in: self.view)[keyPath: axis]) > ReaderPagerController.flickVelocity
            && hypot(finger.x - point.x, finger.y - point.y) <= TapTracker<UITouch>.slop
    }
}
