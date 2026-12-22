import BookqCore
import Foundation
import UIKit

/// Keeps positions, bookmarks and corrected pairs the same on every device.
///
/// Everything is written to the store first; this only carries it. Nothing
/// waits for it and nothing is lost when it fails.
@MainActor
final class Sync {
    private let store: Store
    private let client: Client
    private let library: Library
    private var pushing: Task<Void, Never>?
    private var pulling: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var failures = 0
    private var closed = false

    init(store: Store, client: Client, library: Library) {
        self.store = store
        self.client = client
        self.library = library
        library.notesChanged.listen(self) { [weak self] in self?.push() }
    }

    func close() {
        closed = true
        for t in [pushing, pulling, timer] { t?.cancel() }
    }

    /// Send soon; quick page turns become one request.
    func push() {
        guard failures == 0 else { return }
        schedule(after: 2)
    }

    private func schedule(after seconds: Double) {
        timer?.cancel()
        timer = Task {
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { await flush() }
        }
    }

    /// Send what has not been sent.
    func flush() async {
        guard !closed else { return }
        if let pushing { return await pushing.value }
        timer?.cancel()
        let task = Task {
            do {
                for r in store.unsentReadings() {
                    do {
                        try await client.put(r)
                    } catch Client.Failure.status(let s) where (400..<500).contains(s) && s != 408 && s != 429 {
                        // Refused for good; sending it again changes nothing.
                    }
                    store.markSent(r)
                }
                while true {
                    let some = store.unsentNotes(limit: 200)
                    if some.isEmpty { break }
                    var newer: [Store.Note] = []
                    do {
                        newer = try await client.put(some)
                    } catch Client.Failure.status(let s) where (400..<500).contains(s) && s != 408 && s != 429 {}
                    store.markSent(some)
                    adopt(newer)
                }
                failures = 0
            } catch {
                guard !Task.isCancelled else { return }
                failures += 1
                schedule(after: min(60, 4 * pow(2, Double(failures - 1))))
            }
        }
        pushing = task
        await task.value
        pushing = nil
    }

    /// Fetch what other devices wrote.
    func pull() async {
        guard !closed else { return }
        if let pulling { return await pulling.value }
        let task = Task {
            if let all = try? await client.readings() { library.adopt(all) }
            if let (rev, notes) = try? await client.notes(since: store.value("rev") ?? 0) {
                adopt(notes)
                store.set("rev", rev)
            }
        }
        pulling = task
        await task.value
        pulling = nil
    }

    private func adopt(_ notes: [Store.Note]) {
        var news = false
        for n in notes where store.keep(n, sent: true) { news = true }
        if news { library.notesChanged.send() }
    }

    func comeForward() {
        failures = 0
        Task {
            await flush()
            await pull()
        }
    }

    /// The app is leaving the screen; use the time the system still gives.
    func leave() {
        let app = UIApplication.shared
        staying = app.beginBackgroundTask { [weak self] in self?.goAway() }
        Task {
            await flush()
            goAway()
        }
    }

    private var staying = UIBackgroundTaskIdentifier.invalid

    private func goAway() {
        UIApplication.shared.endBackgroundTask(staying)
        staying = .invalid
    }
}
