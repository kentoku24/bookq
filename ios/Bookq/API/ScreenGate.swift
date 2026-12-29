import Foundation
import os

/// Where the requests of the app wait while it is behind the screen. The
/// system can start it, or wake it, for its transfers alone, also with a
/// window, and stop it again at any moment. A request can renew the sign-in,
/// and the server forgets the old one at once: were the answer missed, nobody
/// would be signed in any more.
final class ScreenGate: Sendable {
    private struct State {
        var isOpen: Bool
        var waiting: [UUID: CheckedContinuation<Void, Never>] = [:]
    }
    private let state: OSAllocatedUnfairLock<State>

    init(isOpen: Bool) {
        state = OSAllocatedUnfairLock(initialState: State(isOpen: isOpen))
    }

    var isOpen: Bool { state.withLock { $0.isOpen } }

    func open() {
        let waiting = state.withLock { state in
            state.isOpen = true
            defer { state.waiting = [:] }
            return Array(state.waiting.values)
        }
        for one in waiting { one.resume() }
    }

    /// What is through already goes on.
    func close() { state.withLock { $0.isOpen = false } }

    /// Returns once it is open. Cancelled before that, it throws what a
    /// cancelled request throws.
    func pass() async throws {
        while !isOpen {
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let waits = state.withLock { state in
                        guard !state.isOpen, !Task.isCancelled else { return false }
                        state.waiting[id] = continuation
                        return true
                    }
                    if !waits { continuation.resume() }
                }
            } onCancel: {
                state.withLock { $0.waiting.removeValue(forKey: id) }?.resume()
            }
            if Task.isCancelled { throw URLError(.cancelled) }
        }
    }
}
