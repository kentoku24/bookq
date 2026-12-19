import BookqCore
import Combine
import CryptoKit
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

    /// Fixed-length ASCII key for v2 page storage. Hashing the exact UTF-8
    /// server path keeps Unicode-normalization variants distinct without
    /// expanding long Japanese names beyond filesystem filename limits.
    static func hashKey(for value: String) -> String {
        SHA256.hash(data: Data(value.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    /// "+" is deliberately impossible in legacy encoded leaf directories:
    /// component(for:) always stores a raw plus as "%2B". That makes this
    /// root disjoint from every legacy leaf shape, even for a server folder
    /// literally named "pages-v2+sha256".
    static let pageStoreDirectoryName = "pages-v2+sha256"

    static func pageLeafURL(pageScopeRoot: URL, leaf: String) -> URL {
        pageScopeRoot.appendingPathComponent(hashKey(for: leaf), isDirectory: true)
    }

    static func pageFileURL(pageScopeRoot: URL, folder: String, name: String) -> URL {
        pageLeafURL(pageScopeRoot: pageScopeRoot, leaf: folder)
            .appendingPathComponent(hashKey(for: name))
    }

    static func legacyLeafURL(scopedRoot: URL, leaf: String) -> URL {
        scopedRoot.appendingPathComponent(component(for: leaf), isDirectory: true)
    }

    static func legacyFileURL(scopedRoot: URL, folder: String, name: String) -> URL {
        legacyLeafURL(scopedRoot: scopedRoot, leaf: folder)
            .appendingPathComponent(name)
    }

    /// Scope root of the earlier in-root v2 layout
    /// (`BookqOffline/pages-v2+sha256/<sha256(scope)>`) that existed before
    /// the page store moved outside `BookqOffline`. Read as a compatibility
    /// fallback so pages downloaded by that build remain readable.
    static func legacyInRootV2ScopeRoot(scopedRoot: URL, pageScopeRoot: URL) -> URL {
        scopedRoot.deletingLastPathComponent()
            .appendingPathComponent(pageStoreDirectoryName, isDirectory: true)
            .appendingPathComponent(pageScopeRoot.lastPathComponent, isDirectory: true)
    }

    /// Shared placement/fallback rule for downloads and both media resolvers.
    /// New v2 hash storage wins, then the earlier in-root v2 layout, then
    /// exact raw legacy files. Dot segments never fall back because legacy
    /// lookup would interpret them as filesystem traversal rather than server
    /// data.
    static func localFileURL(scopedRoot: URL, pageScopeRoot: URL,
                             folder: String, name: String) -> URL? {
        let v2 = pageFileURL(pageScopeRoot: pageScopeRoot, folder: folder, name: name)
        if FileManager.default.fileExists(atPath: v2.path) { return v2 }
        let oldV2Root = legacyInRootV2ScopeRoot(
            scopedRoot: scopedRoot, pageScopeRoot: pageScopeRoot)
        let oldV2 = pageFileURL(pageScopeRoot: oldV2Root, folder: folder, name: name)
        if FileManager.default.fileExists(atPath: oldV2.path) { return oldV2 }
        guard !containsDotSegments(name) else { return nil }
        let legacy = legacyFileURL(scopedRoot: scopedRoot, folder: folder, name: name)
        return FileManager.default.fileExists(atPath: legacy.path) ? legacy : nil
    }

    /// Resolve a decoded `/view|image|thumb/` relative path to the exact
    /// recorded leaf and page-relative name. Longest leaf wins for archive
    /// inner paths; unrecorded paths retain the historical last-component
    /// fallback used by root loose images.
    static func pageReference(relativePath rel: String,
                              leaves: [String]) -> (folder: String, name: String) {
        var best: (leaf: String, name: String)?
        for leaf in leaves {
            guard let name = leafRelativePath(rel, leaf: leaf),
                  !name.isEmpty else { continue }
            if (best?.leaf.utf8.count ?? -1) < leaf.utf8.count {
                best = (leaf, name)
            }
        }
        if let best { return (best.leaf, best.name) }
        return ((rel as NSString).deletingLastPathComponent,
                (rel as NSString).lastPathComponent)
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
    private var pageScopeRoot = URL(fileURLWithPath: "/")
    private var leaves: [String] = []

    func update(scopedRoot: URL, pageScopeRoot: URL, leaves: [String]) {
        lock.lock()
        self.scopedRoot = scopedRoot
        self.pageScopeRoot = pageScopeRoot
        self.leaves = leaves.sorted()
        lock.unlock()
    }

    private func snapshot() -> (root: URL, pageRoot: URL, leaves: [String]) {
        lock.lock()
        defer { lock.unlock() }
        return (scopedRoot, pageScopeRoot, leaves)
    }

    private func localFileURL(root: URL, pageRoot: URL, folder: String, name: String) -> URL? {
        OfflinePathEncoding.localFileURL(
            scopedRoot: root, pageScopeRoot: pageRoot, folder: folder, name: name)
    }

    /// Same longest-recorded-leaf rule as OfflineStore.localFileURL(remoteURL:),
    /// evaluated against the immutable snapshot rather than MainActor state.
    func localFileURL(remoteURL url: URL) -> URL? {
        let (root, pageRoot, leaves) = snapshot()
        var path = url.path(percentEncoded: true)
        for prefix in ["/view/", "/image/", "/thumb/"] where path.hasPrefix(prefix) {
            path.removeFirst(prefix.count)
            // Decode the wire form exactly once: a literal percent in the
            // server filename stays "%" instead of collapsing into a space.
            guard let rel = path.removingPercentEncoding else { return nil }
            let ref = OfflinePathEncoding.pageReference(relativePath: rel, leaves: leaves)
            return localFileURL(root: root, pageRoot: pageRoot,
                                folder: ref.folder, name: ref.name)
        }
        return nil
    }
}

/// Per-work offline download store — `offline-core.js` + `storeAdapter.js`
/// equivalent. One record per leaf folder. v2 page bytes live in a sibling
/// `BookqOfflinePagesV2/<sha256(scope)>/<sha256(leaf)>/<sha256(page)>` store
/// (outside `BookqOffline`, so older builds' legacy-directory migration can
/// never move or discard them); raw leaf directories and `works.json` remain
/// as the read-only legacy compatibility shape. New records go to
/// `works-v2.json`, leaving legacy `works.json` untouched for older builds.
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
            viewRevision &+= 1
            mediaPathIndex.update(
                scopedRoot: scopedRoot,
                pageScopeRoot: pageScopeRoot,
                leaves: records.values.map(\.folder).sorted())
        }
    }
    /// Bumped on every published offline UI-state change for browse model
    /// cache keys.
    private(set) var viewRevision = 0

    private struct PersistedRecords: Codable {
        var version: Int
        var records: [String: LeafRecord]
    }
    @Published private(set) var downloading: Set<String> = [] {
        didSet { viewRevision &+= 1 }
    }
    @Published private(set) var stopping: Set<String> = [] {
        didSet { viewRevision &+= 1 }
    }
    @Published private(set) var listing: Set<String> = [] {
        didSet { viewRevision &+= 1 }
    }
    @Published private(set) var deleting: Set<String> = [] {
        didSet { viewRevision &+= 1 }
    }
    @Published private(set) var confirming: Set<String> = [] {
        didSet { viewRevision &+= 1 }
    }
    @Published private(set) var progressPct: [String: Double] = [:] {
        didSet { viewRevision &+= 1 }
    }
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
    /// v2 hashed page store, a sibling of `root`. Keeping it outside
    /// `BookqOffline` prevents legacy builds' migration from mistaking it for
    /// a pre-scope leaf folder.
    private let pageRoot: URL
    /// Namespace per server+account ("host|owner") so a switch never
    /// exposes another server's or user's downloads.
    private let scopeProvider: () -> String
    private var lastScope: String?

    private var activeScope: String { lastScope ?? scopeProvider() }

    private static func scopeDirectoryName(for scope: String) -> String {
        var cs = CharacterSet.alphanumerics
        cs.insert(charactersIn: "-_.")
        return scope.addingPercentEncoding(withAllowedCharacters: cs) ?? "anon"
    }

    private func scopedRoot(for scope: String) -> URL {
        root.appendingPathComponent(
            Self.scopeDirectoryName(for: scope), isDirectory: true)
    }

    private var scopedRoot: URL { scopedRoot(for: activeScope) }

    /// v2 page storage lives outside every legacy scope/leaf directory. A
    /// legacy page or archive member can therefore never collide with a
    /// fixed-length v2 filename, no matter what bytes its server name uses.
    private func pageScopeRoot(for scope: String) -> URL {
        pageRoot.appendingPathComponent(
            OfflinePathEncoding.hashKey(for: scope), isDirectory: true)
    }

    private var pageScopeRoot: URL { pageScopeRoot(for: activeScope) }

    private func pageLeafURL(for leaf: String) -> URL {
        OfflinePathEncoding.pageLeafURL(pageScopeRoot: pageScopeRoot, leaf: leaf)
    }

    /// Leaf directory of the earlier in-root v2 layout, used only to keep
    /// such downloads readable/prunable after the store moved outside root.
    private func legacyInRootPageLeafURL(for leaf: String) -> URL {
        let oldScopeRoot = OfflinePathEncoding.legacyInRootV2ScopeRoot(
            scopedRoot: scopedRoot, pageScopeRoot: pageScopeRoot)
        return OfflinePathEncoding.pageLeafURL(pageScopeRoot: oldScopeRoot, leaf: leaf)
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
        let resolvedRoot = root ?? fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BookqOffline", isDirectory: true)
        self.root = resolvedRoot
        self.pageRoot = resolvedRoot.deletingLastPathComponent()
            .appendingPathComponent(resolvedRoot.lastPathComponent + "PagesV2", isDirectory: true)
        lastScope = scopeProvider()
        migrateLegacyIfNeeded()
        load()
        migrateEarlierInRootV2PagesIfNeeded()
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
        // Leave the legacy `works.json` in place for older builds; load()
        // reads it as a read-only fallback and writes our separate v2 file.
        for name in items
        // Skip works.json, the active scope, other scopes
        // ("<enc>%7C<enc>"), the anonymous scope, and the pre-existing
        // in-root v2 page store from earlier builds. Legacy leaf encoding
        // never emits raw "+", so that directory cannot be a legacy leaf.
        where name != "works.json" && name != dst.lastPathComponent
            && !name.contains("%7C") && name != "anon"
            && name != OfflinePathEncoding.pageStoreDirectoryName {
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
        migrateEarlierInRootV2PagesIfNeeded()
        pruneOrphans()
    }

    /// Move pages written by the earlier in-root v2 layout
    /// (`BookqOffline/pages-v2+sha256/<scope>/<leaf>/<page>`) into the
    /// current external `pages-v2+sha256` sibling store once per scope.
    /// Existing new-store files win; records keep the exact folder/name so
    /// hashing is reversible from `LeafRecord.names`. Old empty leaf/scope
    /// directories are removed afterwards, leaving other scopes untouched.
    private func migrateEarlierInRootV2PagesIfNeeded() {
        let oldScopeRoot = OfflinePathEncoding.legacyInRootV2ScopeRoot(
            scopedRoot: scopedRoot, pageScopeRoot: pageScopeRoot)
        guard fm.fileExists(atPath: oldScopeRoot.path) else { return }
        for rec in records.values {
            let oldLeaf = OfflinePathEncoding.pageLeafURL(
                pageScopeRoot: oldScopeRoot, leaf: rec.folder)
            guard fm.fileExists(atPath: oldLeaf.path) else { continue }
            let newLeaf = pageLeafURL(for: rec.folder)
            try? fm.createDirectory(at: newLeaf, withIntermediateDirectories: true)
            for name in rec.names {
                let key = OfflinePathEncoding.hashKey(for: name)
                let oldFile = oldLeaf.appendingPathComponent(key)
                let newFile = newLeaf.appendingPathComponent(key)
                guard fm.fileExists(atPath: oldFile.path),
                      !fm.fileExists(atPath: newFile.path) else { continue }
                try? fm.moveItem(at: oldFile, to: newFile)
            }
            if let left = try? fm.contentsOfDirectory(atPath: oldLeaf.path),
               left.isEmpty {
                try? fm.removeItem(at: oldLeaf)
            }
        }
        removeIfEmpty(oldScopeRoot)
        removeIfEmpty(oldScopeRoot.deletingLastPathComponent())
    }

    private func removeIfEmpty(_ directory: URL) {
        guard let left = try? fm.contentsOfDirectory(atPath: directory.path),
              left.isEmpty else { return }
        try? fm.removeItem(at: directory)
    }

    // MARK: - Paths

    /// Deterministic legacy per-leaf directory. "" (root loose images) →
    /// "__root__". New v2 page bytes do not live here.
    func dirURL(for leaf: String) -> URL {
        OfflinePathEncoding.legacyLeafURL(scopedRoot: scopedRoot, leaf: leaf)
    }

    func fileURL(folder: String, name: String) -> URL {
        OfflinePathEncoding.pageFileURL(
            pageScopeRoot: pageScopeRoot, folder: folder, name: name)
    }

    /// On-disk copy for a downloaded page, if present.
    func localFileURL(folder: String, name: String) -> URL? {
        OfflinePathEncoding.localFileURL(
            scopedRoot: scopedRoot, pageScopeRoot: pageScopeRoot,
            folder: folder, name: name)
    }

    /// Map any remote image URL (`/image/`, `/view/`, `/thumb/`) back to a
    /// downloaded page file — the SW cache-first equivalent. Archive
    /// inner paths need the longest leaf-prefix match: `work.cbz` +
    /// `sub/01.jpg` belongs to leaf `work.cbz`, so splitting at the last
    /// "/" would look in the wrong leaf.
    func localFileURL(remoteURL url: URL) -> URL? {
        var path = url.path(percentEncoded: true)
        for prefix in ["/view/", "/image/", "/thumb/"] where path.hasPrefix(prefix) {
            path.removeFirst(prefix.count)
            // Decode the wire form exactly once: a literal percent in the
            // server filename stays "%" instead of collapsing into a space.
            guard let rel = path.removingPercentEncoding else { return nil }
            let ref = OfflinePathEncoding.pageReference(
                relativePath: rel, leaves: records.values.map(\.folder))
            return localFileURL(folder: ref.folder, name: ref.name)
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

    private func recordsURL(for scope: String) -> URL {
        scopedRoot(for: scope).appendingPathComponent("works-v2.json")
    }

    /// Legacy records file written by main and older builds. Read-only.
    private func legacyRecordsURL(for scope: String) -> URL {
        scopedRoot(for: scope).appendingPathComponent("works.json")
    }

    private var recordsURL: URL { recordsURL(for: activeScope) }

    private func isConcreteScope(_ scope: String) -> Bool {
        guard let sep = scope.lastIndex(of: "|") else { return false }
        return scope[scope.index(after: sep)...] != "anon"
    }

    private func decodeRecords(_ data: Data) -> (records: [String: LeafRecord], isV2: Bool)? {
        if let persisted = try? JSONDecoder().decode(PersistedRecords.self, from: data),
           persisted.version == 2 {
            return (canonicalRecords(persisted.records), true)
        }
        if let legacy = try? JSONDecoder().decode([String: LeafRecord].self, from: data) {
            return (canonicalRecords(legacy), false)
        }
        return nil
    }

    private func readRecords(for scope: String) -> (records: [String: LeafRecord], needsRewrite: Bool) {
        if let data = try? Data(contentsOf: recordsURL(for: scope)),
           let decoded = decodeRecords(data) {
            return (decoded.records, !decoded.isV2)
        }
        // Read-only migration inputs: the scoped legacy works.json (main or
        // the previous in-root v2 wrapper) is copied to works-v2.json on write
        // but never modified, so switching builds cannot wipe it.
        if let data = try? Data(contentsOf: legacyRecordsURL(for: scope)),
           let decoded = decodeRecords(data) {
            return (decoded.records, true)
        }
        return ([:], false)
    }

    private func load() {
        var stored = readRecords(for: activeScope)
        // Merge records an older build wrote to the scoped legacy works.json
        // while our works-v2.json already existed. The legacy file stays
        // read-only; if it is newer than v2 it wins for keys it contains.
        let legacyURL = legacyRecordsURL(for: activeScope)
        if let legacyData = try? Data(contentsOf: legacyURL),
           let legacy = decodeRecords(legacyData) {
            let v2URL = recordsURL(for: activeScope)
            let legacyDate = (try? legacyURL.resourceValues(
                forKeys: [.contentModificationDateKey]))?.contentModificationDate
            let v2Date = (try? v2URL.resourceValues(
                forKeys: [.contentModificationDateKey]))?.contentModificationDate
            let legacyWins = (legacyDate ?? .distantPast) > (v2Date ?? .distantPast)
            var merged = stored.records
            var changed = false
            for (key, record) in legacy.records {
                if let existing = merged[key] {
                    if legacyWins, existing != record {
                        merged[key] = record
                        changed = true
                    }
                } else {
                    merged[key] = record
                    changed = true
                }
            }
            if changed { stored = (merged, true) }
        }
        // Pre-scoping releases kept works.json directly under root. Read it
        // as a fallback for a concrete account and keep it untouched for main.
        if stored.records.isEmpty, isConcreteScope(activeScope),
           let data = try? Data(contentsOf: root.appendingPathComponent("works.json")),
           let decoded = decodeRecords(data) {
            stored = (decoded.records, true)
        }
        records = stored.records
        if stored.needsRewrite { persist() }
    }

    private func canonicalRecords(_ input: [String: LeafRecord]) -> [String: LeafRecord] {
        var out: [String: LeafRecord] = [:]
        for (_, rec) in input {
            out[key(for: rec.folder)] = rec
        }
        return out
    }

    private func persistRecords(_ records: [String: LeafRecord], forScope scope: String) {
        try? fm.createDirectory(at: scopedRoot(for: scope), withIntermediateDirectories: true)
        let payload = PersistedRecords(version: 2, records: records)
        if let data = try? JSONEncoder().encode(payload) {
            try? data.write(to: recordsURL(for: scope), options: .atomic)
        }
    }

    private func persist() {
        persistRecords(records, forScope: activeScope)
    }

    /// Drop records whose page storage vanished (files deleted externally).
    /// v2 downloads use the hashed page root; pre-v2 downloads only have the
    /// legacy raw leaf directory, so either shape keeps the record alive.
    private func pruneOrphans() {
        var dirty = false
        for (k, rec) in records {
            let hasV2 = fm.fileExists(atPath: pageLeafURL(for: rec.folder).path)
            let hasOldV2 = fm.fileExists(
                atPath: legacyInRootPageLeafURL(for: rec.folder).path)
            let hasLegacy = fm.fileExists(atPath: dirURL(for: rec.folder).path)
            if (!hasV2 && !hasOldV2 && !hasLegacy) || rec.cachedCount <= 0 {
                records.removeValue(forKey: k); dirty = true
            }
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
        let downloadScope = activeScope
        tasks[k] = Task {
            await self.runDownload(
                path: path, operationKey: k, leaves: leaves, downloadScope: downloadScope)
        }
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

    private func runDownload(path: String, operationKey: String, leaves: [String],
                             downloadScope: String) async {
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

            // Bind filesystem placement to the scope that started the
            // download. scopeChanged() cancels this task, but cancellation
            // delivery is asynchronous; writes must never follow the
            // replacement account's dynamic scope.
            let downloadPageRoot = pageScopeRoot(for: downloadScope)
            let downloadLegacyRoot = scopedRoot(for: downloadScope)
            var done = 0
            for leaf in leaves {
                guard let names = leafFiles[key(for: leaf)], !names.isEmpty else { continue }
                try fm.createDirectory(
                    at: OfflinePathEncoding.pageLeafURL(
                        pageScopeRoot: downloadPageRoot, leaf: leaf),
                    withIntermediateDirectories: true)
                var bytes: Int64 = 0
                var cached = 0
                do {
                    for (i, name) in names.enumerated() {
                        try checkAbort(operationKey)
                        let dest = OfflinePathEncoding.pageFileURL(
                            pageScopeRoot: downloadPageRoot, folder: leaf, name: name)
                        if let existing = OfflinePathEncoding.localFileURL(
                            scopedRoot: downloadLegacyRoot,
                            pageScopeRoot: downloadPageRoot,
                            folder: leaf, name: name) {
                            bytes += (try? existing.resourceValues(forKeys: [.fileSizeKey])
                                        .fileSize).map(Int64.init) ?? 0
                        } else {
                            guard let api else { throw CancellationError() }
                            let url = api.pageURL(folder: leaf, name: name,
                                                  original: originalImages())
                            let data = try await api.imageData(url: url)
                            // v2 storage is flat below the hashed leaf dir;
                            // archive inner "/" is part of the hash input,
                            // not a filesystem path.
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
                              bytes: bytes, thumb: names.first, names: names,
                              scope: downloadScope)
                } catch {
                    if isAbort(error) {
                        if cached > 0 {
                            putRecord(leaf: leaf, pageCount: names.count, cached: cached,
                                      bytes: bytes, thumb: names.first, names: names,
                                      scope: downloadScope)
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
                           bytes: Int64, thumb: String?, names: [String],
                           scope explicitScope: String? = nil) {
        let k = key(for: leaf)
        let targetScope = explicitScope ?? activeScope
        if targetScope == activeScope {
            let old = records[k]
            records[k] = LeafRecord(
                folder: leaf, pageCount: pageCount, cachedCount: cached,
                bytes: bytes, thumb: thumb, names: names,
                addedAt: old?.addedAt ?? nowMs(), lastReadAt: nowMs())
            persist()
            return
        }
        // Scope switches cancel in-flight downloads, but URLSession can
        // deliver the cancellation after the replacement scope is active.
        // The partial result still belongs to the account that started it;
        // write that account's works.json without exposing the record in
        // the replacement account's in-memory store.
        var stored = readRecords(for: targetScope).records
        let old = stored[k]
        stored[k] = LeafRecord(
            folder: leaf, pageCount: pageCount, cachedCount: cached,
            bytes: bytes, thumb: thumb, names: names,
            addedAt: old?.addedAt ?? nowMs(), lastReadAt: nowMs())
        persistRecords(stored, forScope: targetScope)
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
        let pageDirs = targets.map { pageLeafURL(for: $0) }
        let oldPageDirs = targets.map { legacyInRootPageLeafURL(for: $0) }
        let scope = lastScope
        Task {
            defer { deleting.remove(pathKey); showToast("削除しました") }
            for (i, t) in targets.enumerated() {
                if lastScope == scope { records[key(for: t)] = nil }
                try? fm.removeItem(at: dirs[i])
                try? fm.removeItem(at: pageDirs[i])
                try? fm.removeItem(at: oldPageDirs[i])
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
        touchRead(leaves: [leaf])
    }

    /// Batch variant for multi-chapter reader open: update every leaf in one
    /// published mutation and one works-v2.json write instead of rewriting the
    /// whole records file (and rebuilding download indexes) once per chapter.
    func touchRead(leaves: [String]) {
        let now = nowMs()
        var updated = records
        var changed = false
        for leaf in leaves {
            let k = key(for: leaf)
            guard var rec = updated[k] else { continue }
            rec.lastReadAt = now
            updated[k] = rec
            changed = true
        }
        guard changed else { return }
        records = updated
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
