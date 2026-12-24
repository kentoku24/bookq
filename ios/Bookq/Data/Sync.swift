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
    /// What the server refused, with the time it bears. A record from the
    /// future is accepted once that has come, so nothing here counts as sent.
    /// It is tried again when the app starts or comes to the front.
    private var refusedReadings: [LibraryPath: Int] = [:]
    private var refusedNotes: [LibraryPath: Int] = [:]
    /// Up to when a part was known before the record that is on its way, for
    /// as long as nobody knows what became of that.
    private var seenBefore: [LibraryPath: Int] = [:]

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
        // After a failure the next try is set already, and takes this along
        // unless it is under way.
        guard failures == 0 || pushing != nil else { return }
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
                for r in store.unsentReadings() where refusedReadings[r.part] != r.ts { try await send(r) }
                // Each of them once, whatever becomes of it. What is written
                // from now on brings its own push.
                let notes = store.unsentNotes().filter { refusedNotes[LibraryPath($0.key)] != $0.ts }
                for i in stride(from: 0, to: notes.count, by: 200) {
                    try await send(notes[i..<min(i + 200, notes.count)])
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

    /// The server has it, but that could not be written down here.
    private struct NotWritten: Error {}

    /// The server looked at what was sent and will not have it. 401 and 403
    /// are about who sends, 408 and 429 about when.
    private static func isRefusal(_ status: Int) -> Bool {
        (400..<500).contains(status) && ![401, 403, 408, 429].contains(status)
    }

    private func send(_ r: Reading) async throws {
        let known = library.sending(r), before = seenBefore[r.part] ?? known
        seenBefore[r.part] = before
        do {
            try await client.put(r)
        } catch Client.Failure.status(let s) where Self.isRefusal(s) {
            refusedReadings[r.part] = r.ts
            library.refused(r, seenBefore: before)
            seenBefore[r.part] = nil
            return
        }
        seenBefore[r.part] = nil
        guard store.markSent(r) else { throw NotWritten() }
    }

    /// The server takes all of a request or none of it. So that one bad note
    /// does not keep the others from it, look for it by halves.
    private func send(_ notes: ArraySlice<Store.Note>) async throws {
        var newer: [Store.Note] = []
        do {
            newer = try await client.put(Array(notes))
        } catch Client.Failure.status(let s) where Self.isRefusal(s) {
            guard notes.count > 1 else {
                for n in notes { refusedNotes[LibraryPath(n.key)] = n.ts }
                return
            }
            let half = notes.startIndex + notes.count / 2
            try await send(notes[..<half])
            return try await send(notes[half...])
        }
        guard store.markSent(Array(notes)) else { throw NotWritten() }
        adopt(newer)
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
        refusedReadings = [:]
        refusedNotes = [:]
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
