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
    private var pulling: Task<Bool, Never>?
    private var timer: Task<Void, Never>?
    private var failures = 0
    private var closed = false
    /// What other devices did has not been looked at since the app came to
    /// the front. Nothing is sent before that: it would overwrite a place
    /// further on that nobody here has heard of.
    private var isBehind = true

    init(store: Store, client: Client, library: Library) {
        self.store = store
        self.client = client
        self.library = library
        library.notesChanged.listen(self) { [weak self] in self?.push() }
    }

    func close() {
        closed = true
        for t in [pushing, timer] { t?.cancel() }
        pulling?.cancel()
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
        if let pushing {
            await pushing.value
            // A page turned while that was under way.
            guard failures == 0, store.hasUnsent else { return }
            return await flush()
        }
        timer?.cancel()
        let task = Task {
            do {
                if isBehind, !(await look()) { throw Client.Failure.garbled }
                for r in store.unsentReadings() {
                    do {
                        library.sending(r)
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
                if !Task.isCancelled {
                    failures += 1
                    schedule(after: min(60, 4 * pow(2, Double(failures - 1))))
                }
            }
            pushing = nil
        }
        pushing = task
        await task.value
    }

    /// Fetch what other devices wrote.
    func pull() async { _ = await look() }

    private func look() async -> Bool {
        guard !closed else { return false }
        if let pulling { return await pulling.value }
        let task = Task { () -> Bool in
            defer { pulling = nil }
            guard let all = try? await client.readings() else { return false }
            library.adopt(all)
            guard let (rev, notes) = try? await client.notes(since: store.value("rev") ?? 0) else { return false }
            adopt(notes)
            store.set("rev", rev)
            isBehind = false
            return true
        }
        pulling = task
        return await task.value
    }

    private func adopt(_ notes: [Store.Note]) {
        var news = false
        for n in notes where store.keep(n, sent: true) { news = true }
        if news { library.notesChanged.send() }
    }

    func comeForward() {
        failures = 0
        isBehind = true
        Task {
            await pull()
            await flush()
        }
    }

    /// The app is leaving the screen; use the time the system still gives.
    func leave() {
        let app = UIApplication.shared
        // One for every time: they may overlap, and one that is never ended
        // costs the app its life.
        var stay = UIBackgroundTaskIdentifier.invalid
        func go() {
            app.endBackgroundTask(stay)
            stay = .invalid
        }
        stay = app.beginBackgroundTask { go() }
        Task {
            await flush()
            go()
        }
    }
}
