import BookqCore
import Foundation

/// Keeps `ReaderNotesStore` the same on every device of the reader.
///
/// Everything is written to the store first; this only carries it. What does
/// not get through stays unsent there and goes out with the next sync: at
/// launch, on return to the front, when the connection is back, or after the
/// next change. There is no retry by the clock.
@MainActor
final class ReaderStateSync {
    /// The server takes up to 500 in one request.
    static let batchSize = 200
    /// From a change to its sync, so that a few in a row go out together.
    static let changeDelay: TimeInterval = 2

    weak var notes: ReaderNotesStore?
    /// Test hook; must throw when its task is cancelled.
    var sleep: (TimeInterval) async throws -> Void = {
        try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000))
    }

    private let api: BookqAPI
    private var timer: Task<Void, Never>?
    private var running: Task<Void, Never>?
    /// A change is about to go out, or on its way.
    var isBusy: Bool { timer != nil || running != nil }
    /// Another round is due, also when one is under way: that one may have
    /// looked at the server, or at the unsent notes, too early.
    private var isDue = false
    /// The due round sends again what the server refused.
    private var retriesRefused = false
    /// Key and time of the notes the server refused on their own.
    private var refused: ServerPathMap<Int> = [:]

    init(api: BookqAPI) { self.api = api }

    /// Launch, return to the front, connection back.
    func sync() async {
        retriesRefused = true
        await run()
    }

    /// The reader changed a note on this device.
    func noteChanged() {
        timer?.cancel()
        timer = Task { [weak self, sleep] in
            guard (try? await sleep(Self.changeDelay)) != nil, !Task.isCancelled else { return }
            self?.timer = nil
            await self?.run()
        }
    }

    /// Sends nothing from now on.
    func detach() {
        notes = nil
        timer?.cancel()
        timer = nil
        running?.cancel()
    }

    private func run() async {
        isDue = true
        if running == nil {
            running = Task {
                while isDue, !Task.isCancelled {
                    isDue = false
                    await round()
                }
                running = nil
            }
        }
        await running?.value
    }

    /// Fetches first: what the server knows better is then not sent at all,
    /// and one that cannot be reached is asked once, not once per request.
    private func round() async {
        guard let notes else { return }
        if retriesRefused {
            retriesRefused = false
            refused = [:]
        }
        notes.scopeChanged()
        let scope = notes.scope
        guard let answer = try? await api.readerState(since: notes.rev), isCurrent(scope) else { return }
        notes.adopt(answer.items, rev: answer.rev)
        let unsent = notes.unsent.filter { refused[$0.key] != $0.ts }
        for start in stride(from: 0, to: unsent.count, by: Self.batchSize) {
            let batch = unsent[start..<min(start + Self.batchSize, unsent.count)]
            guard await send(batch, scope: scope) else { return }
        }
    }

    /// False when the rest has to wait for the next sync.
    ///
    /// The server takes all of a request or none of it. So that one note it
    /// refuses (400) does not hold back the others, that one is looked for by
    /// halves. No other failure is about a note.
    private func send(_ items: ArraySlice<ReaderStateItem>, scope: String) async -> Bool {
        do {
            let answer = try await api.putReaderState(Array(items))
            guard isCurrent(scope) else { return false }
            notes?.delivered(Array(items), newer: answer.items)
            return true
        } catch APIError.status(400) {
            guard isCurrent(scope) else { return false }
            if items.count == 1, let item = items.first {
                refused[item.key] = item.ts
                return true
            }
            let half = items.startIndex + items.count / 2
            guard await send(items[..<half], scope: scope) else { return false }
            return await send(items[half...], scope: scope)
        } catch {
            return false
        }
    }

    /// The account can change while an answer is out, also before anybody
    /// has told the store.
    private func isCurrent(_ scope: String) -> Bool {
        notes?.scopeChanged()
        return notes?.scope == scope && !Task.isCancelled
    }
}
