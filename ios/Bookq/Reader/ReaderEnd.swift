import BookqCore
import Foundation

/// What comes after the last spread: a face that says how far the reading
/// got. It is no page, so what is being read stays the last spread.
///
/// It comes up under the hand that is turning pages, so only a turn made
/// after a pause goes on from it (`TapBurstGuard`).
@MainActor
@Observable
final class ReaderEnd {
    /// What the face says; nil while it is not up.
    private(set) var words: ReadingOrder.Ending?
    /// Turned on from the face: back to the shelf.
    private(set) var isPassed = false
    @ObservationIgnored private var turns = TapBurstGuard()

    func reach(saying words: ReadingOrder.Ending, at now: ContinuousClock.Instant) {
        self.words = words
        turns.began(at: now)
    }

    func turnOn(at now: ContinuousClock.Instant) {
        if turns.accepts(at: now) { isPassed = true }
    }

    func leave() {
        if words != nil { words = nil }
    }
}
