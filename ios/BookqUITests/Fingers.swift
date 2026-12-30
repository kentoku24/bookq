import XCTest

/// Fingers that move independently of each other.
///
/// XCUITest waits for the app to be idle after every tap, so it can neither
/// drum on the screen nor keep two thumbs down at once — which is how people
/// skip through a book. This goes one level down, to the events XCUITest
/// itself sends.
///
/// Not every overlap survives the way (Xcode 27, read off the touches the
/// app received). XCTest knows a finger only by its place among those still
/// down, in the order of `touches`: when one lifts before a later one, the
/// later one takes its place, and the app sees a finger slide across the
/// glass. A finger that lands while another is down also taps once before
/// its time. So let overlapping fingers land together and the last of them
/// lift first. With no finger down, the wait for the next is cut short.
@MainActor
struct Fingers {
    struct Touch {
        var from: CGPoint
        var to: CGPoint?
        var down: TimeInterval
        var up: TimeInterval
    }

    var touches: [Touch] = []

    /// `count` taps, `every` seconds apart, each held for `held`.
    static func drum(_ points: [CGPoint], count: Int, every: TimeInterval, held: TimeInterval = 0.04) -> Fingers {
        Fingers(touches: (0..<count).map {
            let t = Double($0) * every
            return Touch(from: points[$0 % points.count], to: nil, down: t, up: t + held)
        })
    }

    func perform() throws {
        typealias New = @convention(c) (AnyObject, Selector, CGPoint, TimeInterval) -> Unmanaged<AnyObject>
        typealias Move = @convention(c) (AnyObject, Selector, CGPoint, TimeInterval) -> Void
        typealias Lift = @convention(c) (AnyObject, Selector, TimeInterval) -> Void
        typealias Send = @convention(c) (AnyObject, Selector, UnsafeMutablePointer<NSError?>?) -> Bool
        func call<T>(_ o: AnyObject, _ s: Selector, as t: T.Type) -> T {
            unsafeBitCast((o as! NSObject).method(for: s), to: t)
        }
        let record = try XCTUnwrap(NSClassFromString("XCSynthesizedEventRecord") as? NSObject.Type)
        let path = try XCTUnwrap(NSClassFromString("XCPointerEventPath") as? NSObject.Type)
        let alloc = NSSelectorFromString("alloc")
        let start = NSSelectorFromString("initForTouchAtPoint:offset:")
        let move = NSSelectorFromString("moveToPoint:atOffset:"), lift = NSSelectorFromString("liftUpAtOffset:")
        let event = try XCTUnwrap(record.perform(alloc)?.takeUnretainedValue()
            .perform(NSSelectorFromString("initWithName:"), with: "fingers")?.takeUnretainedValue())
        // The glass does not turn with the app. Its size is asked for only
        // where it counts: the answer takes a snapshot of the whole screen,
        // on the app's main thread, and the page still sliding from the tap
        // before stands still for it (`PerfUITests`).
        lazy var size = XCUIApplication().frame.size
        func glass(_ p: CGPoint) -> CGPoint {
            switch XCUIDevice.shared.orientation {
            case .landscapeLeft: CGPoint(x: size.height - p.y, y: p.x)
            case .landscapeRight: CGPoint(x: p.y, y: size.width - p.x)
            default: p
            }
        }
        for t in touches {
            let raw = try XCTUnwrap(path.perform(alloc)?.takeUnretainedValue())
            let p = call(raw, start, as: New.self)(raw, start, glass(t.from), t.down).takeUnretainedValue()
            if let to = t.to {
                let steps = max(2, Int((t.up - t.down) * 60))
                for i in 1...steps {
                    let f = Double(i) / Double(steps)
                    let at = CGPoint(x: t.from.x + (to.x - t.from.x) * f, y: t.from.y + (to.y - t.from.y) * f)
                    call(p, move, as: Move.self)(p, move, glass(at), t.down + (t.up - t.down) * f)
                }
            }
            call(p, lift, as: Lift.self)(p, lift, t.up)
            _ = event.perform(NSSelectorFromString("addPointerEventPath:"), with: p)
        }
        let send = NSSelectorFromString("synthesizeWithError:")
        var error: NSError?
        let ok = call(event, send, as: Send.self)(event, send, &error)
        if let error { throw error }
        XCTAssertTrue(ok, "the events were not sent")
    }
}
