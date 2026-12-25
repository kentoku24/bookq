import BookqCore
import Combine
import Foundation

/// Local reading positions — `bookq_progress` equivalent (user-defaults
/// JSON, cap 50 newest). Wire-format mirrors the web: {page,total,ts} per
/// path. `ProgressSync` carries them to and from the server.
///
/// Storage is namespaced per server+account (#375, absorbs #265): the
/// UserDefaults key is `bookq_progress_v2:<host>|<email>` via
/// `scopeProvider`, the same scope OfflineStore uses, so a server or
/// account switch can never push one identity's local progress under
/// another.
///
/// Entries are keyed by the path's bytes (`ServerPathMap`): the server
/// tells NFC and NFD spellings of a folder apart, so they keep separate
/// positions. v2 stores each path as its `ServerPath.key` (ASCII) — the
/// v1 format (`bookq_progress_v1:<scope>`, a JSON object keyed by the raw
/// path) folds the two spellings already when it is decoded. A scope with
/// no v2 entry is read once from its v1 key and written as v2; v1 itself
/// is never written, so an older build still reads what it had. Entries
/// v1 had already folded together stay one entry. The pre-scope
/// `bookq_progress_v1` key still moves into a concrete account's v1 key
/// first (what older builds do too) and is then removed.
@MainActor
final class ReadingProgressStore: ObservableObject {
    struct Entry: Codable, Equatable {
        var page: Int
        var total: Int
        var ts: Int            // ms
        var title: String?     // UI-only label (not on the wire)
        /// Last page of the spread on screen when saved (not on the wire).
        /// Spread mode saves a spread's first page, so without this the
        /// final two-page spread would read as one page short of the end.
        var lastVisible: Int?
        /// Not yet accepted by the server. Absent only in records written
        /// by the version before this field existed; `true` = waiting to be
        /// sent, `false` = on the server (accepted or adopted).
        var unsent: Bool? = nil

        var isFinished: Bool {
            ReadingProgressMath.isFinished(page: page, total: total, lastVisible: lastVisible)
        }

        var fraction: Double {
            ReadingProgressMath.fraction(page: page, total: total, lastVisible: lastVisible)
        }
    }

    @Published private(set) var entries: ServerPathMap<Entry> = [:]

    /// Records imported from the server (or another device simulation) —
    /// `ReaderSession` watches this to follow or offer another device's
    /// position.
    let adopted = PassthroughSubject<[ProgressSync.Record], Never>()

    /// Every UserDefaults key this store has used starts with this
    /// (`bookq_progress_v1`, `bookq_progress_v1:<scope>`,
    /// `bookq_progress_v2:<scope>`) — what a full wipe removes.
    nonisolated static let storagePrefix = "bookq_progress_v"
    nonisolated private static let v1Prefix = "bookq_progress_v1"
    nonisolated private static let v2Prefix = "bookq_progress_v2"

    /// The v2 payload: `entries` keyed by `ServerPath.key(path)`.
    private struct Persisted: Codable {
        var version: Int
        var entries: [String: Entry]
    }

    private let legacyKey = ReadingProgressStore.v1Prefix
    private let scopeProvider: () -> String
    private var lastScope: String?
    private var scopedKey: String { Self.storageKey(scope: scopeProvider()) }
    private var scopedV1Key: String { Self.v1StorageKey(scope: scopeProvider()) }
    private(set) var sync: ProgressSync?

    /// The UserDefaults key a scope's entries are stored under.
    nonisolated static func storageKey(scope: String) -> String { "\(v2Prefix):\(scope)" }
    /// The scope's pre-v2 key — read once when there is no v2 entry yet.
    nonisolated static func v1StorageKey(scope: String) -> String { "\(v1Prefix):\(scope)" }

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
        self.sync?.store = nil
        self.sync = sync
        sync?.store = self
        // A merge still pulling from the previous server must neither be
        // joined by the new server's sync nor land in the new scope.
        cancelSync()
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
              UserDefaults.standard.data(forKey: scopedV1Key) == nil,
              let data = UserDefaults.standard.data(forKey: legacyKey) else { return }
        // Into the scope's v1 key, as older builds do; `load` takes it to v2.
        UserDefaults.standard.set(data, forKey: scopedV1Key)
        UserDefaults.standard.removeObject(forKey: legacyKey)
    }

    /// Re-read state after a server/account switch — the new scope has
    /// its own entries; in-memory leftovers would leak across users.
    func scopeChanged() {
        let s = scopeProvider()
        guard s != lastScope else { return }
        lastScope = s
        cancelSync()
        migrateLegacyIfNeeded()
        load()
    }

    func load() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: scopedKey) {
            var loaded: ServerPathMap<Entry> = [:]
            if let decoded = try? JSONDecoder().decode(Persisted.self, from: data),
               decoded.version == 2 {
                for (key, entry) in decoded.entries {
                    // A key `ServerPath.key` cannot have written is dropped,
                    // never read as a raw path.
                    if let path = ServerPath.path(forKey: key) { loaded[path] = entry }
                }
            }
            entries = loaded
            return
        }
        // First load of this scope since v2: adopt the v1 entries (raw path
        // keys, already folded by the decoder) and store them as v2.
        guard let data = defaults.data(forKey: scopedV1Key),
              let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) else {
            entries = [:]
            return
        }
        var migrated: ServerPathMap<Entry> = [:]
        for (path, entry) in decoded { migrated[path] = entry }
        entries = migrated
        save()
    }

    func save() {
        var keyed: [String: Entry] = [:]
        for (path, entry) in entries { keyed[ServerPath.key(path)] = entry }
        if let data = try? JSONEncoder().encode(Persisted(version: 2, entries: keyed)) {
            UserDefaults.standard.set(data, forKey: scopedKey)
        }
    }

    /// Injectable clock for tests (C9).
    var nowMs: () -> Int = { Int(Date().timeIntervalSince1970 * 1000) }

    /// A new record's ts: never behind the record already stored for the
    /// same folder — unless that record sits 300,000 ms or more in the
    /// future (a wrong clock), in which case the clock value wins.
    private func nextTs(for path: String, now: Int) -> Int {
        if let before = entries[path]?.ts, before >= now, before - now < 300_000 {
            return before + 1
        }
        return now
    }

    /// Record a position locally + push to the server (web `save()`):
    /// debounced by callers, writes ts=now, pushes {folder,page,total,ts}.
    /// Same-position re-saves (close/inactive flush without a page move)
    /// are no-ops — a fresh ts on a stale page would clobber a newer
    /// remote position from another device.
    func record(path: String, page: Int, total: Int, title: String? = nil,
                lastVisible: Int? = nil) {
        if let cur = entries[path], cur.page == page, cur.total == total {
            // Same position: only the local labels may change, never the
            // ts. `lastVisible` only grows here — the furthest page seen on
            // this position: a spread → single switch (rotation, reopening
            // in portrait) narrows the screen, not what was read.
            var changed = false
            if let title, title != cur.title {
                entries[path]?.title = title
                changed = true
            }
            if let lastVisible {
                let furthest = max(lastVisible, cur.lastVisible ?? cur.page)
                if furthest != cur.lastVisible {
                    entries[path]?.lastVisible = furthest
                    changed = true
                }
            }
            if changed { save() }
            return
        }
        let ts = nextTs(for: path, now: nowMs())
        store(path, page: page, total: total, ts: ts, title: title,
              lastVisible: lastVisible, unsent: true)
        sync?.push(.init(folder: path, page: page, total: total, ts: ts))
    }

    /// Adopt a server-pulled position: same write, remote ts verbatim,
    /// never re-pushes (no echo loop). The wire has no `lastVisible`; a
    /// remote that names the page already stored here keeps the local one.
    func mergeRemote(path: String, page: Int, total: Int, ts: Int) {
        mergeRemote([.init(folder: path, page: page, total: total, ts: ts)])
    }

    /// Several at once: one trim, one write, one `adopted` emission. Only
    /// positions newer than the local record for the same folder are
    /// taken; equal/older remote records leave the local one in place.
    private func mergeRemote(_ positions: [ProgressSync.Record]) {
        var merged = entries
        var taken: [ProgressSync.Record] = []
        for pos in positions {
            let cur = merged[pos.folder]
            if let cur, pos.ts <= cur.ts { continue }
            let kept = (cur?.page == pos.page && cur?.total == pos.total) ? cur?.lastVisible : nil
            merged[pos.folder] = Entry(page: pos.page, total: pos.total, ts: pos.ts,
                                       title: nil, lastVisible: kept, unsent: false)
            taken.append(pos)
        }
        guard !taken.isEmpty else { return }
        adopt(merged)
        adopted.send(taken)
    }

    private func store(_ path: String, page: Int, total: Int, ts: Int, title: String?,
                       lastVisible: Int? = nil, unsent: Bool? = true) {
        var next = entries
        next[path] = Entry(page: page, total: total, ts: ts, title: title,
                           lastVisible: lastVisible, unsent: unsent)
        adopt(next)
    }

    /// The server accepted `ts` for `folder`. Only a record whose `ts` is
    /// still the stored one is marked sent — a page turned during the PUT
    /// stays unsent (C5).
    func markSent(folder: String, ts: Int) {
        guard var entry = entries[folder], entry.ts == ts, entry.unsent != false else { return }
        entry.unsent = false
        var next = entries
        next[folder] = entry
        adopt(next)
    }

    private func adopt(_ next: ServerPathMap<Entry>) {
        var next = next
        // cap 50 newest by ts (web behavior); unsent records (and legacy
        // records whose mark is absent) are never evicted (C11)
        if next.count > 50 {
            let sorted = next.sorted { $0.value.ts > $1.value.ts }
            for (i, kv) in sorted.enumerated() where i >= 50
                && kv.value.unsent == false {
                next.removeValue(forKey: kv.key)
            }
        }
        // Positions older than the ones kept change nothing: each sync
        // would publish and write for them again.
        guard next != entries else { return }
        entries = next
        save()
    }

    /// Most recently read entry — drives the 続きから pill.
    var lastRead: (path: String, entry: Entry)? {
        entries.max(by: { $0.value.ts < $1.value.ts })
            .map { ($0.key, $0.value) }
    }

    /// Progress ratio for a work: considers the work itself and any leaf
    /// descendants (a parent's progress = max descendant ratio).
    func progress(for path: String, leaves: [String]) -> Double {
        var best = 0.0
        for leaf in leaves {
            guard let e = entries[leaf], e.total > 0 else { continue }
            best = max(best, e.fraction)
        }
        return best
    }

    /// Entries newest first (by local ts) — the continue shelf's order.
    var recentEntries: [(path: String, entry: Entry)] {
        entries.sorted { $0.value.ts > $1.value.ts }.map { ($0.key, $0.value) }
    }

    /// The merge in flight. Boot, online recovery and every scenePhase
    /// `.active` all ask for a sync; overlapping calls join this one
    /// instead of issuing parallel GETs whose merges could race.
    private var syncTask: Task<Void, Never>?

    /// Drops the merge in flight (server or account switch). Cancelling
    /// also cancels its pull; `runSync` re-checks after the await anyway.
    private func cancelSync() {
        syncTask?.cancel()
        syncTask = nil
    }

    /// Boot-time remote merge (`_syncRemoteProgressRun` in app.js):
    /// pull → adopt every remote position newer than this device's own for
    /// its folder → push local newest if it beats remote. Pull-fail does
    /// nothing (never clobber remote).
    /// Single-flight: a call made while a merge runs awaits that merge —
    /// only while the transport and scope it started with are current;
    /// a switch in between cancels it (`cancelSync`), so the next call
    /// starts a merge of its own.
    func syncWithServer() async {
        if let syncTask {
            await syncTask.value
            return
        }
        let task = Task { await self.runSync() }
        syncTask = task
        await task.value
        if syncTask == task { syncTask = nil }
    }

    /// Positions one page short of the end in a volume the reader has gone
    /// on from (a sibling folder has a newer one). A last spread read to the
    /// end is saved like that, and the wire has no `lastVisible` to tell it
    /// from a page left over: taken up, every volume finished in spread mode
    /// on another device came back as a card and a 続きから読む of its own.
    private func leftBehind(among positions: [ProgressSync.Record]) -> ServerPathSet {
        // Books at the top of the library are not volumes of one work.
        func parent(_ path: String) -> String? {
            let parent = ServerPath.parent(of: path)
            return parent.isEmpty ? nil : parent
        }
        var newest: ServerPathMap<Int> = [:]
        for (path, ts) in positions.map({ ($0.folder, $0.ts) })
            + entries.map({ ($0.key, $0.value.ts) }) {
            guard let parent = parent(path) else { continue }
            newest[parent] = max(newest[parent] ?? .min, ts)
        }
        return ServerPathSet(positions.filter { pos in
            guard pos.total > 2, pos.page == pos.total - 2,
                  let parent = parent(pos.folder), let latest = newest[parent] else { return false }
            return latest > pos.ts
        }.map(\.folder))
    }

    /// Classify records written before the `unsent` mark existed: a
    /// folder the server already has at this ts (or newer) is marked sent;
    /// one missing on the server or newer here is marked unsent so it is
    /// sent once (C10).
    private func reconcileUnsentWithServer(
        _ server: ServerPathMap<ProgressSync.Record>) {
        var next = entries
        var changed = false
        for (path, var entry) in next {
            if let remote = server[path], remote.ts >= entry.ts {
                if entry.unsent != false {
                    entry.unsent = false
                    next[path] = entry
                    changed = true
                }
            } else if entry.unsent == nil {
                entry.unsent = true
                next[path] = entry
                changed = true
            }
        }
        if changed { adopt(next) }
    }

    private func runSync() async {
        guard let sync else { return }
        let scope = lastScope
        let (ok, positions) = await sync.pull()
        // The transport or scope changed while pulling: this result
        // belongs to the previous server/account and must not be merged
        // into (or pushed from) the current one.
        guard ok, !Task.isCancelled, self.sync === sync,
              lastScope == scope else { return }
        // All of them, not only the newest: volumes finished on another
        // device are what 次を読む and the read counts go by.
        let left = leftBehind(among: positions)
        mergeRemote(positions.filter { pos in
            entries[pos.folder].map { $0.ts < pos.ts } ?? !left.contains(pos.folder)
        })
        var server: ServerPathMap<ProgressSync.Record> = [:]
        for pos in positions { server[pos.folder] = pos }
        reconcileUnsentWithServer(server)
        await sync.syncNow()
    }
}
