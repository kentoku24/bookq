import BookqCore
import Combine
import Foundation
import UIKit


private enum OfflinePathEncoding {
    static func component(for leaf: String) -> String {
        var cs = CharacterSet.alphanumerics
        cs.insert(charactersIn: "-_.")
        return leaf.isEmpty
            ? "__root__"
            : leaf.addingPercentEncoding(withAllowedCharacters: cs) ?? "__root__"
    }

    /// Strip an exact `leaf + "/"` prefix in the same UTF-8 view used for
    /// the prefix test. `String.dropFirst` counts grapheme clusters; a page
    /// whose name starts with a combining mark can share one cluster with
    /// the separator and lose that mark. Byte slicing preserves the exact
    /// server filename while remaining safe because the matched prefix ends
    /// at a scalar boundary.
    static func leafRelativePath(_ rel: String, leaf: String) -> String? {
        if leaf.isEmpty { return rel }
        let prefix = leaf + "/"
        guard BrowseModel.pathHasPrefix(rel, prefix) else { return nil }
        let index = rel.utf8.index(
            rel.utf8.startIndex, offsetBy: prefix.utf8.count)
        return String(decoding: rel.utf8[index...], as: UTF8.self)
    }

    /// Storage form for one server-side page-relative path. Archive inner
    /// "/" remains a directory separator, but every segment is UTF-8
    /// percent-encoded like the wire form. This keeps canonically equivalent
    /// page names distinct on normalization-insensitive filesystems and
    /// prevents "." / ".." archive entries from becoming path traversal.
    static func pageRelativePath(for name: String) -> String {
        name.components(separatedBy: "/").map { segment in
            if segment == "." { return "%2E" }
            if segment == ".." { return "%2E%2E" }
            return ImageURL.encodeSegment(segment)
        }.joined(separator: "/")
    }

    static func containsDotSegments(_ name: String) -> Bool {
        name.components(separatedBy: "/").contains { $0 == "." || $0 == ".." }
    }
}

/// Thread-safe snapshot of the offline path shape used by the media pipeline.
/// OfflineStore itself is MainActor for UI state; copying only the small set
/// of leaf keys lets background image loads resolve local bytes without
/// hopping to — or doing file-exists syscalls on — the main actor.
private final class OfflineMediaPathIndex: @unchecked Sendable {
    private let lock = NSLock()
    private var scopedRoot = URL(fileURLWithPath: "/")
    private var leaves: [String] = []

    func update(scopedRoot: URL, leaves: [String]) {
        lock.lock()
        self.scopedRoot = scopedRoot
        self.leaves = leaves.sorted()
        lock.unlock()
    }

    private func snapshot() -> (root: URL, leaves: [String]) {
        lock.lock()
        defer { lock.unlock() }
        return (scopedRoot, leaves)
    }

    private func fileURL(root: URL, folder: String, name: String) -> URL {
        root.appendingPathComponent(OfflinePathEncoding.component(for: folder), isDirectory: true)
            .appendingPathComponent(OfflinePathEncoding.pageRelativePath(for: name))
    }

    private func legacyFileURL(root: URL, folder: String, name: String) -> URL {
        root.appendingPathComponent(OfflinePathEncoding.component(for: folder), isDirectory: true)
            .appendingPathComponent(name)
    }

    private func localFileURL(root: URL, folder: String, name: String) -> URL? {
        let f = fileURL(root: root, folder: folder, name: name)
        if FileManager.default.fileExists(atPath: f.path) { return f }
        // Downloads written before storage encoding keep working. They are
        // inherently ambiguous for canonically equivalent names, but the
        // fallback is the only way to preserve those legacy bytes.
        guard !OfflinePathEncoding.containsDotSegments(name) else { return nil }
        let legacy = legacyFileURL(root: root, folder: folder, name: name)
        return FileManager.default.fileExists(atPath: legacy.path) ? legacy : nil
    }

    /// Same longest-recorded-leaf rule as OfflineStore.localFileURL(remoteURL:),
    /// evaluated against the immutable snapshot rather than MainActor state.
    func localFileURL(remoteURL url: URL) -> URL? {
        let (root, leaves) = snapshot()
        var path = url.path(percentEncoded: true)
        for prefix in ["/view/", "/image/", "/thumb/"] where path.hasPrefix(prefix) {
            path.removeFirst(prefix.count)
            // Decode the wire form exactly once: a literal percent in the
            // server filename stays "%" instead of collapsing into a space.
            guard let rel = path.removingPercentEncoding else { return nil }
            var best: (leaf: String, name: String)?
            for leaf in leaves {
                guard let name = OfflinePathEncoding.leafRelativePath(rel, leaf: leaf),
                      !name.isEmpty else { continue }
                if (best?.leaf.utf8.count ?? -1) < leaf.utf8.count {
                    best = (leaf, name)
                }
            }
            if let best {
                return localFileURL(root: root, folder: best.leaf, name: best.name)
            }
            let name = (rel as NSString).lastPathComponent
            let folder = (rel as NSString).deletingLastPathComponent
            return localFileURL(root: root, folder: folder, name: name)
        }
        return nil
    }
}

/// Per-work offline download store — `offline-core.js` + `storeAdapter.js`
/// equivalent. One record per leaf folder; page files live under
/// `Documents/BookqOffline/<enc(folder)>/<name>`.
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

    /// Keys are `ServerPathEncoding` ASCII keys, never raw server paths.
    /// `LeafRecord.folder` remains the exact wire/filesystem path and is the
    /// authoritative decode target. External callers use `record(for:)` or
    /// `allRecords` so canonical-equivalent Unicode paths cannot collapse.
    @Published private(set) var records: [String: LeafRecord] = [:] {
        didSet {
            mediaPathIndex.update(
                scopedRoot: scopedRoot,
                leaves: records.values.map(\.folder).sorted())
        }
    }

    private struct PersistedRecords: Codable {
        var version: Int
        var records: [String: LeafRecord]
    }
    @Published private(set) var downloading: Set<String> = []
    @Published private(set) var stopping: Set<String> = []
    @Published private(set) var listing: Set<String> = []
    @Published private(set) var deleting: Set<String> = []
    @Published private(set) var confirming: Set<String> = []
    @Published private(set) var progressPct: [String: Double] = [:]
    /// Lightweight toast surface (DL完了/DL失敗/容量不足).
    @Published private(set) var toast: String?

    private let apiProvider: () -> BookqAPI?
    private let originalImages: () -> Bool
    private var api: BookqAPI? { apiProvider() }
    /// spec §6: a download may only START while online — AppModel wires
    /// this to `online.isOnline`. Defaults permissive for harnesses with
    /// no connectivity machine.
    var onlineProvider: () -> Bool = { true }
    private var tasks: [String: Task<Void, Never>] = [:]
    private var stopRequested: Set<String> = []
    private var toastTask: Task<Void, Never>?

    private let fm = FileManager.default
    private let root: URL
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

    private let mediaPathIndex = OfflineMediaPathIndex()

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
        let legacy = root.appendingPathComponent("works.json")
        try? fm.moveItem(at: legacy, to: recordsURL)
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

    /// Deterministic per-leaf directory. "" (root loose images) → "__root__".
    func dirURL(for leaf: String) -> URL {
        scopedRoot.appendingPathComponent(
            OfflinePathEncoding.component(for: leaf), isDirectory: true)
    }

    func fileURL(folder: String, name: String) -> URL {
        dirURL(for: folder).appendingPathComponent(
            OfflinePathEncoding.pageRelativePath(for: name))
    }

    private func legacyFileURL(folder: String, name: String) -> URL {
        dirURL(for: folder).appendingPathComponent(name)
    }

    /// On-disk copy for a downloaded page, if present.
    func localFileURL(folder: String, name: String) -> URL? {
        let f = fileURL(folder: folder, name: name)
        if fm.fileExists(atPath: f.path) { return f }
        guard !OfflinePathEncoding.containsDotSegments(name) else { return nil }
        let legacy = legacyFileURL(folder: folder, name: name)
        return fm.fileExists(atPath: legacy.path) ? legacy : nil
    }

    /// Map any remote image URL (`/image/`, `/view/`, `/thumb/`) back to a
    /// downloaded page file — the SW cache-first equivalent. Archive
    /// inner paths need the longest leaf-prefix match: `work.cbz` +
    /// `sub/01.jpg` saves under `dir(work.cbz)/sub/01.jpg`, so splitting
    /// at the last "/" would look in the wrong leaf.
    func localFileURL(remoteURL url: URL) -> URL? {
        var path = url.path(percentEncoded: true)
        for prefix in ["/view/", "/image/", "/thumb/"] where path.hasPrefix(prefix) {
            path.removeFirst(prefix.count)
            // Decode the wire form exactly once: a literal percent in the
            // server filename stays "%" instead of collapsing into a space.
            guard let rel = path.removingPercentEncoding else { return nil }
            // Longest recorded leaf that prefixes the remote path.
            var best: (leaf: String, name: String)?
            for leaf in records.values.map(\.folder) {
                guard let name = OfflinePathEncoding.leafRelativePath(rel, leaf: leaf),
                      !name.isEmpty else { continue }
                if (best?.leaf.utf8.count ?? -1) < leaf.utf8.count {
                    best = (leaf, name)
                }
            }
            if let best { return localFileURL(folder: best.leaf, name: best.name) }
            // No recorded leaf — last-component split fallback.
            let name = (rel as NSString).lastPathComponent
            let folder = (rel as NSString).deletingLastPathComponent
            return localFileURL(folder: folder, name: name)
        }
        return nil
    }


    /// Nonisolated media-pipeline resolver. It reads only the lock-protected
    /// leaf/root snapshot, never the MainActor-published records dictionary.
    nonisolated func mediaFileURL(remoteURL url: URL) -> URL? {
        mediaPathIndex.localFileURL(remoteURL: url)
    }

    private func key(for path: String) -> String {
        ServerPathEncoding.key(for: path)
    }

    func record(for path: String) -> LeafRecord? {
        records[key(for: path)]
    }

    var allRecords: [LeafRecord] {
        records.values.sorted {
            $0.folder.utf8.lexicographicallyPrecedes($1.folder.utf8)
        }
    }

    func progressFraction(for path: String) -> Double? {
        progressPct[key(for: path)]
    }

    func isDownloading(_ path: String) -> Bool {
        downloading.contains(key(for: path))
    }

    func isListing(_ path: String) -> Bool {
        listing.contains(key(for: path))
    }

    // MARK: - Records / persistence

    private var recordsURL: URL { scopedRoot.appendingPathComponent("works.json") }

    private func load() {
        guard let data = try? Data(contentsOf: recordsURL) else {
            records = [:]; return
        }
        // v2 wraps the map explicitly. v1 files were bare dictionaries keyed
        // by raw paths; migrate each authoritative `folder` into a byte-exact
        // encoded key. Existing canonical collisions cannot be recovered, but
        // new writes no longer create them.
        if let persisted = try? JSONDecoder().decode(PersistedRecords.self, from: data),
           persisted.version == 2 {
            records = canonicalRecords(persisted.records)
        } else if let legacy = try? JSONDecoder().decode([String: LeafRecord].self, from: data) {
            records = canonicalRecords(legacy)
            persist()
        } else {
            records = [:]
        }
    }

    private func canonicalRecords(_ input: [String: LeafRecord]) -> [String: LeafRecord] {
        var out: [String: LeafRecord] = [:]
        for (_, rec) in input {
            out[key(for: rec.folder)] = rec
        }
        return out
    }

    private func persist() {
        try? fm.createDirectory(at: scopedRoot, withIntermediateDirectories: true)
        let payload = PersistedRecords(version: 2, records: records)
        if let data = try? JSONEncoder().encode(payload) {
            try? data.write(to: recordsURL, options: .atomic)
        }
    }

    /// Drop records whose directory vanished (files deleted externally).
    private func pruneOrphans() {
        var dirty = false
        for (k, rec) in records where !fm.fileExists(atPath: dirURL(for: rec.folder).path)
            || rec.cachedCount <= 0 {
            if fm.fileExists(atPath: dirURL(for: rec.folder).path) && rec.cachedCount > 0 {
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
        records[key(for: rec.folder)] = rec
        persist()
    }

    // MARK: - State machine (getOfflineBtnState + isFolderOffline + partial)

    /// Leaf-most leaves — drop leaves that are ancestors of other leaves
    /// (`_leafMost`: every path prefix ending at a "/" is an ancestor).
    private func leafMost(_ leaves: [String]) -> [String] {
        var ancestors: Set<String> = []
        for lp in leaves {
            var from = lp.startIndex
            while let i = lp[from...].firstIndex(of: "/") {
                ancestors.insert(key(for: String(lp[lp.startIndex..<i])))
                from = lp.index(after: i)
            }
        }
        return leaves.filter { !ancestors.contains(key(for: $0)) }
    }

    func partialProgress(leaves: [String]) -> (cached: Int, total: Int, pct: Double) {
        var cached = 0, total = 0, cachedLeaves = 0
        for lp in leafMost(leaves) {
            if let rec = record(for: lp) {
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
        if record(for: path) != nil { return true }
        if leaves.count > 1 || (leaves.count == 1 && !BrowseModel.pathEquals(leaves[0], path)) {
            return !leaves.isEmpty && leaves.allSatisfy { record(for: $0) != nil }
        }
        return false
    }

    func buttonState(_ path: String, leaves: [String]) -> BtnState {
        let k = key(for: path)
        if confirming.contains(k) { return .confirmDelete }
        if deleting.contains(k) { return .deleting }
        if stopping.contains(k) { return .stopping }
        if downloading.contains(k) {
            return listing.contains(k) ? .listing : .downloading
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
        let k = key(for: path)
        guard tasks[k] == nil, api != nil else { return }
        downloading.insert(k)
        listing.insert(k)
        stopRequested.remove(k)
        showToast(nil)
        tasks[k] = Task { await self.runDownload(path: path, operationKey: k, leaves: leaves) }
    }

    /// Tap while downloading → abort, keep partial (web single-tap stop).
    func stop(path: String) {
        let k = key(for: path)
        guard downloading.contains(k) else { return }
        stopping.insert(k)
        stopRequested.insert(k)
        tasks[k]?.cancel()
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

    private func runDownload(path: String, operationKey: String, leaves: [String]) async {
        defer {
            tasks[operationKey] = nil
            downloading.remove(operationKey)
            stopping.remove(operationKey)
            listing.remove(operationKey)
            progressPct[operationKey] = nil
        }
        var leafFiles: [String: [String]] = [:]
        var totalFiles = 0
        do {
            // Listing phase
            for leaf in leaves {
                try checkAbort(operationKey)
                guard let api else { throw CancellationError() }
                let names = try await api.images(folder: leaf)
                leafFiles[key(for: leaf)] = names
                totalFiles += names.count
            }
            listing.remove(operationKey)
            if totalFiles == 0 { showToast("DL失敗: 画像が見つかりません"); return }

            var done = 0
            for leaf in leaves {
                guard let names = leafFiles[key(for: leaf)], !names.isEmpty else { continue }
                try fm.createDirectory(at: dirURL(for: leaf),
                                       withIntermediateDirectories: true)
                var bytes: Int64 = 0
                var cached = 0
                do {
                    for (i, name) in names.enumerated() {
                        try checkAbort(operationKey)
                        let dest = fileURL(folder: leaf, name: name)
                        if let existing = localFileURL(folder: leaf, name: name) {
                            bytes += (try? existing.resourceValues(forKeys: [.fileSizeKey])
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
                        progressPct[operationKey] = Double(done) / Double(totalFiles)
                        if !BrowseModel.pathEquals(leaf, path) {
                            progressPct[key(for: leaf)] = Double(i + 1) / Double(names.count)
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
        let k = key(for: leaf)
        let old = records[k]
        records[k] = LeafRecord(
            folder: leaf, pageCount: pageCount, cachedCount: cached,
            bytes: bytes, thumb: thumb, names: names,
            addedAt: old?.addedAt ?? nowMs(), lastReadAt: nowMs())
        persist()
    }

    /// `deleteWork` equivalent — every leaf record + the folder key itself.
    func delete(path: String, leaves: [String]) {
        let pathKey = key(for: path)
        guard !deleting.contains(pathKey) else { return }
        deleting.insert(pathKey)
        confirming.remove(pathKey)
        var seen: Set<String> = []
        let targets = (leaves + [path]).filter {
            seen.insert(key(for: $0)).inserted
        }
        // Bind to THIS scope's dirs now — dirURL() re-reads scopeProvider,
        // so resolving inside the Task could hit the next scope's dirs and
        // wipe a same-named work there. The stale-scope record is left
        // behind on purpose: pruneOrphans() drops it on the next visit.
        let dirs = targets.map { dirURL(for: $0) }
        let scope = lastScope
        Task {
            defer { deleting.remove(pathKey); showToast("削除しました") }
            for (i, t) in targets.enumerated() {
                if lastScope == scope { records[key(for: t)] = nil }
                try? fm.removeItem(at: dirs[i])
            }
            if lastScope == scope { persist() }
        }
    }

    /// Cached image names for offline reading — listing ∩ existing files.
    func downloadedNames(leaf: String) -> [String]? {
        guard let rec = record(for: leaf) else { return nil }
        let present = rec.names.filter {
            localFileURL(folder: leaf, name: $0) != nil
        }
        return present.isEmpty ? nil : present
    }

    /// Reader entry — bump lastReadAt for LRU ordering (getOldest parity).
    func touchRead(leaf: String) {
        let k = key(for: leaf)
        guard var rec = records[k] else { return }
        rec.lastReadAt = nowMs()
        records[k] = rec
        persist()
    }

    // MARK: - Confirm-delete (double-tap) + toast

    /// Tap on a COMPLETE button → arm confirm; second tap within 3s deletes.
    /// Mirrors `_confirmMap` + outside-click reset.
    func armConfirm(_ path: String, onSecond: () -> Void) {
        let k = key(for: path)
        if confirming.contains(k) {
            confirming.remove(k)
            onSecond()
            return
        }
        confirming.insert(k)
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            _ = await MainActor.run { self?.confirming.remove(k) }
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
