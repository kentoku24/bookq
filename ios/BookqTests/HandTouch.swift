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
func steer(_ pan: UIPanGestureRecognizer, at point: CGPoint, velocity: CGPoint = .zero,
           translation: CGPoint = .zero, _ body: () throws -> Void) throws {
    let place: @convention(block) (AnyObject, UIView?) -> CGPoint = { _, _ in point }
    let speed: @convention(block) (AnyObject, UIView?) -> CGPoint = { _, _ in velocity }
    let way: @convention(block) (AnyObject, UIView?) -> CGPoint = { _, _ in translation }
    let state: @convention(block) (AnyObject) -> Int = { _ in
        UIGestureRecognizer.State.changed.rawValue
    }
    try pretend(pan, [(#selector(UIPanGestureRecognizer.location(in:)), place),
                      (#selector(UIPanGestureRecognizer.velocity(in:)), speed),
                      (#selector(UIPanGestureRecognizer.translation(in:)), way),
                      (#selector(getter: UIPanGestureRecognizer.state), state)], body)
}

/// While `body` runs, `scrollView` says that a finger drags it, or that it
/// goes on by itself.
@MainActor
func pretend(_ scrollView: UIScrollView, dragging: Bool = false, decelerating: Bool = false,
             _ body: () throws -> Void) throws {
    let held: @convention(block) (AnyObject) -> Bool = { _ in dragging }
    let gliding: @convention(block) (AnyObject) -> Bool = { _ in decelerating }
    try pretend(scrollView, [(#selector(getter: UIScrollView.isDragging), held),
                             (#selector(getter: UIScrollView.isTracking), held),
                             (#selector(getter: UIScrollView.isDecelerating), gliding)], body)
}

/// The same for as long as `body` takes.
@MainActor
func pretend(_ scrollView: UIScrollView, dragging: Bool = false, decelerating: Bool = false,
             _ body: () async throws -> Void) async throws {
    let held: @convention(block) (AnyObject) -> Bool = { _ in dragging }
    let gliding: @convention(block) (AnyObject) -> Bool = { _ in decelerating }
    let own: AnyClass = try disguise(scrollView, [(#selector(getter: UIScrollView.isDragging), held),
                                        (#selector(getter: UIScrollView.isTracking), held),
                                        (#selector(getter: UIScrollView.isDecelerating), gliding)])
    defer { object_setClass(scrollView, own) }
    try await body()
}

/// While `body` runs, `object` gives these answers (blocks whose first
/// argument is the object). What UIKit says of real fingers cannot be set.
@MainActor
func pretend(_ object: NSObject, _ answers: [(Selector, Any)], _ body: () throws -> Void) throws {
    let own: AnyClass = try disguise(object, answers)
    defer { object_setClass(object, own) }
    try body()
}

/// Returns the class `object` had, and is to get back.
@MainActor
private func disguise(_ object: NSObject, _ answers: [(Selector, Any)]) throws -> AnyClass {
    let own: AnyClass = try XCTUnwrap(object_getClass(object))
    let other: AnyClass = try XCTUnwrap(
        objc_allocateClassPair(own, "Pretending\(UUID().uuidString)", 0))
    for (selector, block) in answers {
        let method = try XCTUnwrap(class_getInstanceMethod(own, selector))
        class_addMethod(other, selector, imp_implementationWithBlock(block),
                        method_getTypeEncoding(method))
    }
    objc_registerClassPair(other)
    object_setClass(object, other)
    return own
}
