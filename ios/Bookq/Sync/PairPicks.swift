import Foundation

/// Works the leader picks for both. A pick made while the line is taken up
/// again waits for it, but only shortly: a book that changes minutes later
/// would come out of nowhere. Only the last pick counts.
@MainActor
final class PairPicks {
    static let patience: TimeInterval = 5

    private struct Pick {
        var folder: String
        var fromStart: Bool
        var until: TimeInterval
    }

    private let pair: PairStore
    private let clock: PairClock
    /// Whether the other device may hear of this work.
    private let mayShare: (String) async -> Bool
    /// A pick waited too long.
    private let gaveUp: () -> Void

    private var pick: Pick?
    /// Counts picks; what was begun for an earlier one is over.
    private var generation = 0
    private var waiting: Task<Void, Never>?

    init(pair: PairStore, clock: PairClock,
         mayShare: @escaping (String) async -> Bool, gaveUp: @escaping () -> Void) {
        self.pair = pair
        self.clock = clock
        self.mayShare = mayShare
        self.gaveUp = gaveUp
    }

    func choose(_ folder: String, fromStart: Bool) {
        forget()
        pick = Pick(folder: folder, fromStart: fromStart, until: clock.now() + Self.patience)
        share()
    }

    func forget() {
        generation += 1
        pick = nil
        waiting?.cancel()
        waiting = nil
    }

    /// The line is back, or there is no pair to take up. Returns the pick when
    /// nobody is there to share it with.
    func lineIsBack() -> (folder: String, fromStart: Bool)? {
        guard let pick, waiting != nil else { return nil }
        // The wait stood still while the device slept.
        guard clock.now() < pick.until else {
            forget()
            gaveUp()
            return nil
        }
        guard pair.paired else {
            forget()
            return (pick.folder, pick.fromStart)
        }
        waiting?.cancel()
        waiting = nil
        share()
        return nil
    }

    private func share() {
        guard let pick else { return }
        guard pair.isLive else { return wait(until: pick.until) }
        Task { [generation] in
            let mayBeSent = await mayShare(pick.folder)
            guard generation == self.generation else { return }
            guard mayBeSent else { return forget() }
            let isSent = await pair.pickWork(folder: pick.folder, fromStart: pick.fromStart)
            guard generation == self.generation else { return }
            // The line broke while the first page was looked up.
            if !isSent, pair.isReconnecting { wait(until: pick.until) } else { forget() }
        }
    }

    private func wait(until: TimeInterval) {
        waiting = Task { [clock] in
            guard (try? await clock.sleep(max(until - clock.now(), 0))) != nil else { return }
            forget()
            gaveUp()
        }
    }
}
