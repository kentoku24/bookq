import Foundation

/// Tells the taps that were on their way when a panel appeared from the
/// ones meant for it: the reader's end card comes up under the thumb that
/// is turning pages. A tap counts once there has been a pause of `quiet`
/// since the panel appeared or since the last tap that did not count.
struct TapBurstGuard {
    static let quiet: Duration = .milliseconds(500)

    /// The last tap (or the appearance) of the running burst.
    private var last: ContinuousClock.Instant?

    /// The panel appeared.
    mutating func began(at now: ContinuousClock.Instant) { last = now }

    /// Whether a tap at `now` is for the panel.
    mutating func accepts(at now: ContinuousClock.Instant) -> Bool {
        guard let last, now - last < Self.quiet else {
            self.last = nil
            return true
        }
        self.last = now
        return false
    }
}
