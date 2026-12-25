import BookqCore
import Combine
import Foundation
import Observation

/// What the reader noted about pages (`PageNote`), kept on the device per
/// server and account. `ReaderStateSync` carries it to and from the server.
///
/// Every key of `/api/v1/reader-state` is kept and sent on, also one this
/// build has no use for. A removed note stays as one without a value: an
/// older one from another device must not bring it back, and the server has
/// to hear of the removal.
@MainActor
@Observable
final class ReaderNotesStore {
    struct Note: Codable, Equatable, Sendable {
        /// nil: removed.
        var value: JSONValue?
        /// When it was written, in ms. The newer one wins.
        var ts: Int
        /// The server has it.
        var isSent: Bool
    }

    /// By reader-state key.
    private(set) var notes: ServerPathMap<Note> = [:]
    /// Keys whose value may have changed, here or on another device.
    @ObservationIgnored let changes = PassthroughSubject<[String], Never>()
    /// The server's number for what the last GET told; it asks from there.
    @ObservationIgnored private(set) var rev = 0
    /// The server and account that `notes` belong to.
    @ObservationIgnored private(set) var scope: String
    @ObservationIgnored private(set) var sync: ReaderStateSync?
    /// Test hook.
    @ObservationIgnored var nowMs: () -> Int = { Int(Date().timeIntervalSince1970 * 1000) }
    @ObservationIgnored private let scopeProvider: () -> String

    /// Every UserDefaults key of this store starts with this.
    nonisolated static let storagePrefix = "bookq_notes_v"
    nonisolated static func storageKey(scope: String) -> String { "\(storagePrefix)1:\(scope)" }

    /// `notes` go in by `ServerPath.key`: as plain JSON keys the NFC and the
    /// NFD spelling of a folder would come back as one.
    private struct Persisted: Codable {
        var rev: Int
        var notes: [String: Note]
    }

    init(scopeProvider: @escaping () -> String) {
        self.scopeProvider = scopeProvider
        scope = scopeProvider()
        load()
    }

    // MARK: - Reading

    /// nil: the page has no such note.
    func value(_ kind: PageNote, of page: PageRef) -> JSONValue? {
        notes[kind.key(for: page)]?.value
    }

    /// Every page with such a note, by `PageRef.path`, in all works.
    func pages(with kind: PageNote) -> ServerPathSet {
        ServerPathSet(notes.lazy.filter { $0.value.value != nil }
            .compactMap { kind.page(ofKey: $0.key) })
    }

    // MARK: - Writing

    /// The reader changed these just now; a nil value removes the note.
    func set(_ edits: [(key: String, value: JSONValue?)]) {
        guard !edits.isEmpty else { return }
        let now = nowMs()
        var next = notes
        for (key, value) in edits {
            next[key] = Note(value: value, ts: Self.stamp(after: next[key]?.ts, now: now),
                             isSent: false)
        }
        notes = next
        save()
        changes.send(edits.map(\.key))
        sync?.noteChanged()
    }

    /// A second change within one millisecond, or after the clock was set
    /// back a little, still counts as the newer one. A time further ahead is
    /// not built upon: the server takes none that is five minutes ahead.
    private static func stamp(after ts: Int?, now: Int) -> Int {
        guard let ts, ts >= now, ts - now < 300_000 else { return now }
        return ts + 1
    }

    // MARK: - Syncing

    /// Attach the server transport (called after configureAPI). The outgoing
    /// one stops: it must not send under the next account's token.
    func attach(_ sync: ReaderStateSync?) {
        self.sync?.detach()
        self.sync = sync
        sync?.notes = self
    }

    func syncWithServer() async {
        await sync?.sync()
    }

    /// What the server does not have yet, oldest first.
    var unsent: [ReaderStateItem] {
        notes.filter { !$0.value.isSent }
            .map { ReaderStateItem(key: $0.key, value: $0.value.value, ts: $0.value.ts) }
            .sorted { $0.ts < $1.ts }
    }

    /// Everything the server has beyond `self.rev`, up to `rev`.
    func adopt(_ items: [ReaderStateItem], rev: Int) {
        take(items, delivered: [], rev: rev)
    }

    /// The server took `items`; `newer` are the ones it knew better. A note
    /// that was changed again meanwhile has another time and stays unsent.
    func delivered(_ items: [ReaderStateItem], newer: [ReaderStateItem]) {
        take(newer, delivered: items, rev: rev)
    }

    private func take(_ items: [ReaderStateItem], delivered: [ReaderStateItem], rev: Int) {
        var next = notes
        for item in delivered where next[item.key]?.ts == item.ts {
            next[item.key]?.isSent = true
        }
        let news = items.filter { item in next[item.key].map { item.ts > $0.ts } ?? true }
        for item in news {
            next[item.key] = Note(value: item.value, ts: item.ts, isSent: true)
        }
        guard next != notes || rev != self.rev else { return }
        self.rev = rev
        if next != notes { notes = next }
        save()
        if !news.isEmpty { changes.send(news.map(\.key)) }
    }

    // MARK: - Storage

    /// The server or the account may have changed: nothing of the previous
    /// one is shown or sent any more. It is there again on the way back.
    func scopeChanged() {
        let current = scopeProvider()
        guard current != scope else { return }
        scope = current
        load()
    }

    private func load() {
        var loaded: ServerPathMap<Note> = [:]
        let kept = UserDefaults.standard.data(forKey: Self.storageKey(scope: scope))
            .flatMap { try? JSONDecoder().decode(Persisted.self, from: $0) }
        for (key, note) in kept?.notes ?? [:] {
            if let key = ServerPath.path(forKey: key) { loaded[key] = note }
        }
        notes = loaded
        rev = kept?.rev ?? 0
    }

    private func save() {
        var keyed: [String: Note] = [:]
        for (key, note) in notes { keyed[ServerPath.key(key)] = note }
        if let data = try? JSONEncoder().encode(Persisted(rev: rev, notes: keyed)) {
            UserDefaults.standard.set(data, forKey: Self.storageKey(scope: scope))
        }
    }
}
