import CoreGraphics

/// The swipe that puts the book away: down, from the middle of the screen.
public enum CloseSwipe {
    /// How far down the finger must take the page to close the book by
    /// distance alone: this part of the screen's height, but no more than
    /// `distanceCap`.
    public static let distanceFrac: CGFloat = 0.2
    public static let distanceCap: CGFloat = 140
    /// A flick closes when it would coast over this part of the height …
    public static let predictedFrac: CGFloat = 0.5
    /// … and has come this far. A tap that slips goes less (`TapTracker.slop`).
    public static let flickDistance: CGFloat = 40
    /// A finger that lands above this is after the system's notifications.
    public static let topMargin: CGFloat = 60
    /// Speed (pt/s) back up from which the finger has changed its mind.
    public static let returnSpeed: CGFloat = 100

    /// Whether a drag that sets out towards `heading` (its way so far, or its
    /// velocity), from a finger that came down at `start`, is this swipe. The middle is the one that
    /// shows the controls when tapped; a slanting drag is left to the page turn.
    public static func begins(at start: CGPoint, width: CGFloat, heading: CGPoint) -> Bool {
        width > 0 && start.y >= topMargin
            && zoneAction(frac: Double(start.x / width), tapForwardLeft: true) == .toggleChrome
            && isDown(CGVector(dx: heading.x, dy: heading.y))
    }

    /// Whether the book closes when the finger lifts.
    public static func closes(moved: CGPoint, velocity: CGPoint, height: CGFloat) -> Bool {
        guard height > 0, isDown(CGVector(dx: moved.x, dy: moved.y)),
              velocity.y > -returnSpeed else { return false }
        if moved.y >= min(height * distanceFrac, distanceCap) { return true }
        return moved.y >= flickDistance
            && moved.y + PageTurnMath.projectedDistance(velocity: velocity.y) >= height * predictedFrac
    }

    /// Down, and at least twice as much as sideways.
    private static func isDown(_ v: CGVector) -> Bool {
        v.dy > 0 && v.dy >= abs(v.dx) * 2
    }
}
