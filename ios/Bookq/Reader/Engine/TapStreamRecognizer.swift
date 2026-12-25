import UIKit

/// Forwards every touch to `TapTracker` as it lands, moves, lifts or is
/// cancelled. Unlike `UITapGestureRecognizer` it does not collapse two
/// overlapping fingers into one failed tap: each finger is judged on its
/// own by `TapTracker`, and clicks on controls never reach it
/// (`gestureRecognizer(_:shouldReceive:)` in the controller).
@MainActor
final class TapStreamRecognizer: UIGestureRecognizer {
    var onBegan: ((ObjectIdentifier, CGPoint, TimeInterval) -> Void)?
    var onMoved: ((ObjectIdentifier, CGPoint) -> Void)?
    var onEnded: ((ObjectIdentifier, TimeInterval) -> Void)?
    var onCancelled: ((ObjectIdentifier) -> Void)?

    private var active: Set<ObjectIdentifier> = []

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches {
            let id = ObjectIdentifier(touch)
            active.insert(id)
            onBegan?(id, touch.location(in: self.view), touch.timestamp)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches {
            let id = ObjectIdentifier(touch)
            guard active.contains(id) else { continue }
            onMoved?(id, touch.location(in: self.view))
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches.sorted(by: { $0.timestamp < $1.timestamp }) {
            let id = ObjectIdentifier(touch)
            guard active.remove(id) != nil else { continue }
            onEnded?(id, touch.timestamp)
        }
        if active.isEmpty { state = .failed }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches {
            let id = ObjectIdentifier(touch)
            guard active.remove(id) != nil else { continue }
            onCancelled?(id)
        }
        if active.isEmpty { state = .failed }
    }

    override func reset() {
        super.reset()
        for id in active { onCancelled?(id) }
        active.removeAll()
    }
}
