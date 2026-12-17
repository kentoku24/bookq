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
        /// Last page of the spread on screen when saved (not on the wire).
        /// Spread mode saves a spread's first page, so without this the
        /// final two-page spread would read as one page short of the end.
        var lastVisible: Int?

        var isFinished: Bool {
            ReadingProgressMath.isFinished(page: page, total: total, lastVisible: lastVisible)
        }

        var fraction: Double {
            ReadingProgressMath.fraction(page: page, total: total, lastVisible: lastVisible)
        }
    }

    @Published private(set) var entries: [String: Entry] = [:]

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
        cancelSync()
        migrateLegacyIfNeeded()
        load()
    }

    func load() {
        guard let data = UserDefaults.standard.data(forKey: scopedKey),
              let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) else {
            entries = [:]
            return
        }
        entries = decoded
    }

    func save() {
        if let data = try? JSONEncoder().encode(entries) {
            UserDefaults.standard.set(data, forKey: scopedKey)
        }
    }

    private var nowMs: Int { Int(Date().timeIntervalSince1970 * 1000) }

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
        let ts = nowMs
        store(path, page: page, total: total, ts: ts, title: title, lastVisible: lastVisible)
        sync?.push(.init(folder: path, page: page, total: total, ts: ts))
    }

    /// Adopt a server-pulled position: same write, remote ts verbatim,
    /// never re-pushes (no echo loop). The wire has no `lastVisible`; a
    /// remote that names the page already stored here keeps the local one.
    func mergeRemote(path: String, page: Int, total: Int, ts: Int) {
        let cur = entries[path]
        let kept = (cur?.page == page && cur?.total == total) ? cur?.lastVisible : nil
        store(path, page: page, total: total, ts: ts, title: nil, lastVisible: kept)
    }

    private func store(_ path: String, page: Int, total: Int, ts: Int, title: String?,
                       lastVisible: Int? = nil) {
        entries[path] = Entry(page: page, total: total, ts: ts, title: title,
                              lastVisible: lastVisible)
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
    /// pull → adopt remote if newer for its folder → push local newest if
    /// it beats remote. Pull-fail does nothing (never clobber remote).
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

    private func runSync() async {
        guard let sync else { return }
        let scope = lastScope
        let (ok, pos) = await sync.pull()
        // The transport or scope changed while pulling: this result
        // belongs to the previous server/account and must not be merged
        // into (or pushed from) the current one.
        guard ok, !Task.isCancelled, self.sync === sync,
              lastScope == scope else { return }
        if let pos {
            let local = entries[pos.folder]
            if local == nil || local!.ts < pos.ts {
                mergeRemote(path: pos.folder, page: pos.page,
                            total: pos.total, ts: pos.ts)
            }
        }
        if let newest = entries.max(by: { $0.value.ts < $1.value.ts }),
           newest.value.ts > (pos?.ts ?? 0) {
            sync.push(.init(folder: newest.key, page: newest.value.page,
                            total: newest.value.total, ts: newest.value.ts))
        }
    }
}
