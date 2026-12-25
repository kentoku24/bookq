import Foundation

/// Time source for the pair state machine — every wait and deadline goes
/// through here so tests can move five minutes without sleeping.
@MainActor
protocol PairClock: AnyObject {
    func now() -> Date
    func sleep(seconds: TimeInterval) async throws
}

@MainActor
final class SystemPairClock: PairClock {
    func now() -> Date { Date() }

    func sleep(seconds: TimeInterval) async throws {
        guard seconds > 0 else {
            try Task.checkCancellation()
            return
        }
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
}
