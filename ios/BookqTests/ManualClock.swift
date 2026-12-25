import Foundation

/// A clock that only moves when the test says so.
///
/// `sleep` is what a store takes in place of `Task.sleep`; `advance(by:)`
/// wakes everyone whose time has come, in order. Requests in between run in
/// real time, so a test waits for their effect with `eventually`.
@MainActor
final class ManualClock {
    private struct Sleeper {
        var id: UUID
        var due: TimeInterval
        var wake: CheckedContinuation<Void, Error>
    }
    private var sleepers: [Sleeper] = []
    private(set) var now: TimeInterval = 0
    /// Every pause asked for, in order.
    private(set) var asked: [TimeInterval] = []
    /// How many are asleep.
    var sleeping: Int { sleepers.count }

    func sleep(_ seconds: TimeInterval) async throws {
        let id = UUID()
        asked.append(seconds)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (wake: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    // Cancelled before it got here: the handler has already run.
                    wake.resume(throwing: CancellationError())
                } else {
                    sleepers.append(Sleeper(id: id, due: now + seconds, wake: wake))
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancel(id) }
        }
    }

    private func cancel(_ id: UUID) {
        guard let i = sleepers.firstIndex(where: { $0.id == id }) else { return }
        sleepers.remove(at: i).wake.resume(throwing: CancellationError())
    }

    func advance(by seconds: TimeInterval) {
        now += seconds
        let due = sleepers.filter { $0.due <= now }.sorted { $0.due < $1.due }
        sleepers.removeAll { $0.due <= now }
        for sleeper in due { sleeper.wake.resume() }
    }
}

/// Polls `isSo` until it holds or `seconds` of real time have passed.
@MainActor
func eventually(within seconds: TimeInterval = 5, _ isSo: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while !isSo() {
        if Date() > end { return false }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return true
}

/// Lets anything that is about to happen happen, before a test says that it
/// did not.
@MainActor
func settle(_ seconds: TimeInterval = 0.2) async {
    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
}
