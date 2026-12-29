import BookqCore
import Foundation
import Observation
import UIKit

/// Per-work offline download store — `offline-core.js` + `storeAdapter.js`
/// equivalent. One record per leaf folder; page files live under
/// `Documents/BookqOffline/<scope>/<leafDirectory(folder)>/<pageFile(name)>`
/// (`OfflineStorageName`). Two spellings of one page name in a leaf (NFC
/// and NFD, one file on APFS) are each saved under a fixed-length name,
/// and the leaf's record lists them (`LeafRecord.hashedNames`): every
/// lookup of a page goes through the record.
///
/// Records, and every per-path state below, are keyed by the leaf path's
/// bytes (`ServerPathMap` / `ServerPathSet`): NFC and NFD spellings of a
/// folder are two works on the server and stay two records here. The leaf
/// directory name percent-encodes those bytes — or, when that is too long
/// for a file name, is the hash of them — so the two never share a
/// directory either. Records persist as `works-v2.json` (keys are
/// `ServerPath.key`); a scope without one is read once from the v1
/// `works.json` (raw-path keys, folded when decoded — a record v1 had
/// already folded stays one) and v1 is left as it was for older builds.
/// What an older build records in v1 later is taken into v2 on the next
/// load when its directory is there (`readRecords`).
///
/// The store holds one scope at a time (`lastScope`, moved only by
/// `scopeChanged()`): its records, files and saves all go to that scope's
/// directory. A download stays with the scope that started it.
///
/// Observed per property (`@Observable`), not as one object: a view
/// re-renders only for what it read. A download writes `progressPct`
/// for every page, and as an `ObservableObject` each write invalidated
/// every view holding the store — the whole browse level rebuilt its
/// grid (`BrowseGridCoordinator.update`) once per page, under the reader
/// too. Now only a view that read the progress (the downloading
/// button, the downloads row) follows it.
@MainActor
@Observable
final class OfflineStore {
    struct LeafRecord: Codable, Equatable {
        var folder: String
        var pageCount: Int
        var cachedCount: Int
        var bytes: Int64
        var thumb: String?
        var names: [String]            // full listing captured at download
        var addedAt: Int64             // ms
        var lastReadAt: Int64          // ms
        /// The names saved under their fixed-length file name because the
        /// listing also holds another spelling of them (NFC "ガ.jpg" and
        /// NFD "ガ.jpg", which APFS would keep as one file):
        /// `OfflineStorageName.normalizationTwins`. Compared by bytes.
        /// Absent — every record written before it existed, and nearly
        /// every leaf — means each page is stored as listed, where it
        /// always was.
        var hashedNames: [String]? = nil
        /// Nobody asked for this volume: `AutoKeeper` keeps it while there
        /// is room. Absent — in every record written before it existed too —
        /// means that the user downloaded it.
        var automatic: Bool? = nil

        var hashedNameSet: ServerPathSet { ServerPathSet(hashedNames ?? []) }
        var isAutomatic: Bool { automatic == true }
    }

    /// `OfflineBtnState` equivalent.
    enum BtnState: String {
        case idle, downloading, stopping, partial, complete
        case confirmDelete = "confirm-delete"
        case deleting, listing
    }

    private(set) var records: ServerPathMap<LeafRecord> = [:] {
        didSet {
            recordsRevision &+= 1
            refreshFileIndex()
        }
    }
    /// Bumped on every change to `records`. What is derived from them
    /// (LibraryStore's offline browse surface) compares this number
    /// instead of the records on every read — and, read in a body while
    /// offline, re-renders the level when a record changes.
    private(set) var recordsRevision = 0
    private(set) var downloading: ServerPathSet = []
    private(set) var stopping: ServerPathSet = []
    private(set) var listing: ServerPathSet = []
    private(set) var deleting: ServerPathSet = []
    private(set) var confirming: ServerPathSet = []
    private(set) var progressPct: ServerPathMap<Double> = [:]
    /// Lightweight toast surface (DL完了/DL失敗/容量不足).
    private(set) var toast: String?
    /// When `toast` was last set: the shell shows whichever of this and
    /// the app's notice is newer.
    private(set) var toastAt: Date = .distantPast

    private let apiProvider: () -> BookqAPI?
    private let originalImages: () -> Bool
    private var api: BookqAPI? { apiProvider() }
    /// spec §6: a download may only START while online — AppModel wires
    /// this to `online.isOnline`. Defaults permissive for harnesses with
    /// no connectivity machine.
    @ObservationIgnored var onlineProvider: () -> Bool = { true }
    /// Called after a delete with the leaves whose records it removed
    /// (`PreviewStore.follow`).
    @ObservationIgnored var onDeleted: ([String]) -> Void = { _ in }
    /// Who keeps volumes without being asked.
    @ObservationIgnored weak var watcher: (any OfflineStoreWatcher)?
    /// Who sees the downloads through while the app is away.
    @ObservationIgnored weak var carrier: (any OfflineStoreCarrier)?
    /// Whether a message about this work may show now. It names nothing, but
    /// one that comes from nowhere tells that there is a hidden work.
    @ObservationIgnored var mayTell: (String) -> Bool = { _ in true }
    /// The download the store tracks for each path.
    @ObservationIgnored private var tasks: ServerPathMap<Running> = [:]
    @ObservationIgnored private var nextDownloadID = 0
    @ObservationIgnored private var stopRequested: ServerPathSet = []
    @ObservationIgnored private var toastTask: Task<Void, Never>?

    private let fm = FileManager.default
    private let root: URL
    /// What `localFileURL(remoteURL:)` needs, readable from any thread: the
    /// image pipeline resolves downloaded pages through it without a hop
    /// to the main actor (review DC_kwDOU81-HM4BOHJA).
    nonisolated let fileIndex = OfflineFileIndex()
    /// Namespace per server+account ("host|owner") so a switch never
    /// exposes another server's or user's downloads.
    private let scopeProvider: () -> String
    /// The scope the records were loaded for. The provider can move ahead
    /// of it (the account changes under a token refresh before the switch
    /// reaches `scopeChanged()`); saves in between still belong here.
    @ObservationIgnored private var lastScope: String
    /// Bumped on every scope switch (a delete's completion checks it).
    @ObservationIgnored private var scopeEpoch = 0

    /// Deleted chapter directories wait here to be removed off the main
    /// actor. A sibling of `root`, not inside it: `migrateLegacyIfNeeded`
    /// moves any non-scope directory under `root` into a scope.
    private var trashRoot: URL {
        root.deletingLastPathComponent()
            .appendingPathComponent(root.lastPathComponent + ".trash", isDirectory: true)
    }

    /// Removes one trashed directory tree; runs off the main actor. A seam
    /// for tests (which thread it runs on).
    @ObservationIgnored var removeTree: @Sendable (URL) -> Void = { url in
        try? FileManager.default.removeItem(at: url)
    }

    /// The newest delete's completion (removal, then the main-actor
    /// bookkeeping): tests await it instead of sleeping.
    @ObservationIgnored private(set) var lastDelete: Task<Void, Never>?
    /// The launch's removal of a previous run's trash leftovers, if any:
    /// tests await it instead of polling against a deadline.
    @ObservationIgnored private(set) var launchPurge: Task<Void, Never>?

    /// The scope the records belong to, and whether it still is the
    /// account's.
    var scope: String { lastScope }
    var isInScope: Bool { scopeProvider() == lastScope }
    /// Where that scope's files are.
    var directory: URL { scopedRoot }

    private var scopedRoot: URL {
        var cs = CharacterSet.alphanumerics
        cs.insert(charactersIn: "-_.")
        let enc = lastScope.addingPercentEncoding(withAllowedCharacters: cs) ?? "anon"
        return root.appendingPathComponent(enc, isDirectory: true)
    }

    /// `apiProvider`/`scopeProvider` are resolved per call so the store
    /// survives API-client rebuilds (server URL change / re-login).
    init(apiProvider: @escaping () -> BookqAPI?,
         originalImages: @escaping () -> Bool = { false },
         scopeProvider: @escaping () -> String = { "anon" },
         root: URL? = nil) {
        self.apiProvider = apiProvider
        self.originalImages = originalImages
        self.scopeProvider = scopeProvider
        self.root = root ?? fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BookqOffline", isDirectory: true)
        lastScope = scopeProvider()
        migrateLegacyIfNeeded()
        load()
        pruneOrphans()
        refreshFileIndex()
        // What a delete left when the app ended before it was removed: the
        // trash's entries, one by one — never the trash itself, which a
        // delete made right after launch may be moving a directory into.
        let leftovers = (try? fm.contentsOfDirectory(at: trashRoot,
                                                     includingPropertiesForKeys: nil)) ?? []
        if !leftovers.isEmpty {
            launchPurge = Task.detached(priority: .background) {
                for entry in leftovers { try? FileManager.default.removeItem(at: entry) }
            }
        }
    }

    private func refreshFileIndex() {
        fileIndex.update(root: scopedRoot, leaves: recordedLeaves)
    }

    /// Every recorded leaf with the names it saved under their fixed-length
    /// file name — what turning a remote URL into a file needs.
    private var recordedLeaves: ServerPathMap<ServerPathSet> {
        var out: ServerPathMap<ServerPathSet> = [:]
        for (leaf, rec) in records { out[leaf] = rec.hashedNameSet }
        return out
    }

    /// Pre-scoping releases kept `works.json` + leaf dirs directly under
    /// `root`; without this one-time move into the active scope every
    /// pre-update download would silently vanish. Only runs into a
    /// concrete account scope — the anonymous scope must not claim a
    /// signed-in user's library (it would strand the data on logout).
    private func migrateLegacyIfNeeded() {
        let s = lastScope
        guard let sep = s.lastIndex(of: "|"),
              s[s.index(after: sep)...] != "anon",
              let items = try? fm.contentsOfDirectory(atPath: root.path) else { return }
        let dst = scopedRoot
        try? fm.createDirectory(at: dst, withIntermediateDirectories: true)
        let legacy = root.appendingPathComponent(Self.v1RecordsFile)
        // Into the scope's v1 file, as older builds do; `load` takes it to
        // v2. A scope that already has v2 records would never read it.
        if !fm.fileExists(atPath: recordsURL.path) {
            try? fm.moveItem(at: legacy, to: v1RecordsURL)
        }
        for name in items
        // Skip the active scope, other scopes ("<enc>%7C<enc>"), and the
        // anonymous scope — legacy leaf dirs never contain "%7C".
        where name != dst.lastPathComponent && !name.contains("%7C") && name != "anon" {
            let src = root.appendingPathComponent(name, isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: src.path, isDirectory: &isDir),
                  isDir.boolValue else { continue }
            try? fm.moveItem(at: src, to: dst.appendingPathComponent(name, isDirectory: true))
        }
    }

    /// Re-read state after a server/account switch — the new scope has
    /// its own records; any in-memory leftover would leak across users.
    func scopeChanged() {
        let s = scopeProvider()
        guard s != lastScope else { return }
        lastScope = s
        scopeEpoch += 1
        migrateLegacyIfNeeded()
        records = [:]
        downloading = []
        stopping = []
        listing = []
        deleting = []
        confirming = []
        progressPct = [:]
        // Cancelled, not awaited: each one stops at its next check and
        // keeps what it saved in its own scope (`runDownload`).
        tasks.values.forEach { $0.task.cancel() }
        tasks = [:]
        stopRequested = []
        load()
        pruneOrphans()
    }

    // MARK: - Paths

    /// Deterministic per-leaf directory. "" (root loose images) → "__root__";
    /// a leaf whose percent-encoded name is too long for a file name gets a
    /// fixed-length one (`OfflineStorageName.leafDirectory`).
    func dirURL(for leaf: String) -> URL {
        Self.dirURL(for: leaf, in: scopedRoot)
    }

    nonisolated static func dirURL(for leaf: String, in scopedRoot: URL) -> URL {
        scopedRoot.appendingPathComponent(OfflineStorageName.leafDirectory(leaf),
                                          isDirectory: true)
    }

    /// Where `folder`'s record keeps page `name` (`LeafRecord.hashedNames`).
    func fileURL(folder: String, name: String) -> URL {
        let hashed = records[folder]?.hashedNameSet.contains(name) ?? false
        return Self.fileURL(folder: folder, name: name, hashed: hashed, in: scopedRoot)
    }

    /// The page as listed below its leaf directory ("sub/p.jpg" is a
    /// subdirectory), or one fixed-length file when a component cannot be
    /// a file name or the leaf saved it `hashed` (`OfflineStorageName.pageFile`).
    nonisolated static func fileURL(folder: String, name: String, hashed: Bool = false,
                                    in scopedRoot: URL) -> URL {
        dirURL(for: folder, in: scopedRoot)
            .appendingPathComponent(OfflineStorageName.pageFile(name, hashed: hashed))
    }

    /// On-disk copy for a downloaded page, if present.
    func localFileURL(folder: String, name: String) -> URL? {
        let f = fileURL(folder: folder, name: name)
        return fm.fileExists(atPath: f.path) ? f : nil
    }

    /// Map any remote image URL (`/image/`, `/view/`, `/thumb/`) back to a
    /// downloaded page file — the SW cache-first equivalent. Archive
    /// inner paths need the longest leaf-prefix match: `work.cbz` +
    /// `sub/01.jpg` saves under `dir(work.cbz)/sub/01.jpg`, so splitting
    /// at the last "/" would look in the wrong leaf.
    ///
    /// The remote path is percent-decoded exactly once. `url.path` is
    /// already decoded, so decoding that again broke names containing a
    /// literal "%": "100%25.png" resolved to "100%.png" (wrong file) and
    /// "a%e.png" failed to decode at all (offline miss).
    func localFileURL(remoteURL url: URL) -> URL? {
        guard let f = Self.candidateFile(remoteURL: url, leaves: recordedLeaves,
                                         scopedRoot: scopedRoot) else { return nil }
        return fm.fileExists(atPath: f.path) ? f : nil
    }

    /// Where a downloaded copy of `url` would live — pure path arithmetic,
    /// no file system access, so it runs on any thread. `leaves`: each
    /// recorded leaf with its `hashedNames`.
    nonisolated static func candidateFile(remoteURL url: URL,
                                          leaves: ServerPathMap<ServerPathSet>,
                                          scopedRoot: URL) -> URL? {
        guard let encoded = URLComponents(url: url.absoluteURL,
                                          resolvingAgainstBaseURL: false)?
            .percentEncodedPath else { return nil }
        for prefix in ["/view/", "/image/", "/thumb/"] where encoded.hasPrefix(prefix) {
            guard let rel = String(encoded.dropFirst(prefix.count)).removingPercentEncoding
            else { return nil }
            // Longest recorded leaf that prefixes the remote path — by
            // bytes, so an NFD leaf never claims its NFC sibling's pages.
            var best: (leaf: String, name: String, hashed: ServerPathSet)?
            for (leaf, hashed) in leaves {
                guard let name = leaf.isEmpty ? rel : ServerPath.relative(rel, under: leaf)
                else { continue }
                if !name.isEmpty, (best?.leaf.utf8.count ?? -1) < leaf.utf8.count {
                    best = (leaf, name, hashed)
                }
            }
            guard let best else {
                // No recorded leaf — last-component split fallback.
                return fileURL(folder: (rel as NSString).deletingLastPathComponent,
                               name: (rel as NSString).lastPathComponent, in: scopedRoot)
            }
            return fileURL(folder: best.leaf, name: best.name,
                           hashed: best.hashed.contains(best.name), in: scopedRoot)
        }
        return nil
    }

    // MARK: - Records / persistence

    nonisolated static let recordsFile = "works-v2.json"
    /// Pre-v2 records (raw-path keys): read once, never written.
    static let v1RecordsFile = "works.json"

    /// The v2 file: records keyed by `ServerPath.key(folder)`.
    private struct PersistedRecords: Codable {
        var version: Int
        var records: [String: LeafRecord]
    }

    private var recordsURL: URL { scopedRoot.appendingPathComponent(Self.recordsFile) }
    private var v1RecordsURL: URL { scopedRoot.appendingPathComponent(Self.v1RecordsFile) }

    private func load() {
        let (loaded, fromV1) = Self.readRecords(in: scopedRoot)
        records = loaded
        if fromV1 { persist(now: true) }
    }

    /// Writes the records to `works-v2.json` off the main actor
    /// (`OfflineRecordsWriter`): the whole file is encoded each time and
    /// grows with every leaf downloaded (1.2 MB and ~13 ms on the
    /// simulator at 1000 leaves), once per leaf of a download and once
    /// per chapter of a work opened. `now` waits until it is on disk —
    /// the launch-time writes, which were synchronous before.
    private func persist(now: Bool = false) {
        OfflineRecordsWriter.shared.write(records, in: scopedRoot)
        if now { OfflineRecordsWriter.shared.flush() }
    }

    /// Waits until every records write is on disk — when the app goes to
    /// the background, where it can be ended without another chance.
    func flushPendingWrites() {
        OfflineRecordsWriter.shared.flush()
    }

    /// The records saved in a scope's directory, and whether any came from
    /// v1's works.json (`fromV1`, to be written back as v2):
    /// - no works-v2.json yet (the first load since v2): all of v1;
    /// - works-v2.json: its records, plus what an older build — which reads
    ///   and writes works.json only — recorded there after v2 existed
    ///   (new → old → new build): a leaf v2 has no record of (by bytes)
    ///   whose directory is there and that holds pages, with the pages
    ///   found on disk. A work deleted by this build lost its directory, so
    ///   it does not come back; one downloaded again part-way comes back as
    ///   the part that is there.
    /// works.json itself is never written.
    private static func readRecords(in scopedRoot: URL)
        -> (records: ServerPathMap<LeafRecord>, fromV1: Bool) {
        // A write still queued (this store's, or the last store of this
        // scope's) lands first.
        OfflineRecordsWriter.shared.flush()
        let v1 = readV1Records(in: scopedRoot)
        guard let data = try? Data(contentsOf: scopedRoot.appendingPathComponent(recordsFile))
        else { return (v1 ?? [:], v1 != nil) }
        var loaded: ServerPathMap<LeafRecord> = [:]
        if let decoded = try? JSONDecoder().decode(PersistedRecords.self, from: data),
           decoded.version == 2 {
            for (key, rec) in decoded.records {
                guard let leaf = ServerPath.path(forKey: key) else { continue }
                var rec = rec
                rec.folder = leaf
                loaded[leaf] = rec
            }
        }
        var fromV1 = false
        for (leaf, rec) in v1 ?? [:]
        where !loaded.contains(path: leaf) && rec.cachedCount > 0
            && FileManager.default.fileExists(atPath: dirURL(for: leaf, in: scopedRoot).path) {
            let rec = countingFiles(rec, leaf: leaf, in: scopedRoot)
            guard rec.cachedCount > 0 else { continue }
            loaded[leaf] = rec
            fromV1 = true
        }
        return (loaded, fromV1)
    }

    /// `rec` with the pages and bytes that are on disk. v1 is never
    /// written, so it still calls a work complete that this build deleted;
    /// a new download of it cut short leaves the directory (and no v2
    /// record) with only some of the pages.
    private static func countingFiles(_ rec: LeafRecord, leaf: String,
                                      in scopedRoot: URL) -> LeafRecord {
        let sizes = rec.names.compactMap { name in
            try? fileURL(folder: leaf, name: name, in: scopedRoot)
                .resourceValues(forKeys: [.fileSizeKey]).fileSize
        }
        var rec = rec
        rec.cachedCount = sizes.count
        rec.bytes = sizes.reduce(0) { $0 + Int64($1) }
        return rec
    }

    /// works.json (v1), or nil when there is none. Its keys are the leaf
    /// paths the old build looked directories up by, so the key (not the
    /// record's own `folder`) names the leaf. Spellings a `[String: …]`
    /// key folded into one stay one.
    private static func readV1Records(in scopedRoot: URL) -> ServerPathMap<LeafRecord>? {
        guard let data = try? Data(contentsOf: scopedRoot.appendingPathComponent(v1RecordsFile)),
              let decoded = try? JSONDecoder().decode([String: LeafRecord].self, from: data)
        else { return nil }
        var records: ServerPathMap<LeafRecord> = [:]
        for (leaf, rec) in decoded {
            var rec = rec
            rec.folder = leaf
            records[leaf] = rec
        }
        return records
    }

    nonisolated static func writeRecords(_ records: ServerPathMap<LeafRecord>, in scopedRoot: URL) {
        try? FileManager.default.createDirectory(at: scopedRoot, withIntermediateDirectories: true)
        var keyed: [String: LeafRecord] = [:]
        for (leaf, rec) in records { keyed[ServerPath.key(leaf)] = rec }
        if let data = try? JSONEncoder().encode(PersistedRecords(version: 2, records: keyed)) {
            try? data.write(to: scopedRoot.appendingPathComponent(recordsFile), options: .atomic)
        }
    }

    /// Drop records whose directory vanished (files deleted externally).
    private func pruneOrphans() {
        var dirty = false
        for (k, rec) in records where !fm.fileExists(atPath: dirURL(for: k).path)
            || rec.cachedCount <= 0 {
            if fm.fileExists(atPath: dirURL(for: k).path) && rec.cachedCount > 0 {
                continue
            }
            records.removeValue(forKey: k); dirty = true
        }
        if dirty { persist(now: true) }
    }

    var totalBytes: Int64 { records.values.reduce(0) { $0 + $1.bytes } }
    var workCount: Int { records.count }

    private func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    /// Test hook — inject a record without a download.
    func testPut(_ rec: LeafRecord) {
        records[rec.folder] = rec
        persist(now: true)
    }

    // MARK: - State machine (getOfflineBtnState + isFolderOffline + partial)

    /// Leaf-most leaves — drop leaves that are ancestors of other leaves
    /// (`_leafMost`: every path prefix ending at a "/" is an ancestor).
    private func leafMost(_ leaves: [String]) -> [String] {
        var ancestors: ServerPathSet = []
        for lp in leaves {
            for a in ServerPath.ancestors(of: lp) { ancestors.insert(a) }
        }
        return leaves.filter { !ancestors.contains($0) }
    }

    /// The record of a volume the user downloaded. The buttons know no other:
    /// one the app keeps by itself can still be asked for, and may go.
    private func downloaded(_ leaf: String) -> LeafRecord? {
        records[leaf].flatMap { $0.isAutomatic ? nil : $0 }
    }

    func partialProgress(leaves: [String]) -> (cached: Int, total: Int, pct: Double) {
        var cached = 0, total = 0, cachedLeaves = 0
        for lp in leafMost(leaves) {
            if let rec = downloaded(lp) {
                cached += rec.cachedCount
                total += rec.pageCount
                if rec.cachedCount > 0 { cachedLeaves += 1 }
            }
        }
        if total == 0 {
            return (cachedLeaves, leaves.count,
                    leaves.isEmpty ? 0 : Double(cachedLeaves) / Double(leaves.count))
        }
        return (cached, total, Double(cached) / Double(total))
    }

    func isFolderOffline(_ path: String, leaves: [String]) -> Bool {
        if downloaded(path) != nil { return true }
        if leaves.count > 1 || (leaves.count == 1 && !ServerPath.same(leaves[0], path)) {
            return !leaves.isEmpty && leaves.allSatisfy { downloaded($0) != nil }
        }
        return false
    }

    func buttonState(_ path: String, leaves: [String]) -> BtnState {
        if confirming.contains(path) { return .confirmDelete }
        if deleting.contains(path) { return .deleting }
        if stopping.contains(path) { return .stopping }
        if downloading.contains(path) {
            return listing.contains(path) ? .listing : .downloading
        }
        let p = partialProgress(leaves: leaves)
        if p.pct > 0 && p.pct < 1 { return .partial }
        if isFolderOffline(path, leaves: leaves) { return .complete }
        return .idle
    }

    // MARK: - Download

    /// A download as the store tracks it.
    private struct Running {
        let id: Int
        let task: Task<Void, Never>
        let leaves: [String]
        /// Its volumes and their pages, once the server has listed them.
        var listed: [OfflineVolume] = []
        /// The request it waits for.
        var request: Request?
    }

    private struct Request {
        let cancel: () -> Void
        let end: () async -> Void
        var isTakenBack = false
    }

    /// The running downloads, in the order they were started.
    var running: [(path: String, leaves: [String], listed: [OfflineVolume])] {
        tasks.sorted { $0.value.id < $1.value.id }
            .map { ($0.key, $0.value.leaves, $0.value.listed) }
    }

    /// What a download is bound to when it starts. `scopeChanged()` stops
    /// tracking it at once, but the task runs on until its cancellation
    /// reaches it (a page request in flight answers first): its pages and
    /// records still go to `scope`'s directory, and its id tells it apart
    /// from a later download of the same path.
    private struct Job {
        let id: Int
        let path: String
        let scope: String
        let scopedRoot: URL
    }

    /// `downloadWork` equivalent. Sequential per leaf and per file; abort
    /// keeps what landed as a partial record. Download start requires
    /// online (spec §6) — offline taps surface the toast instead.
    func download(path: String, leaves: [String]) {
        guard onlineProvider() else {
            tell("オフラインのため開始できません", about: path); return
        }
        guard tasks[path] == nil, api != nil else { return }
        watcher?.downloadWillStart(leaves + [path])
        claim(leaves + [path])
        downloading.insert(path)
        listing.insert(path)
        stopRequested.remove(path)
        showToast(nil)
        nextDownloadID += 1
        let job = Job(id: nextDownloadID, path: path, scope: lastScope, scopedRoot: scopedRoot)
        tasks[path] = Running(id: job.id,
                              task: Task { await self.runDownload(job, leaves: leaves) },
                              leaves: leaves)
    }

    /// The user asks for these volumes: those the app kept by itself are the
    /// user's from now on, with the pages they have.
    private func claim(_ leaves: [String]) {
        var next = records
        var changed = false
        for leaf in leaves where next[leaf]?.isAutomatic == true {
            next[leaf]?.automatic = nil
            changed = true
        }
        guard changed else { return }
        records = next
        persist()
    }

    /// Tap while downloading → abort, keep partial (web single-tap stop).
    func stop(path: String) {
        guard downloading.contains(path) else { return }
        carrier?.downloadStopped(path)
        stopping.insert(path)
        stopRequested.insert(path)
        tasks[path]?.task.cancel()
    }

    /// The store still tracks `job` — false from the moment a scope switch
    /// dropped it, before its cancellation has arrived.
    private func isCurrent(_ job: Job) -> Bool {
        tasks[job.path]?.id == job.id
    }

    /// Before every request: a job the store no longer tracks never sends
    /// one, so it cannot reach the next account's API client.
    private func checkAbort(_ job: Job) throws {
        if Task.isCancelled || !isCurrent(job) || stopRequested.contains(job.path) {
            throw CancellationError()
        }
    }

    /// One request of the job: sent once it may go out, and once more when it
    /// was taken back.
    private func ask<Answer: Sendable>(
        _ job: Job, _ send: @escaping @Sendable (BookqAPI?) async throws -> Answer
    ) async throws -> Answer {
        while true {
            try checkAbort(job)
            await carrier?.mayRequest(job.path)
            try checkAbort(job)
            let api = self.api
            let request = Task { try await send(api) }
            tasks[job.path]?.request = Request(cancel: { request.cancel() },
                                               end: { _ = await request.result })
            defer { if isCurrent(job) { tasks[job.path]?.request = nil } }
            do {
                return try await withTaskCancellationHandler {
                    try await request.value
                } onCancel: { request.cancel() }
            } catch {
                // However one ends that was taken back, it says nothing.
                guard isCurrent(job), tasks[job.path]?.request?.isTakenBack == true
                else { throw error }
            }
        }
    }

    /// Takes back the requests that are out, and returns when they are: their
    /// pages are to come another way. Each download asks again once it may.
    func takeBackRequests() async {
        let paths = tasks.keys.filter { tasks[$0]?.request != nil }
        let requests = paths.compactMap { tasks[$0]?.request }
        for path in paths { tasks[path]?.request?.isTakenBack = true }
        for request in requests { request.cancel() }
        for request in requests { await request.end() }
    }

    /// Task.cancel() mid-`URLSession.data(for:)` surfaces as
    /// `URLError.cancelled`, not `CancellationError` — both mean "user
    /// aborted" for the partial-keep path.
    private func isAbort(_ e: Error) -> Bool {
        if e is CancellationError { return true }
        let n = e as NSError
        return n.domain == NSURLErrorDomain && n.code == NSURLErrorCancelled
    }

    private func runDownload(_ job: Job, leaves: [String]) async {
        let path = job.path
        var failure: (any Error)?
        defer {
            // Only the tracked download clears its path's state: after a
            // scope switch the path can belong to the next scope's download.
            if isCurrent(job) {
                tasks[path] = nil
                downloading.remove(path)
                stopping.remove(path)
                listing.remove(path)
                progressPct[path] = nil
                watcher?.downloadEnded()
                carrier?.downloadEnded(path, failure: failure)
            }
        }
        var leafFiles: ServerPathMap<[String]> = [:]
        var totalFiles = 0
        do {
            // Listing phase
            for leaf in leaves {
                let names = try await ask(job) { api in
                    guard let api else { throw CancellationError() }
                    return try await api.images(folder: leaf)
                }
                if isCurrent(job) { carrier?.requestAnswered(path) }
                // A damaged file is listed without pages: a whole copy of it
                // needs no more than to be the user's.
                let pages = names.isEmpty ? wholeCopy(of: leaf) ?? [] : names
                leafFiles[leaf] = pages
                totalFiles += pages.count
            }
            try checkAbort(job)
            listing.remove(path)
            if totalFiles == 0 { tell("DL失敗: 画像が見つかりません", about: path); return }
            let listed = leaves.compactMap { leaf in
                leafFiles[leaf].map { OfflineVolume(leaf: leaf, names: $0, isAutomatic: false) }
            }
            tasks[path]?.listed = listed
            carrier?.downloadListed(path, listed)

            var done = 0
            for leaf in leaves {
                guard let names = leafFiles[leaf], !names.isEmpty else { continue }
                try fm.createDirectory(at: Self.dirURL(for: leaf, in: job.scopedRoot),
                                       withIntermediateDirectories: true)
                // Spellings APFS would store as one file (NFC/NFD twins)
                // each get their own fixed-length file, and the record
                // says which: one would otherwise find the other's file,
                // count as saved and show the other page's image.
                let hashedNames = OfflineStorageName.normalizationTwins(names)
                let hashed = ServerPathSet(hashedNames)
                var bytes: Int64 = 0
                var cached = 0
                do {
                    for (i, name) in names.enumerated() {
                        // Resolved before the request: a page that answers
                        // after a scope switch still lands in its own scope.
                        let dest = Self.fileURL(folder: leaf, name: name,
                                                hashed: hashed.contains(name), in: job.scopedRoot)
                        let original = originalImages()
                        let page = try await ask(job) { api in
                            try await OfflineStore.savePage(
                                at: dest, api: api,
                                url: api?.pageURL(folder: leaf, name: name, original: original))
                        }
                        if page.isNew, isCurrent(job) { carrier?.requestAnswered(path) }
                        bytes += page.bytes
                        cached += 1
                        done += 1
                        // The page is saved either way; the progress shows
                        // only while the store still tracks the job.
                        if isCurrent(job) {
                            progressPct[path] = Double(done) / Double(totalFiles)
                            if !ServerPath.same(leaf, path) {
                                progressPct[leaf] = Double(i + 1) / Double(names.count)
                            }
                        }
                    }
                    putRecord(job, leaf: leaf, pageCount: names.count, cached: cached,
                              bytes: bytes, thumb: names.first, names: names,
                              hashedNames: hashedNames)
                } catch {
                    if isAbort(error) {
                        // Pages further on can be here from before: counted
                        // as they are, not as far as this pass came.
                        let saved = OfflineVolume(leaf: leaf, names: names, isAutomatic: false)
                            .saved(in: job.scopedRoot)
                        if !saved.isEmpty {
                            putRecord(job, leaf: leaf, pageCount: names.count, cached: saved.count,
                                      bytes: saved.values.reduce(0, +), thumb: names.first,
                                      names: names, hashedNames: hashedNames)
                        }
                        throw CancellationError()
                    }
                    throw error
                }
            }
            if isCurrent(job) { tell("DL完了", about: path) }
        } catch let e where isAbort(e) {
            // aborted — partial records already written
        } catch let e as NSError where e.domain == NSCocoaErrorDomain
                    && e.code == NSFileWriteOutOfSpaceError {
            if isCurrent(job) { tell("容量不足のため中断", about: path) }
        } catch {
            failure = error
            // One that is taken up again has not failed yet.
            if isCurrent(job), carrier?.isOwed(path) != true { tell("DL失敗", about: path) }
        }
    }

    /// One page of a download, off the main actor: the check for a copy
    /// already saved, the request and the write (`createDirectory`, an
    /// atomic `write` — open, write, fsync, rename). On the main actor
    /// they cost ~1 ms a page on the simulator and held back the next
    /// request while the main thread was busy. A page that has to be fetched
    /// with no API client ends the download as a cancel, as before.
    /// `isUnasked` (`BookqAPI.send`): moreover a page that answers after its
    /// task was cancelled is not written.
    nonisolated static func savePage(at dest: URL, api: BookqAPI?, url: URL?,
                                     isUnasked: Bool = false) async throws -> SavedPage {
        let fm = FileManager.default
        if fm.fileExists(atPath: dest.path) {
            let size = try? dest.resourceValues(forKeys: [.fileSizeKey]).fileSize
            return SavedPage(bytes: size.map(Int64.init) ?? 0, isNew: false)
        }
        guard let api, let url else { throw CancellationError() }
        let data = try await api.imageData(url: url, isUnasked: isUnasked)
        if isUnasked { try Task.checkCancellation() }
        // Archive inner dirs (name = "sub/p1.jpg") — the leaf directory
        // alone doesn't cover them.
        try fm.createDirectory(at: dest.deletingLastPathComponent(),
                               withIntermediateDirectories: true)
        try data.write(to: dest, options: .atomic)
        return SavedPage(bytes: Int64(data.count), isNew: true)
    }

    struct SavedPage: Sendable {
        let bytes: Int64
        /// The server was asked for it. false: it was here already.
        let isNew: Bool
    }

    /// Records what `job` saved for `leaf`, in the job's scope: the records
    /// in memory while the store still holds that scope, else that scope's
    /// works-v2.json, where its next visit reads it (the pages are in that
    /// scope's directory already). Never the records of a scope the job
    /// did not start in.
    private func putRecord(_ job: Job, leaf: String, pageCount: Int, cached: Int,
                           bytes: Int64, thumb: String?, names: [String],
                           hashedNames: [String]) {
        let now = nowMs()
        func record(replacing old: LeafRecord?) -> LeafRecord {
            LeafRecord(folder: leaf, pageCount: pageCount, cachedCount: cached,
                       bytes: bytes, thumb: thumb, names: names,
                       addedAt: old?.addedAt ?? now, lastReadAt: now,
                       hashedNames: hashedNames.isEmpty ? nil : hashedNames)
        }
        if job.scope == lastScope {
            records[leaf] = record(replacing: records[leaf])
            persist()
            return
        }
        var stored = Self.readRecords(in: job.scopedRoot).records
        stored[leaf] = record(replacing: stored[leaf])
        OfflineRecordsWriter.shared.write(stored, in: job.scopedRoot)
    }

    /// `deleteWork` equivalent — every leaf record + the folder key itself.
    ///
    /// Refused, with a toast, while a download that writes into what it
    /// would remove is running (`hasDownloadOverlapping`): that download
    /// would write its record back with the pages gone. Every caller —
    /// the Downloads tab, a tile's menu, the button's own dialog and its
    /// double tap — goes through here, so none can skip the check.
    ///
    /// `onlyDownloads`: the volumes the app keeps by itself stay. For the
    /// button, which counts and shows only what the user downloaded.
    func delete(path: String, leaves: [String], onlyDownloads: Bool = false) {
        guard !deleting.contains(path) else { return }
        if hasDownloadOverlapping(path: path, leaves: leaves) {
            confirming.remove(path)
            tell("ダウンロード中のため削除できません", about: path)
            return
        }
        var targets = Array(ServerPathSet(leaves + [path]))
        if onlyDownloads {
            targets.removeAll {
                records[$0]?.isAutomatic == true || watcher?.isKeeping($0) == true
            }
        }
        watcher?.willDelete(targets, work: onlyDownloads ? nil : path)
        carrier?.willDelete(path: path, leaves: targets)
        deleting.insert(path)
        confirming.remove(path)
        let aside = takeAway(targets)
        let remove = removeTree
        let epoch = scopeEpoch
        lastDelete = Task {
            await Task.detached(priority: .utility) {
                for dir in aside { remove(dir) }
            }.value
            // A scope switch since (`scopeChanged` emptied `deleting`, and
            // back to this scope counts too): a delete of the same path
            // made there is not this one.
            guard scopeEpoch == epoch else { return }
            deleting.remove(path)
            tell("削除しました", about: path)
        }
    }

    /// The records and the directories go now, on the main actor: each
    /// directory is renamed into the trash (one rename, however many
    /// pages), so from here readers find nothing and a new download of
    /// the same path starts a fresh directory. Only the removal of the
    /// trashed trees, which this returns — file I/O that grows with the
    /// work — is to run off the main actor. Being synchronous, this also
    /// binds to this scope.
    private func takeAway(_ targets: [String]) -> [URL] {
        var next = records
        var trashed: [URL] = []
        try? fm.createDirectory(at: trashRoot, withIntermediateDirectories: true)
        for t in targets {
            next[t] = nil
            let dir = dirURL(for: t)
            guard fm.fileExists(atPath: dir.path) else { continue }
            let dest = trashRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
            if (try? fm.moveItem(at: dir, to: dest)) != nil {
                trashed.append(dest)
            } else if (try? fm.createDirectory(at: trashRoot, withIntermediateDirectories: true))
                        != nil, (try? fm.moveItem(at: dir, to: dest)) != nil {
                trashed.append(dest)          // the trash had gone; made again
            } else {
                try? fm.removeItem(at: dir)   // could not move it aside
            }
        }
        let removed = targets.filter { records[$0] != nil }
        records = next
        persist()
        if !removed.isEmpty { onDeleted(removed) }
        return trashed
    }

    /// A running download writes into `path` or one of `leaves`: the same
    /// path, one under it, or one above it whose download spans it.
    func hasDownloadOverlapping(path: String, leaves: [String]) -> Bool {
        let targets = leaves + [path]
        return downloading.contains { running in
            targets.contains { target in
                ServerPath.isSameOrDescendant(running, of: target)
                    || ServerPath.isDescendant(target, of: running)
            }
        }
    }

    /// Every page of `leaf` was saved: its record names the whole chapter.
    func isFullyDownloaded(leaf: String) -> Bool {
        guard let rec = records[leaf] else { return false }
        return rec.pageCount > 0 && rec.cachedCount >= rec.pageCount
    }

    /// The page names of `leaf` when every page is here: enough to read it
    /// without a listing, at the same places as before.
    func wholeCopy(of leaf: String) -> [String]? {
        isFullyDownloaded(leaf: leaf) ? records[leaf]?.names : nil
    }

    /// Every page name of `leaf`, as it was listed for the download, when at
    /// least one of its pages is here. The others are missing in their
    /// places: of the names that are here alone the reader would make a
    /// shorter book, and save its place and length over the real ones.
    func keptListing(of leaf: String) -> [String]? {
        downloadedNames(leaf: leaf) == nil ? nil : records[leaf]?.names
    }

    /// Cached image names for offline reading — listing ∩ existing files.
    func downloadedNames(leaf: String) -> [String]? {
        guard let rec = records[leaf] else { return nil }
        let hashed = rec.hashedNameSet
        let present = rec.names.filter {
            fm.fileExists(atPath: Self.fileURL(folder: leaf, name: $0,
                                               hashed: hashed.contains($0), in: scopedRoot).path)
        }
        return present.isEmpty ? nil : present
    }

    /// These volumes are on screen (`lastReadAt`): one change of the records
    /// (one rebuild of the file index, one notification) and one write.
    func touchRead(leaves: [String]) {
        let now = nowMs()
        var next = records
        var changed = false
        for leaf in leaves {
            guard var rec = next[leaf] else { continue }
            rec.lastReadAt = now
            next[leaf] = rec
            changed = true
        }
        guard changed else { return }
        records = next
        persist()
    }

    func touchRead(leaf: String) { touchRead(leaves: [leaf]) }

    // MARK: - Volumes nobody asked for

    /// Records that `count` pages of `volume`, `bytes` in all, are on the
    /// device. A volume already recorded stays whose it was.
    func putPages(of volume: OfflineVolume, count: Int, bytes: Int64, at now: Date = Date()) {
        guard count > 0 else { return }
        let old = records[volume.leaf]
        let now = Int64(now.timeIntervalSince1970 * 1000)
        let new = LeafRecord(
            folder: volume.leaf, pageCount: volume.names.count, cachedCount: count,
            bytes: bytes, thumb: volume.names.first, names: volume.names,
            addedAt: old?.addedAt ?? now, lastReadAt: old?.lastReadAt ?? now,
            hashedNames: volume.hashedNames.isEmpty ? nil : volume.hashedNames,
            automatic: old == nil ? (volume.isAutomatic ? true : nil) : old?.automatic)
        guard new != old else { return }
        records[volume.leaf] = new
        persist()
    }

    /// Puts pages in their places that the system fetched while the app was
    /// away, and counts them. One that is there already is dropped.
    func takeIn(_ pages: [(volume: OfflineVolume, name: String, file: URL)]) {
        var next = records
        var changed = false
        for page in pages {
            let volume = page.volume
            let dest = volume.file(page.name, in: scopedRoot)
            guard !fm.fileExists(atPath: dest.path),
                  let size = try? page.file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size > 0,
                  (try? fm.createDirectory(at: dest.deletingLastPathComponent(),
                                           withIntermediateDirectories: true)) != nil,
                  (try? fm.moveItem(at: page.file, to: dest)) != nil else {
                try? fm.removeItem(at: page.file)
                continue
            }
            let now = nowMs()
            var record = next[volume.leaf] ?? LeafRecord(
                folder: volume.leaf, pageCount: volume.names.count, cachedCount: 0, bytes: 0,
                thumb: volume.names.first, names: volume.names, addedAt: now, lastReadAt: now,
                hashedNames: volume.hashedNames.isEmpty ? nil : volume.hashedNames,
                automatic: volume.isAutomatic ? true : nil)
            record.cachedCount += 1
            record.bytes += Int64(size)
            next[volume.leaf] = record
            changed = true
        }
        guard changed else { return }
        records = next
        persist()
    }

    /// Takes volumes off the device that nobody asked for, without a word.
    /// Those the user downloaded, or is downloading, stay.
    func removeAutomatic(_ leaves: [String]) {
        let gone = leaves.filter {
            records[$0]?.isAutomatic != false && !hasDownloadOverlapping(path: $0, leaves: [])
        }
        guard !gone.isEmpty else { return }
        let aside = takeAway(gone)
        let remove = removeTree
        Task.detached(priority: .utility) {
            for dir in aside { remove(dir) }
        }
    }

    // MARK: - Confirm-delete (double-tap) + toast

    /// Tap on a COMPLETE button → arm confirm; second tap within 3s deletes.
    /// Mirrors `_confirmMap` + outside-click reset.
    func armConfirm(_ path: String, onSecond: () -> Void) {
        if confirming.contains(path) {
            confirming.remove(path)
            onSecond()
            return
        }
        confirming.insert(path)
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            _ = await MainActor.run { self?.confirming.remove(path) }
        }
    }

    /// The download of `path` is not taken up again (`carrier`).
    func tellFailure(of path: String) { tell("DL失敗", about: path) }

    private func tell(_ msg: String, about path: String) {
        if mayTell(path) { showToast(msg) }
    }

    private func showToast(_ msg: String?) {
        toast = msg
        if msg != nil { toastAt = Date() }
        toastTask?.cancel()
        guard msg != nil else { return }
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            _ = await MainActor.run { self?.toast = nil }
        }
    }
}

/// Told by `OfflineStore` what the user does with the volumes, before it is
/// done.
@MainActor
protocol OfflineStoreWatcher: AnyObject {
    /// A download that covers these leaves starts.
    func downloadWillStart(_ leaves: [String])
    func downloadEnded()
    /// The user deletes these volumes — and, with `work`, whatever else of
    /// that work there is.
    func willDelete(_ leaves: [String], work: String?)
    /// It is fetching this volume, which may have no record yet.
    func isKeeping(_ leaf: String) -> Bool
    /// A reader is in `leaf` now.
    func readerEntered(_ leaf: String)
    /// That reader closed, or has gone on far enough from these leaves.
    func readerLeft(_ leaves: [String])
}

/// Goes on with the user's downloads while the app is away, and takes up
/// again what that cut short.
@MainActor
protocol OfflineStoreCarrier: AnyObject {
    /// Returns when the next request of the download of `path` may go out.
    func mayRequest(_ path: String) async
    /// The server gave what that request asked for.
    func requestAnswered(_ path: String)
    /// The server has listed the pages of its volumes.
    func downloadListed(_ path: String, _ volumes: [OfflineVolume])
    /// Should the download fail now, it is taken up again.
    func isOwed(_ path: String) -> Bool
    /// The user stops the download.
    func downloadStopped(_ path: String)
    /// `failure`: of a request of it, or of a page that could not be written.
    func downloadEnded(_ path: String, failure: (any Error)?)
    /// The user deletes `path`, of which `leaves` are known.
    func willDelete(path: String, leaves: [String])
}

/// Writes the offline records (`works-v2.json`) off the main actor. One
/// serial queue for every store and scope: writes land in the order they
/// were made, and a read (`OfflineStore.readRecords`) first waits for the
/// queue. A write still waiting is replaced by a newer one of the same
/// scope, so a burst (a chapter at a time) costs one encode of the file.
final class OfflineRecordsWriter: @unchecked Sendable {
    static let shared = OfflineRecordsWriter()

    private let queue = DispatchQueue(label: "dev.bookq.offline.records", qos: .utility)
    private let lock = NSLock()
    /// The newest records not yet written, per scope directory. Guarded
    /// by `lock`; a key present means a write for it is queued.
    private var pending: [URL: ServerPathMap<OfflineStore.LeafRecord>] = [:]

    func write(_ records: ServerPathMap<OfflineStore.LeafRecord>, in scopedRoot: URL) {
        let queued = lock.withLock { () -> Bool in
            let queued = pending[scopedRoot] != nil
            pending[scopedRoot] = records
            return queued
        }
        guard !queued else { return }
        queue.async { [self] in
            guard let latest = lock.withLock({ pending.removeValue(forKey: scopedRoot) })
            else { return }
            OfflineStore.writeRecords(latest, in: scopedRoot)
        }
    }

    /// Returns once every write queued so far is on disk.
    func flush() {
        queue.sync {}
    }
}
