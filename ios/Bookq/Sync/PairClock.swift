import Foundation

/// The present and the pauses of pair reading. Tests replace both: the
/// server keeps a seat for 300 s, which no test can wait for.
struct PairClock: Sendable {
    /// Seconds. Goes on while the device sleeps.
    var now: @MainActor () -> TimeInterval
    /// Throws when the waiting task is cancelled.
    var sleep: @MainActor (TimeInterval) async throws -> Void

    static let live = PairClock(
        now: { Date().timeIntervalSinceReferenceDate },
        sleep: { try await Task.sleep(nanoseconds: UInt64(max($0, 0) * 1_000_000_000)) })
}
