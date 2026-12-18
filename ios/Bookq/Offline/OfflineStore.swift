import BookqCore
import Combine
import Foundation
import UIKit

/// Per-work offline download store — `offline-core.js` + `storeAdapter.js`
/// equivalent. One record per leaf folder; page files live under
/// `Documents/BookqOffline/<scope>/<leafDirectory(folder)>/<pageFile(name)>`
/// (`OfflineStorageName`).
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
@MainActor
final class OfflineStore: ObservableObject {
    struct LeafRecord: Codable, Equatable {
        var folder: String
        var pageCount: Int
        var cachedCount: Int
        var bytes: Int64
        var thumb: String?
        var names: [String]            // full listing captured at download
        var addedAt: Int64             // ms
        var lastReadAt: Int64          // ms
    }

    /// `OfflineBtnState` equivalent.
    enum BtnState: String {
        case idle, downloading, stopping, partial, complete
        case confirmDelete = "confirm-delete"
        case deleting, listing
    }

    @Published private(set) var records: ServerPathMap<LeafRecord> = [:] {
        didSet { refreshFileIndex() }
    }
    @Published private(set) var downloading: ServerPathSet = []
    @Published private(set) var stopping: ServerPathSet = []
    @Published private(set) var listing: ServerPathSet = []
    @Published private(set) var deleting: ServerPathSet = []
    @Published private(set) var confirming: ServerPathSet = []
    @Published private(set) var progressPct: ServerPathMap<Double> = [:]
    /// Lightweight toast surface (DL完了/DL失敗/容量不足).
    @Published private(set) var toast: String?

    private let apiProvider: () -> BookqAPI?
    private let originalImages: () -> Bool
    private var api: BookqAPI? { apiProvider() }
    /// spec §6: a download may only START while online — AppModel wires
    /// this to `online.isOnline`. Defaults permissive for harnesses with
    /// no connectivity machine.
    var onlineProvider: () -> Bool = { true }
    private var tasks: ServerPathMap<Task<Void, Never>> = [:]
    private var stopRequested: ServerPathSet = []
    private var toastTask: Task<Void, Never>?

    private let fm = FileManager.default
    private let root: URL
    /// What `localFileURL(remoteURL:)` needs, readable from any thread: the
    /// image pipeline resolves downloaded pages through it without a hop
    /// to the main actor (review DC_kwDOU81-HM4BOHJA).
    nonisolated let fileIndex = OfflineFileIndex()
    /// Namespace per server+account ("host|owner") so a switch never
    /// exposes another server's or user's downloads.
    private let scopeProvider: () -> String
    private var lastScope: String?

    private var scopedRoot: URL {
        let s = scopeProvider()
        var cs = CharacterSet.alphanumerics
        cs.insert(charactersIn: "-_.")
        let enc = s.addingPercentEncoding(withAllowedCharacters: cs) ?? "anon"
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
    }

    private func refreshFileIndex() {
        fileIndex.update(root: scopedRoot, leaves: Array(records.keys))
    }

    /// Pre-scoping releases kept `works.json` + leaf dirs directly under
    /// `root`; without this one-time move into the active scope every
    /// pre-update download would silently vanish. Only runs into a
    /// concrete account scope — the anonymous scope must not claim a
    /// signed-in user's library (it would strand the data on logout).
    private func migrateLegacyIfNeeded() {
        let s = lastScope ?? scopeProvider()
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
        migrateLegacyIfNeeded()
        records = [:]
        downloading = []
        stopping = []
        listing = []
        deleting = []
        confirming = []
        progressPct = [:]
        tasks.values.forEach { $0.cancel() }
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

    func fileURL(folder: String, name: String) -> URL {
        Self.fileURL(folder: folder, name: name, in: scopedRoot)
    }

    /// The page as listed below its leaf directory ("sub/p.jpg" is a
    /// subdirectory), or one fixed-length file when a component cannot be
    /// a file name (`OfflineStorageName.pageFile`).
    nonisolated static func fileURL(folder: String, name: String, in scopedRoot: URL) -> URL {
        dirURL(for: folder, in: scopedRoot)
            .appendingPathComponent(OfflineStorageName.pageFile(name))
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
        guard let f = Self.candidateFile(remoteURL: url, leaves: records.keys,
                                         scopedRoot: scopedRoot) else { return nil }
        return fm.fileExists(atPath: f.path) ? f : nil
    }

    /// Where a downloaded copy of `url` would live — pure path arithmetic,
    /// no file system access, so it runs on any thread.
    nonisolated static func candidateFile(remoteURL url: URL,
                                          leaves: some Sequence<String>,
                                          scopedRoot: URL) -> URL? {
        guard let encoded = URLComponents(url: url.absoluteURL,
                                          resolvingAgainstBaseURL: false)?
            .percentEncodedPath else { return nil }
        for prefix in ["/view/", "/image/", "/thumb/"] where encoded.hasPrefix(prefix) {
            guard let rel = String(encoded.dropFirst(prefix.count)).removingPercentEncoding
            else { return nil }
            // Longest recorded leaf that prefixes the remote path — by
            // bytes, so an NFD leaf never claims its NFC sibling's pages.
            var best: (leaf: String, name: String)?
            for leaf in leaves {
                guard let name = leaf.isEmpty ? rel : ServerPath.relative(rel, under: leaf)
                else { continue }
                if !name.isEmpty, (best?.leaf.utf8.count ?? -1) < leaf.utf8.count {
                    best = (leaf, name)
                }
            }
            // No recorded leaf — last-component split fallback.
            let leaf = best?.leaf ?? (rel as NSString).deletingLastPathComponent
            let name = best?.name ?? (rel as NSString).lastPathComponent
            return fileURL(folder: leaf, name: name, in: scopedRoot)
        }
        return nil
    }

    // MARK: - Records / persistence

    static let recordsFile = "works-v2.json"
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
        if let data = try? Data(contentsOf: recordsURL) {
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
            records = loaded
            return
        }
        // First load of this scope since v2: adopt works.json. Its keys are
        // the leaf paths the old build looked directories up by, so the key
        // (not the record's own `folder`) names the leaf.
        guard let data = try? Data(contentsOf: v1RecordsURL),
              let decoded = try? JSONDecoder().decode([String: LeafRecord].self, from: data) else {
            records = [:]; return
        }
        var migrated: ServerPathMap<LeafRecord> = [:]
        for (leaf, rec) in decoded {
            var rec = rec
            rec.folder = leaf
            migrated[leaf] = rec
        }
        records = migrated
        persist()
    }

    private func persist() {
        try? fm.createDirectory(at: scopedRoot, withIntermediateDirectories: true)
        var keyed: [String: LeafRecord] = [:]
        for (leaf, rec) in records { keyed[ServerPath.key(leaf)] = rec }
        if let data = try? JSONEncoder().encode(PersistedRecords(version: 2, records: keyed)) {
            try? data.write(to: recordsURL, options: .atomic)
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
        if dirty { persist() }
    }

    var totalBytes: Int64 { records.values.reduce(0) { $0 + $1.bytes } }
    var workCount: Int { records.count }

    private func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    /// Test hook — inject a record without a download.
    func testPut(_ rec: LeafRecord) {
        records[rec.folder] = rec
        persist()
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

    func partialProgress(leaves: [String]) -> (cached: Int, total: Int, pct: Double) {
        var cached = 0, total = 0, cachedLeaves = 0
        for lp in leafMost(leaves) {
            if let rec = records[lp] {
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
        if records[path] != nil { return true }
        if leaves.count > 1 || (leaves.count == 1 && !ServerPath.same(leaves[0], path)) {
            return !leaves.isEmpty && leaves.allSatisfy { records[$0] != nil }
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

    /// `downloadWork` equivalent. Sequential per leaf and per file; abort
    /// keeps what landed as a partial record. Download start requires
    /// online (spec §6) — offline taps surface the toast instead.
    func download(path: String, leaves: [String]) {
        guard onlineProvider() else {
            showToast("オフラインのため開始できません"); return
        }
        guard tasks[path] == nil, api != nil else { return }
        downloading.insert(path)
        listing.insert(path)
        stopRequested.remove(path)
        showToast(nil)
        tasks[path] = Task { await self.runDownload(path: path, leaves: leaves) }
    }

    /// Tap while downloading → abort, keep partial (web single-tap stop).
    func stop(path: String) {
        guard downloading.contains(path) else { return }
        stopping.insert(path)
        stopRequested.insert(path)
        tasks[path]?.cancel()
    }

    private func checkAbort(_ path: String) throws {
        if Task.isCancelled || stopRequested.contains(path) {
            throw CancellationError()
        }
    }

    /// Task.cancel() mid-`URLSession.data(for:)` surfaces as
    /// `URLError.cancelled`, not `CancellationError` — both mean "user
    /// aborted" for the partial-keep path.
    private func isAbort(_ e: Error) -> Bool {
        if e is CancellationError { return true }
        let n = e as NSError
        return n.domain == NSURLErrorDomain && n.code == NSURLErrorCancelled
    }

    private func runDownload(path: String, leaves: [String]) async {
        defer {
            tasks[path] = nil
            downloading.remove(path)
            stopping.remove(path)
            listing.remove(path)
            progressPct[path] = nil
        }
        var leafFiles: ServerPathMap<[String]> = [:]
        var totalFiles = 0
        do {
            // Listing phase
            for leaf in leaves {
                try checkAbort(path)
                guard let api else { throw CancellationError() }
                let names = try await api.images(folder: leaf)
                leafFiles[leaf] = names
                totalFiles += names.count
            }
            listing.remove(path)
            if totalFiles == 0 { showToast("DL失敗: 画像が見つかりません"); return }

            var done = 0
            for leaf in leaves {
                guard let names = leafFiles[leaf], !names.isEmpty else { continue }
                try fm.createDirectory(at: dirURL(for: leaf),
                                       withIntermediateDirectories: true)
                var bytes: Int64 = 0
                var cached = 0
                do {
                    for (i, name) in names.enumerated() {
                        try checkAbort(path)
                        let dest = fileURL(folder: leaf, name: name)
                        if fm.fileExists(atPath: dest.path) {
                            bytes += (try? dest.resourceValues(forKeys: [.fileSizeKey])
                                        .fileSize).map(Int64.init) ?? 0
                        } else {
                            guard let api else { throw CancellationError() }
                            let url = api.pageURL(folder: leaf, name: name,
                                                  original: originalImages())
                            let data = try await api.imageData(url: url)
                            // Archive inner dirs (name = "sub/p1.jpg") —
                            // leaf dir alone doesn't cover them.
                            try fm.createDirectory(
                                at: dest.deletingLastPathComponent(),
                                withIntermediateDirectories: true)
                            try data.write(to: dest, options: .atomic)
                            bytes += Int64(data.count)
                        }
                        cached += 1
                        done += 1
                        progressPct[path] = Double(done) / Double(totalFiles)
                        if !ServerPath.same(leaf, path) {
                            progressPct[leaf] = Double(i + 1) / Double(names.count)
                        }
                    }
                    putRecord(leaf: leaf, pageCount: names.count, cached: cached,
                              bytes: bytes, thumb: names.first, names: names)
                } catch {
                    if isAbort(error) {
                        if cached > 0 {
                            putRecord(leaf: leaf, pageCount: names.count, cached: cached,
                                      bytes: bytes, thumb: names.first, names: names)
                        }
                        throw CancellationError()
                    }
                    throw error
                }
            }
            showToast("DL完了")
        } catch let e where isAbort(e) {
            // aborted — partial records already written
        } catch let e as NSError where e.domain == NSCocoaErrorDomain
                    && e.code == NSFileWriteOutOfSpaceError {
            showToast("容量不足のため中断")
        } catch {
            showToast("DL失敗")
        }
    }

    private func putRecord(leaf: String, pageCount: Int, cached: Int,
                           bytes: Int64, thumb: String?, names: [String]) {
        let old = records[leaf]
        records[leaf] = LeafRecord(
            folder: leaf, pageCount: pageCount, cachedCount: cached,
            bytes: bytes, thumb: thumb, names: names,
            addedAt: old?.addedAt ?? nowMs(), lastReadAt: nowMs())
        persist()
    }

    /// `deleteWork` equivalent — every leaf record + the folder key itself.
    func delete(path: String, leaves: [String]) {
        guard !deleting.contains(path) else { return }
        deleting.insert(path)
        confirming.remove(path)
        let targets = Array(ServerPathSet(leaves + [path]))
        // Bind to THIS scope's dirs now — dirURL() re-reads scopeProvider,
        // so resolving inside the Task could hit the next scope's dirs and
        // wipe a same-named work there. The stale-scope record is left
        // behind on purpose: pruneOrphans() drops it on the next visit.
        let dirs = targets.map { dirURL(for: $0) }
        let scope = lastScope
        Task {
            defer { deleting.remove(path); showToast("削除しました") }
            for (i, t) in targets.enumerated() {
                if lastScope == scope { records[t] = nil }
                try? fm.removeItem(at: dirs[i])
            }
            if lastScope == scope { persist() }
        }
    }

    /// Cached image names for offline reading — listing ∩ existing files.
    func downloadedNames(leaf: String) -> [String]? {
        guard let rec = records[leaf] else { return nil }
        let present = rec.names.filter {
            fm.fileExists(atPath: fileURL(folder: leaf, name: $0).path)
        }
        return present.isEmpty ? nil : present
    }

    /// Reader entry — bump lastReadAt for LRU ordering (getOldest parity).
    func touchRead(leaf: String) {
        guard var rec = records[leaf] else { return }
        rec.lastReadAt = nowMs()
        records[leaf] = rec
        persist()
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

    private func showToast(_ msg: String?) {
        toast = msg
        toastTask?.cancel()
        guard msg != nil else { return }
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            _ = await MainActor.run { self?.toast = nil }
        }
    }
}
