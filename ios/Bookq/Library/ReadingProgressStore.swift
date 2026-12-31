import BookqCore
import Combine
import Foundation

/// Local reading positions — `bookq_progress` equivalent (user-defaults
/// JSON, cap 50 newest). Wire-format mirrors the web: {page,total,ts} per
/// path. `ProgressSync` carries them to and from the server; each stays
/// marked `unsent` here until the server has taken it.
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
        /// The server has not taken this record yet (not on the wire).
        /// Absent only in entries an older build saved: the first sync
        /// tells from the server's list (`markEntriesOfOlderBuilds`).
        var unsent: Bool?

        var isFinished: Bool {
            ReadingProgressMath.isFinished(page: page, total: total, lastVisible: lastVisible)
        }

        var fraction: Double {
            ReadingProgressMath.fraction(page: page, total: total, lastVisible: lastVisible)
        }
    }

    private(set) var entries: ServerPathMap<Entry> = [:] {
        didSet {
            isShelfBehind = true
            if !isShelfCovered { tellShelf() }
        }
    }
    /// `entries` as of the last `tellShelf`. It is published for the views that
    /// draw positions and for `AutoKeeper`; they read `entries`.
    @Published private(set) var shelfEntries: ServerPathMap<Entry> = [:]
    /// A reader lies over the shelf. Every page read is stored half a second
    /// after its turn: while the next one slides, when somebody reads on fast.
    /// To draw the shelf again for each, where nobody sees it, took two frames
    /// out of that slide.
    /// To encode and write them all takes most of a frame, too: that is done
    /// aside meanwhile (`save`).
    var isShelfCovered = false {
        didSet {
            guard !isShelfCovered else { return }
            settle()
            tellShelf()
        }
    }
    private var isShelfBehind = false
    /// Writes one after the other what is saved while a reader is up.
    nonisolated static let aside = DispatchQueue(label: "dev.bookq.reader.positions",
                                                 qos: .userInitiated)

    /// Returns when everything saved so far is written.
    func settle() {
        Self.aside.sync {}
    }

    /// Has the shelf catch up, covered or not.
    func tellShelf() {
        guard isShelfBehind else { return }
        isShelfBehind = false
        shelfEntries = entries
    }

    /// The server's positions this store just took, after `entries` has
    /// them: an open reader follows or offers them.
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
    /// The scope `entries` belong to. They are saved under it even when the
    /// account has changed already: one saved into the next account's key
    /// would be lost to its owner and sent as the other's.
    private(set) var lastScope: String
    private var scopedKey: String { Self.storageKey(scope: lastScope) }
    private var scopedV1Key: String { Self.v1StorageKey(scope: lastScope) }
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
        self.sync = sync
        sync?.unsent = { [weak self] in self?.unsentRecords ?? [] }
        sync?.onAccepted = { [weak self] in self?.markSent($0) }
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
        sync?.reset()
        migrateLegacyIfNeeded()
        load()
    }

    func load() {
        // They may be somebody else's now.
        defer { tellShelf() }
        settle()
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
        let entries = entries, key = scopedKey
        guard isShelfCovered else { return Self.write(entries, forKey: key) }
        Self.aside.async { Self.write(entries, forKey: key) }
    }

    nonisolated private static func write(_ entries: ServerPathMap<Entry>, forKey key: String) {
        var keyed: [String: Entry] = [:]
        for (path, entry) in entries { keyed[ServerPath.key(path)] = entry }
        if let data = try? JSONEncoder().encode(Persisted(version: 2, entries: keyed)) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    /// The device's clock (ms).
    var nowMs: () -> Int = { Int(Date().timeIntervalSince1970 * 1000) }

    /// Record a position locally + push to the server (web `save()`):
    /// debounced by callers, writes ts=now (later than the folder's last
    /// one, `ReadingProgressMath.nextTimestamp`), pushes
    /// {folder,page,total,ts}.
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
        let ts = ReadingProgressMath.nextTimestamp(after: entries[path]?.ts, now: nowMs())
        store(path, page: page, total: total, ts: ts, title: title, lastVisible: lastVisible)
        sync?.push(.init(folder: path, page: page, total: total, ts: ts))
    }

    /// The user came back to `path` from a place read later (「戻る」): its
    /// record becomes the newest of all, on every device. Another one of the
    /// same millisecond counts as newer: which of the two came last would be
    /// anybody's guess.
    func makeNewest(_ path: String) {
        guard let cur = entries[path],
              let newest = entries.lazy.filter({ !ServerPath.same($0.key, path) }).map(\.value.ts).max(),
              cur.ts <= newest else { return }
        let ts = ReadingProgressMath.nextTimestamp(after: newest, now: nowMs())
        // The newest is too far ahead to go on from.
        guard ts > cur.ts else { return }
        var next = entries
        next[path]?.ts = ts
        next[path]?.unsent = true
        adopt(next)
        sync?.push(.init(folder: path, page: cur.page, total: cur.total, ts: ts))
    }

    /// Adopt a server-pulled position: same write, remote ts verbatim,
    /// never re-pushes (no echo loop). One no newer than this device's own
    /// for the folder is left alone. The wire has no `lastVisible`; a
    /// remote that names the page already stored here keeps the local one.
    func mergeRemote(path: String, page: Int, total: Int, ts: Int) {
        mergeRemote([.init(folder: path, page: page, total: total, ts: ts)])
    }

    /// Several at once: one trim, one write and one `adopted` for all of
    /// them.
    private func mergeRemote(_ positions: [ProgressSync.Record]) {
        var merged = entries
        var newer: [ProgressSync.Record] = []
        for pos in positions {
            let cur = merged[pos.folder]
            if let cur, cur.ts >= pos.ts { continue }
            let kept = (cur?.page == pos.page && cur?.total == pos.total) ? cur?.lastVisible : nil
            merged[pos.folder] = Entry(page: pos.page, total: pos.total, ts: pos.ts,
                                       title: nil, lastVisible: kept, unsent: false)
            newer.append(pos)
        }
        adopt(merged)
        // Those past the cap were not kept.
        let kept = newer.filter { entries.contains(path: $0.folder) }
        if !kept.isEmpty { adopted.send(kept) }
    }

    private func store(_ path: String, page: Int, total: Int, ts: Int, title: String?,
                       lastVisible: Int? = nil) {
        var next = entries
        next[path] = Entry(page: page, total: total, ts: ts, title: title,
                           lastVisible: lastVisible, unsent: true)
        adopt(next)
    }

    // MARK: - Unsent records

    /// What `ProgressSync` sends. Nothing while the account has changed
    /// and `scopeChanged` has not run: these are the previous one's.
    private var unsentRecords: [ProgressSync.Record] {
        guard scopeProvider() == lastScope else { return [] }
        return entries.compactMap { path, entry in
            guard entry.unsent == true else { return nil }
            return .init(folder: path, page: entry.page, total: entry.total, ts: entry.ts)
        }
    }

    /// The server took `rec`. A page turned while it was on its way bears a
    /// later ts and stays unsent.
    private func markSent(_ rec: ProgressSync.Record) {
        guard entries[rec.folder]?.ts == rec.ts else { return }
        var next = entries
        next[rec.folder]?.unsent = false
        adopt(next)
    }

    /// Entries an older build saved do not say whether the server has
    /// them. Its list does: what is missing there or older is unsent.
    private func markEntriesOfOlderBuilds(against positions: [ProgressSync.Record]) {
        var listed: ServerPathMap<Int> = [:]
        for pos in positions { listed[pos.folder] = pos.ts }
        var next = entries
        for (path, entry) in entries where entry.unsent == nil {
            next[path]?.unsent = entry.ts > (listed[path] ?? .min)
        }
        adopt(next)
    }

    private func adopt(_ next: ServerPathMap<Entry>) {
        var next = next
        // cap 50 newest by ts (web behavior). One the server may not have
        // stays past the cap: this is the only copy.
        if next.count > 50 {
            let sorted = next.sorted { $0.value.ts > $1.value.ts }
            for (path, entry) in sorted.dropFirst(50) where entry.unsent == false {
                next.removeValue(forKey: path)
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
    /// its folder → send everything the server has not taken yet.
    /// Pull-fail does nothing (never clobber remote).
    /// Single-flight: a call made while a merge runs awaits that merge —
    /// only while the transport and scope it started with are current;
    /// a switch in between cancels it (`cancelSync`), so the next call
    /// starts a merge of its own.
    func syncWithServer() async {
        // Never one account's entries under the credentials of the next.
        scopeChanged()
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

    private func runSync() async {
        guard let sync else { return }
        let scope = lastScope
        let (ok, positions) = await sync.pull()
        // The transport or scope changed while pulling: this result
        // belongs to the previous server/account and must not be merged
        // into (or pushed from) the current one.
        guard ok, !Task.isCancelled, self.sync === sync,
              lastScope == scope, scopeProvider() == scope else { return }
        // Before the merge: its cap must not drop one that is unsent.
        markEntriesOfOlderBuilds(against: positions)
        // All of them, not only the newest: volumes finished on another
        // device are what 次を読む and the read counts go by.
        let left = leftBehind(among: positions)
        mergeRemote(positions.filter { pos in
            entries[pos.folder].map { $0.ts < pos.ts } ?? !left.contains(pos.folder)
        })
        sync.sendAll()
    }
}
