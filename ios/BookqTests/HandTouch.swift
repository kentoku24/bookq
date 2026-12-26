import UIKit
import XCTest

/// A finger moved by the test.
final class HandTouch: UITouch {
    var point: CGPoint
    var time: TimeInterval = 0
    var now = UITouch.Phase.began

    init(_ point: CGPoint) {
        self.point = point
        super.init()
    }

    override var timestamp: TimeInterval { time }
    override var phase: UITouch.Phase { now }
    override func location(in view: UIView?) -> CGPoint { point }
}

final class HandEvent: UIEvent {
    private let touches: Set<UITouch>
    private let buttons: UIEvent.ButtonMask

    init(_ touches: Set<UITouch>, buttons: UIEvent.ButtonMask = []) {
        self.touches = touches
        self.buttons = buttons
        super.init()
    }

    override var buttonMask: UIEvent.ButtonMask { buttons }
    override func touches(for gesture: UIGestureRecognizer) -> Set<UITouch>? { touches }
}

/// While `body` runs, `pan` reports a finger at `point` (in the window)
/// that moves at `velocity` and has gone `translation`. XCUITest sends so
/// short a flick in one or two steps, too few for a speed that can be relied
/// on.
@MainActor
func steer(_ pan: UIPanGestureRecognizer, at point: CGPoint, velocity: CGPoint,
           translation: CGPoint = .zero, _ body: () throws -> Void) throws {
    let own: AnyClass = try XCTUnwrap(object_getClass(pan))
    let steered: AnyClass = try XCTUnwrap(
        objc_allocateClassPair(own, "Steered\(UUID().uuidString)", 0))
    func answer(_ selector: Selector, _ block: Any) throws {
        let method = try XCTUnwrap(class_getInstanceMethod(own, selector))
        class_addMethod(steered, selector, imp_implementationWithBlock(block),
                        method_getTypeEncoding(method))
    }
    let place: @convention(block) (AnyObject, UIView?) -> CGPoint = { _, _ in point }
    let speed: @convention(block) (AnyObject, UIView?) -> CGPoint = { _, _ in velocity }
    let way: @convention(block) (AnyObject, UIView?) -> CGPoint = { _, _ in translation }
    let state: @convention(block) (AnyObject) -> Int = { _ in
        UIGestureRecognizer.State.changed.rawValue
    }
    try answer(#selector(UIPanGestureRecognizer.location(in:)), place)
    try answer(#selector(UIPanGestureRecognizer.velocity(in:)), speed)
    try answer(#selector(UIPanGestureRecognizer.translation(in:)), way)
    try answer(#selector(getter: UIPanGestureRecognizer.state), state)
    objc_registerClassPair(steered)
    object_setClass(pan, steered)
    defer { object_setClass(pan, own) }
    try body()
}
