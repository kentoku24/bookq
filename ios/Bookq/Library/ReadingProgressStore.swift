import BookqCore
import Combine
import Foundation

/// Local reading positions — `bookq_progress` equivalent (user-defaults
/// JSON, cap 50 newest). Wire-format mirrors the web: {page,total,ts} per
/// path. `ProgressSync` handles the single remote slot.
///
/// Storage is namespaced per server+account (#375, absorbs #265): the
/// UserDefaults key is `bookq_progress_v1:<host>|<email>` via
/// `scopeProvider`, the same scope OfflineStore uses, so a server or
/// account switch can never push one identity's local progress under
/// another. The pre-scope `bookq_progress_v1` key migrates once into a
/// concrete account scope and is then removed.
@MainActor
final class ReadingProgressStore: ObservableObject {
    struct Entry: Codable, Equatable {
        var page: Int
        var total: Int
        var ts: Int            // ms
        var title: String?     // UI-only label (not on the wire)
    }

    /// Keys are `ServerPathEncoding` ASCII keys, never raw server paths.
    /// Use `entry(for:)` for path lookup; iterating code must decode the key
    /// before displaying or transmitting it.
    @Published private(set) var entries: [String: Entry] = [:]

    private struct PersistedEntries: Codable {
        var version: Int
        var entries: [String: Entry]
    }

    private let legacyKey = "bookq_progress_v1"
    private let scopeProvider: () -> String
    private var lastScope: String?
    private var scopedKey: String { "\(legacyKey):\(scopeProvider())" }
    private(set) var sync: ProgressSync?

    init(scopeProvider: @escaping () -> String = { "anon|anon" }) {
        self.scopeProvider = scopeProvider
        lastScope = scopeProvider()
        migrateLegacyIfNeeded()
        load()
    }

    /// Attach the server transport (called after configureAPI). The
    /// outgoing sync is reset first: its pending debounce / in-flight
    /// PUT would otherwise land under the NEW account's token and leak
    /// the previous identity's position into the new server slot.
    func attach(_ sync: ProgressSync?) {
        self.sync?.reset()
        self.sync = sync
    }

    /// One-time move of the pre-scope key into the active account scope —
    /// only a concrete account (non-"anon" email) may claim it, mirroring
    /// OfflineStore.migrateLegacyIfNeeded so a signed-out scope can't
    /// strand a signed-in user's progress.
    private func migrateLegacyIfNeeded() {
        let s = scopeProvider()
        guard let sep = s.lastIndex(of: "|"),
              s[s.index(after: sep)...] != "anon",
              UserDefaults.standard.data(forKey: scopedKey) == nil,
              let data = UserDefaults.standard.data(forKey: legacyKey) else { return }
        UserDefaults.standard.set(data, forKey: scopedKey)
        UserDefaults.standard.removeObject(forKey: legacyKey)
    }

    /// Re-read state after a server/account switch — the new scope has
    /// its own entries; in-memory leftovers would leak across users.
    func scopeChanged() {
        let s = scopeProvider()
        guard s != lastScope else { return }
        lastScope = s
        migrateLegacyIfNeeded()
        load()
    }

    func load() {
        guard let data = UserDefaults.standard.data(forKey: scopedKey) else {
            entries = [:]
            return
        }
        // v2 wraps the map explicitly so a raw legacy path can never be
        // mistaken for an encoded key. v1 files were bare dictionaries keyed
        // by the raw path; migrate those keys to byte-exact encoded keys.
        if let persisted = try? JSONDecoder().decode(PersistedEntries.self, from: data),
           persisted.version == 2 {
            entries = canonicalEntries(persisted.entries, keysAreEncoded: true)
        } else if let legacy = try? JSONDecoder().decode([String: Entry].self, from: data) {
            entries = canonicalEntries(legacy, keysAreEncoded: false)
            save()
        } else {
            entries = [:]
        }
    }

    private func canonicalEntries(_ input: [String: Entry],
                                  keysAreEncoded: Bool) -> [String: Entry] {
        var out: [String: Entry] = [:]
        for (key, entry) in input {
            // v1 keys are raw server paths: encode them verbatim. Treating a
            // literal "%20" in a folder name as a percent escape would move
            // the position onto a different work. v2 keys are already ASCII
            // identity keys and must not be decoded/re-encoded either.
            let canonical = keysAreEncoded ? key : ServerPathEncoding.key(for: key)
            if let existing = out[canonical], existing.ts >= entry.ts { continue }
            out[canonical] = entry
        }
        return out
    }

    func save() {
        let payload = PersistedEntries(version: 2, entries: entries)
        if let data = try? JSONEncoder().encode(payload) {
            UserDefaults.standard.set(data, forKey: scopedKey)
        }
    }

    func entry(for path: String) -> Entry? {
        entries[ServerPathEncoding.key(for: path)]
    }

    private var nowMs: Int { Int(Date().timeIntervalSince1970 * 1000) }

    /// Record a position locally + push to the server (web `save()`):
    /// debounced by callers, writes ts=now, pushes {folder,page,total,ts}.
    /// Same-position re-saves (close/inactive flush without a page move)
    /// are no-ops — a fresh ts on a stale page would clobber a newer
    /// remote position from another device.
    func record(path: String, page: Int, total: Int, title: String? = nil) {
        let key = ServerPathEncoding.key(for: path)
        if let cur = entries[key], cur.page == page, cur.total == total {
            if let title, title != cur.title {
                entries[key]?.title = title
                save()
            }
            return
        }
        let ts = nowMs
        store(path, page: page, total: total, ts: ts, title: title)
        sync?.push(.init(folder: path, page: page, total: total, ts: ts))
    }

    /// Adopt a server-pulled position: same write, remote ts verbatim,
    /// never re-pushes (no echo loop).
    func mergeRemote(path: String, page: Int, total: Int, ts: Int) {
        store(path, page: page, total: total, ts: ts, title: nil)
    }

    private func store(_ path: String, page: Int, total: Int, ts: Int, title: String?) {
        entries[ServerPathEncoding.key(for: path)] = Entry(
            page: page, total: total, ts: ts, title: title)
        // cap 50 newest by ts (web behavior)
        if entries.count > 50 {
            let sorted = entries.keys.sorted { (entries[$0]?.ts ?? 0) > (entries[$1]?.ts ?? 0) }
            for k in sorted.dropFirst(50) { entries.removeValue(forKey: k) }
        }
        save()
    }

    /// Most recently read entry — drives the 続きから pill.
    var lastRead: (path: String, entry: Entry)? {
        entries.max(by: { $0.value.ts < $1.value.ts })
            .flatMap { key, entry in
                ServerPathEncoding.path(forKey: key).map { ($0, entry) }
            }
    }

    /// Progress ratio for a work: considers the work itself and any leaf
    /// descendants (a parent's progress = max descendant ratio).
    func progress(for path: String, leaves: [String]) -> Double {
        var best = 0.0
        for leaf in leaves {
            guard let e = entry(for: leaf), e.total > 0 else { continue }
            best = max(best, Double(e.page + 1) / Double(e.total))
        }
        return best
    }

    /// Boot-time remote merge (`_syncRemoteProgressRun` in app.js):
    /// pull → adopt remote if newer for its folder → push local newest if
    /// it beats remote. Pull-fail does nothing (never clobber remote).
    func syncWithServer() async {
        guard let sync else { return }
        let (ok, pos) = await sync.pull()
        guard ok else { return }
        if let pos {
            let local = entry(for: pos.folder)
            if local == nil || local!.ts < pos.ts {
                mergeRemote(path: pos.folder, page: pos.page,
                            total: pos.total, ts: pos.ts)
            }
        }
        if let newest = entries.max(by: { $0.value.ts < $1.value.ts }),
           newest.value.ts > (pos?.ts ?? 0),
           let folder = ServerPathEncoding.path(forKey: newest.key) {
            sync.push(.init(folder: folder, page: newest.value.page,
                            total: newest.value.total, ts: newest.value.ts))
        }
    }
}
