import BookqCore
import Combine
import Foundation
import UIKit

/// One folder whose name matched a local search (spec 7.4 フォルダ名で一致).
/// `chain` is the composed path of every ancestor from the root down —
/// tapping a shelf result rebuilds the navigation stack from it, so Back
/// walks up the real hierarchy instead of jumping to the root.
struct FolderMatch: Identifiable, Equatable {
    var path: String
    var node: TreeNode
    var chain: [String]
    /// By bytes: NFC and NFD spellings are two folders on the server.
    var id: String { ServerPath.key(path) }
}

/// Folder tree + hidden-root state. Loaded on boot, refreshed via
/// `/api/v1/index/refresh` + generation tracking (`reload`).
@MainActor
final class LibraryStore: ObservableObject {
    @Published private(set) var tree: [TreeNode] = [] {
        didSet {
            parentIndexCache = nil
            browseCache = nil
            pageless = BrokenVolumes.candidates(in: tree)
        }
    }
    /// The volumes `tree` lists without a page.
    private var pageless: [String] = []
    @Published private(set) var generation: Int = 0
    /// Told only while there is no tree, when it shows as 読み込み中…: the 3 s
    /// poll must not redraw a shelf that stays as it is. Among the rest, that
    /// makes the items of an open long-press menu anew, and a tap that is on
    /// its way to one of them is lost (削除 did nothing).
    private(set) var loading = false {
        willSet { if tree.isEmpty { objectWillChange.send() } }
    }
    @Published private(set) var error: String?

    /// Hidden-root judgment lives in VisibilityStore (server-owned,
    /// guarded). Set post-init so the store can be constructed first;
    /// attaching republishes the top-level set (snapshot trees too).
    var visibility: VisibilityStore? {
        didSet {
            republishTopLevel()
            // 全表示 lists the hidden volumes too: ask about those as well.
            showAllTurnedOn = visibility?.$showAll.removeDuplicates().dropFirst()
                .filter { $0 }
                .sink { [weak self] _ in self?.brokenCheck.start() }
        }
    }
    private var showAllTurnedOn: AnyCancellable?

    /// Offline download records + connectivity state (docs/offline-spec.md
    /// §6). Set post-init by AppModel — while the machine is not `.online`
    /// the browse queries below apply the uniform download filter:
    /// intermediate folders appear only when they contain downloaded
    /// content, and leaf tiles appear greyed unless readable offline.
    var offline: OfflineStore? {
        didSet { browseCache = nil }
    }
    var online: OnlineStatusStore? {
        didSet { browseCache = nil }
    }
    /// When the books came in (届いた順). Set post-init by AppModel; told
    /// about every tree the server answers.
    var arrivals: ArrivalDates?
    /// The server answered with another tree.
    var onTreeChanged: () -> Void = {}
    /// How the folder names are read: the name searches and 題名（読み順）.
    let titles: TitleReadings
    /// The order the browse levels are in (`levelItems`).
    let orders = LevelOrders()

    /// Connectivity gate for browse filtering — `connecting` shares the
    /// offline presentation (spec §6).
    private var offlineMode: Bool { online?.isOnline == false }

    private let api: BookqAPI
    private var etag: String?
    private var loadedOnce = false

    /// Snapshot of the last good tree — the web equivalent is the SW
    /// NetworkFirst cache of `/api/v1/tree`, which lets the PWA browse (and
    /// open downloaded works) while offline. Keyed per server base URL so
    /// switching servers can't leak the previous server's tree.
    private let snapshotURL: URL

    init(api: BookqAPI, titles: TitleReadings = TitleReadings()) {
        self.api = api
        self.titles = titles
        snapshotURL = FileManager.default.urls(for: .applicationSupportDirectory,
                                               in: .userDomainMask)[0]
            .appendingPathComponent(Self.snapshotFileName(host: api.baseURL.host))
        restoreSnapshot()
    }

    /// Every snapshot's name starts with this (`-uitestReset` removes them).
    nonisolated static let snapshotFilePrefix = "tree-"

    /// `tree-<host>.json` in Application Support, one per server host.
    nonisolated static func snapshotFileName(host: String?) -> String {
        var cs = CharacterSet.alphanumerics
        cs.insert(charactersIn: "-_")
        let key = (host ?? "default")
            .addingPercentEncoding(withAllowedCharacters: cs) ?? "default"
        return "\(snapshotFilePrefix)\(key).json"
    }

    /// Callers of `reload()` waiting for the in-flight load to finish.
    private var loadWaiters: [CheckedContinuation<Void, Never>] = []

    /// Initial + incremental load. `force` bypasses the ETag/generation skip.
    /// A call made while another load runs returns at once (the poll and
    /// the online recovery never stack requests) — `reload()` is the
    /// entry point that must not be dropped. `refreshVisibility: false`
    /// leaves the visibility GET to the caller (`reload` awaits its own).
    func load(force: Bool = false, refreshVisibility: Bool = true) async {
        guard !loading else { return }
        loading = true
        defer {
            loading = false
            let waiters = loadWaiters
            loadWaiters = []
            for waiter in waiters { waiter.resume() }
        }
        // Assign only on change: every @Published write re-renders the
        // whole browse grid, and a healthy 3 s poll would otherwise pay
        // for an error→nil write that changes nothing. With a tree the last
        // error stays until an answer comes: it is not shown then, and each
        // poll of a server that fails would take it back and tell it again.
        if error != nil, tree.isEmpty { error = nil }
        do {
            let result: TreeResult
            if loadedOnce && !force {
                result = try await api.tree(since: generation, etag: etag)
            } else {
                result = try await api.tree()
            }
            if error != nil { error = nil }
            var treeChanged = false
            switch result {
            case .nodes(_, let tree, let gen, let etag):
                self.tree = tree
                self.generation = gen      // v1 envelope carries it — no ETag parse
                self.etag = etag
                loadedOnce = true
                treeChanged = true
            case .notModified:
                break
            }
            republishTopLevel()
            arrivals?.treeLoaded(changed: treeChanged)
            if refreshVisibility { Task { await visibility?.refresh() } }
            if treeChanged {
                saveSnapshot()
                brokenCheck.start()
                onTreeChanged()
            }
        } catch {
            let words = error.localizedDescription
            if self.error != words { self.error = words }
        }
    }

    /// The server is reachable again: the tree, and the broken volumes also
    /// when it did not change.
    func loadAfterRecovery() async {
        let asked = brokenCheck.starts
        await load()
        if brokenCheck.starts == asked { brokenCheck.start() }
    }

    /// Republish the top-level _fullPath set to the visibility store —
    /// web republishes `setTopLevelPaths` on every (re)index too.
    private func republishTopLevel() {
        visibility?.setTopLevelPaths(tree.filter { $0.isFolder }.map { $0.name })
    }

    // MARK: - Offline snapshot

    private struct Snapshot: Codable {
        var tree: [TreeNode]
        var generation: Int
    }

    private func saveSnapshot() {
        struct Env: Encodable { var snapshot: Snapshot }
        let snap = Snapshot(tree: tree, generation: generation)
        try? FileManager.default.createDirectory(
            at: snapshotURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(Env(snapshot: snap)) {
            try? data.write(to: snapshotURL, options: .atomic)
        }
    }

    /// Pre-populate `tree` before the first fetch — offline launches get
    /// last-known folders immediately (SW-cached /api/v1/tree parity).
    private func restoreSnapshot() {
        struct Env: Decodable { var snapshot: Snapshot }
        guard let data = try? Data(contentsOf: snapshotURL),
              let snap = try? JSONDecoder().decode(Env.self, from: data).snapshot
        else { return }
        tree = snap.tree
        generation = snap.generation
        republishTopLevel()
    }

    private var pollTask: Task<Void, Never>?
    /// The shell asked for the fill poll (online). Kept apart from the
    /// running task so a reader-suspension can end without losing it.
    private var pollRequested = false

    /// Reader on screen (spec 7.1): the poll stops so tree/visibility GETs
    /// never compete with page fetches on the tailnet, and the browse grid
    /// under the cover is not re-rendered every 3 s while someone reads.
    /// Clearing it resumes a poll that was requested in the meantime.
    var pollingSuspended = false {
        didSet {
            guard pollingSuspended != oldValue else { return }
            applyPolling()
        }
    }

    /// True while the poll loop is armed (tests and diagnostics).
    var isPolling: Bool { pollTask != nil }

    /// Web fill-poll equivalent: while the app is active, re-request the
    /// tree delta (`?since=<gen>`) on a fixed 3s cadence so newly added
    /// works appear without a manual refresh. Polls only exist while
    /// online — the shell stops them on every non-online transition
    /// (spec §3: offline performs no automatic retry).
    func startPolling() {
        guard online?.isOnline != false else { return }
        pollRequested = true
        pollTask?.cancel()
        pollTask = nil
        applyPolling()
    }

    /// Suspend the tree poll — spec §3 offline pause / spec §7 resume.
    func stopPolling() {
        pollRequested = false
        applyPolling()
    }

    private func applyPolling() {
        guard pollRequested, !pollingSuspended else {
            pollTask?.cancel()
            pollTask = nil
            return
        }
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard !Task.isCancelled else { return }
                if UIApplication.shared.applicationState == .active {
                    await self?.load()
                }
            }
        }
    }

    /// What came of asking the server to read its library again.
    enum Rescan: Equatable {
        case done
        /// It is not through yet. It finishes without us, and the 3 s poll
        /// brings what it finds.
        case goesOn
        /// Why the shelf may not be what the library is.
        case failed(String)
        /// There is no connection, or the server or account was changed.
        case notAsked
    }

    /// Pull-to-refresh on a browse level, and 再読み込み in the menu: ask the
    /// server to scan the library again — the tree it already has does not
    /// hold a work added a moment ago — then fetch the whole tree (not a
    /// `since` delta) and the visibility snapshot, also when the scan was
    /// refused. Offline the scan is asked for only once the tree request
    /// has found that the server is back.
    @discardableResult
    func reload() async -> Rescan {
        var rescan = Rescan.notAsked
        var treeError = offlineMode ? await loadWholeTree() : nil
        if treeError == nil {
            rescan = await askForRescan()
            treeError = await loadWholeTree()
        }
        // Same for visibility: a GET the poll sent before the pull cannot
        // answer it.
        await visibility?.refresh(afterChange: true)
        // Not asked for, there is nothing to tell: offline the badge says it.
        guard rescan != .notAsked, let treeError else { return rescan }
        return .failed(treeError)
    }

    /// A call during a running load (the 3 s poll, an online recovery) waits
    /// for it and then fetches once more — that load may have been sent
    /// before the change the user is pulling for, so it cannot stand in for
    /// this one. Returns what went wrong, before the next poll clears it.
    private func loadWholeTree() async -> String? {
        await waitForRunningLoad()
        await load(force: true, refreshVisibility: false)
        return error
    }

    private func askForRescan() async -> Rescan {
        do {
            do {
                try await api.refresh()
            } catch let error as URLError where error.code == .networkConnectionLost {
                // Mostly a kept connection that was gone when the app came
                // back to it: the server never got the question.
                try await api.refresh()
            }
            return .done
        } catch let error as URLError where [.timedOut, .networkConnectionLost].contains(error.code) {
            return .goesOn
        } catch APIError.status(504), APIError.status(524) {
            // A proxy in between did not wait longer (524: Cloudflare's).
            return .goesOn
        } catch APIError.staleCredentialScope {
            return .notAsked
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Returns once no load runs. No suspension lies between the return and
    /// the caller's `load` setting `loading` (both on the main actor), so no
    /// poll can slip in between.
    private func waitForRunningLoad() async {
        while loading {
            await withCheckedContinuation { loadWaiters.append($0) }
        }
    }

    /// Callers parked in `waitForRunningLoad` (tests).
    var loadWaiterCountForTesting: Int { loadWaiters.count }

    // MARK: - Queries

    /// The browse surface and its lookups, built once and kept until an
    /// input changes. Every tile asks `node(at:)` / `leafPaths(under:)`
    /// on each render (progress bar, download state), and so do the
    /// shelves, the series header and every search result. Offline the
    /// surface is the snapshot plus nodes synthesized from the download
    /// records, which used to be rebuilt on every one of those calls
    /// (records × tiles walks on the main actor; reviews of
    /// ai/ios-reading-ux-rewrite and ai/ios-reading-experience-rewrite,
    /// whose `BrowseIndex` / `ensureDerived` memo the same thing).
    ///
    /// Dropped when `tree` changes, when `offline` / `online` are
    /// replaced, and when the online/offline gate flips. While `records`
    /// count, a change of them rebuilds it only when the surface
    /// can see it (`offlineTreeInputsChanged`) — opening a chapter stamps
    /// `lastReadAt` (`touchRead`) and leaves it as it was.
    private struct BrowseCache {
        /// Built for the offline surface.
        var offline: Bool
        /// `OfflineStore.recordsRevision` it was checked against (0 when no
        /// record can show).
        var recordsRevision: Int
        /// The records it was built from (`shownRecords`).
        var records: ServerPathMap<OfflineStore.LeafRecord>
        var index: BrowseIndex
        /// `leafPaths(under:)` answers, per path.
        var leafPaths: ServerPathMap<[String]> = [:]
    }
    private var browseCache: BrowseCache?
    /// How many times the browse surface was built (tests).
    private(set) var browseBuilds = 0

    /// The current browse surface, rebuilt first when an input changed.
    private var browse: BrowseIndex {
        let offlineNow = offlineMode
        let revision = offlineNow || !pageless.isEmpty ? (offline?.recordsRevision ?? 0) : 0
        if let cache = browseCache, cache.offline == offlineNow {
            if cache.recordsRevision == revision { return cache.index }
            let records = shownRecords
            if !Self.offlineTreeInputsChanged(from: cache.records, to: records) {
                browseCache?.recordsRevision = revision
                browseCache?.records = records
                return cache.index
            }
        }
        let records = shownRecords
        let index = BrowseIndex(roots: displayTree(records: records))
        browseCache = BrowseCache(offline: offlineNow, recordsRevision: revision,
                                  records: records, index: index)
        browseBuilds += 1
        titles.follow(index.roots)
        return index
    }

    /// The records that show in the browse surface: offline all of them,
    /// online those of volumes the server lists without a page while every
    /// page is here: with only some it is no book (`isBroken`).
    private var shownRecords: ServerPathMap<OfflineStore.LeafRecord> {
        guard let offline else { return [:] }
        if offlineMode { return offline.records }
        var whole: ServerPathMap<OfflineStore.LeafRecord> = [:]
        for path in pageless where offline.isFullyDownloaded(leaf: path) {
            whole[path] = offline.records[path]
        }
        return whole
    }

    /// Whether the offline surface built from `old` could differ from one
    /// built from `new`: it reads only usable records (`cachedCount > 0`)
    /// and, of those, the folder, the page names and the cover — compared
    /// by bytes, like the keys. Byte counts, page totals and the read /
    /// added stamps do not show in it.
    nonisolated static func offlineTreeInputsChanged(
        from old: ServerPathMap<OfflineStore.LeafRecord>,
        to new: ServerPathMap<OfflineStore.LeafRecord>) -> Bool {
        var usable = 0
        for (path, was) in old where was.cachedCount > 0 {
            usable += 1
            guard let now = new[path], now.cachedCount > 0,
                  ServerPath.same(now.folder, was.folder),
                  sameBytes(now.thumb, was.thumb),
                  sameBytes(now.names, was.names) else { return true }
        }
        var usableNow = 0
        for (_, now) in new where now.cachedCount > 0 { usableNow += 1 }
        return usableNow != usable
    }

    nonisolated private static func sameBytes(_ a: String?, _ b: String?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case let (a?, b?): return ServerPath.same(a, b)
        default: return false
        }
    }

    nonisolated private static func sameBytes(_ a: [String], _ b: [String]) -> Bool {
        guard a.count == b.count else { return false }
        // A `touchRead` copies the record, so the listing is usually the
        // very same buffer.
        let shared = a.withUnsafeBufferPointer { pa in
            b.withUnsafeBufferPointer { pb in pa.baseAddress == pb.baseAddress }
        }
        return shared || zip(a, b).allSatisfy { ServerPath.same($0, $1) }
    }

    /// The browse surface: `tree`, with their pages in the volumes it lists
    /// without any, plus synthesized nodes for download records missing from
    /// the snapshot (spec §8's works-record union; web `_mergeOfflineTree`).
    private func displayTree(records recs: ServerPathMap<OfflineStore.LeafRecord>) -> [TreeNode] {
        var merged = tree
        for (_, rec) in recs where rec.cachedCount > 0 && !rec.folder.isEmpty {
            // Web `missing` check parity: only synthesize paths absent from
            // the tree. node(at:) resolves flattened names by composed path,
            // so a record on an existing flattened leaf (`a`→`b/c`) is
            // skipped — synthesizing would double a `a/b` folder beside it.
            guard let node = BrowseModel.node(at: rec.folder, in: merged) else {
                ensureSynthPath(&merged, rec)
                continue
            }
            if BrokenVolumes.isCandidate(node) {
                BrokenVolumes.fill(rec.folder, with: rec.names, in: &merged)
            }
        }
        return merged
    }

    /// Web `_ensureSynthPath`: materialize one folder chain from a record
    /// path. Level matching compares COMPOSED paths (parent + "/" + name)
    /// so flattened `a/b` node names cannot be confused for depth. The
    /// synthesized leaf gets image children from `rec.names`, which makes
    /// every leaf predicate (`hasOnlyImages`, `drillsDown`, `leafPaths`)
    /// work without a flag. Leaf-ancestor guard: a record whose path
    /// passes through an existing leaf node is skipped — synthesizing
    /// inside it would turn the leaf mixed and double-render rows.
    private func ensureSynthPath(_ nodes: inout [TreeNode],
                                 _ rec: OfflineStore.LeafRecord,
                                 prefix: String = "") {
        let segs = ServerPath.components(rec.folder, omittingEmpty: true)
        guard !segs.isEmpty else { return }
        func step(_ level: inout [TreeNode], _ i: Int, _ acc: String) {
            guard i < segs.count else { return }
            let full = acc.isEmpty ? segs[i] : acc + "/" + segs[i]
            var idx = level.firstIndex {
                $0.isFolder && ServerPath.same(BrowseModel.fullPath(acc, $0.name), full)
            }
            if idx == nil {
                var n = TreeNode(name: segs[i], type: "folder", children: [])
                if i == segs.count - 1 {
                    n.children = rec.names.map { TreeNode(name: $0, type: "image") }
                    n.thumb = rec.thumb
                }
                level.append(n)
                idx = level.count - 1
            }
            guard let j = idx else { return }
            if BrowseModel.hasOnlyImages(level[j]) { return }   // leaf guard
            if level[j].children == nil { level[j].children = [] }
            step(&level[j].children!, i + 1, full)
        }
        step(&nodes, 0, prefix)
    }

    func node(at path: String) -> TreeNode? {
        browse.node(at: path)
    }

    // MARK: - Volumes that cannot be opened

    private(set) lazy var brokenCheck = BrokenVolumeCheck(
        api: api,
        // Also those the device has a copy of (`isBroken`): it can go at any
        // time, and then the answer has to be there.
        candidates: { [weak self] in self?.pageless ?? [] },
        showAll: { [weak self] in self?.visibility?.showAll ?? false },
        isHidden: { [weak self] in self?.visibility?.guardPath($0) == .hidden },
        willChange: { [weak self] in self?.objectWillChange.send() })

    /// The server says that the file of `path` is damaged. True also for a
    /// folder inside a damaged archive, which the tree no longer has.
    func isDamaged(_ path: String) -> Bool { brokenCheck.volume(of: path) != nil }

    /// `path` cannot be opened: its file is damaged, and not every page is on
    /// the device. Offline some are enough, as for any other volume.
    func isBroken(_ path: String) -> Bool {
        guard isDamaged(path) else { return false }
        return offlineMode ? !subtreeHasDownload(path)
            : offline?.isFullyDownloaded(leaf: path) != true
    }

    // MARK: - Offline predicates (spec §6 — web app.js parity)

    /// Any usable download record at all.
    func hasAnyDownload() -> Bool {
        offline?.records.values.contains { $0.cachedCount > 0 } ?? false
    }

    /// `path`'s subtree (incl. its own record) holds a download.
    func subtreeHasDownload(_ path: String) -> Bool {
        guard let recs = offline?.records, !path.isEmpty else { return false }
        return recs.contains { $0.value.cachedCount > 0
            && ServerPath.isSameOrDescendant($0.key, of: path) }
    }

    /// A leaf's own record is present and non-empty (web `_isReadablePath`).
    func readable(_ leaf: String) -> Bool {
        (offline?.records[leaf]?.cachedCount ?? 0) > 0
    }

    /// `_offlineWorkReadable`: EVERY leaf path of the work must carry a
    /// usable record. `""` (root loose images) maps to `[""]` — web
    /// `computeLeafPathsFor("")` finds no node and falls back likewise.
    func workReadable(_ path: String) -> Bool {
        var leaves = path.isEmpty ? [""] : leafPaths(under: path)
        if leaves.isEmpty { leaves = [path] }
        return leaves.allSatisfy(readable)
    }

    /// spec §6 tile predicate: grey when offline/connecting and the tile's
    /// own leaf record is absent (mixed self-tiles judge their own record).
    /// `isOnline` is the connectivity the calling view observes itself —
    /// this store publishes nothing when only connectivity flips, so a
    /// grid cell judging by it alone stayed un-greyed after a drop. nil =
    /// this store's own `online`.
    func tileUnavailable(path: String, episodeLike: Bool, isOnline: Bool? = nil) -> Bool {
        let offlineNow = isOnline.map { !$0 } ?? offlineMode
        return offlineNow && episodeLike && !readable(path)
    }

    /// Folder entries for a browse level. Visibility is judged per full
    /// path via `isVisible` (fail-closed, ancestor matches filtered too) —
    /// same predicate every web renderer uses. While offline/connecting
    /// the spec §6 uniform rule applies: intermediate folders only when
    /// their subtree holds downloads, episodes only when this level does.
    func levelFolders(path: String) -> [(path: String, node: TreeNode)] {
        var entries = browse.folders(at: path)
        // spec §9 fail-open: offline with no visibility snapshot, the
        // fail-closed isVisible would hide even downloaded works — the
        // download filter below is already the stricter gate.
        if let vis = visibility, !vis.showAll,
           !vis.failOpen(isOnline: !offlineMode) {
            entries = entries.filter { vis.isVisible($0.path) }
        }
        guard offlineMode else { return entries }
        let levelHasDl = path.isEmpty ? hasAnyDownload() : subtreeHasDownload(path)
        return entries.filter {
            BrowseModel.hasOnlyImages($0.node) || isBroken($0.path)
                ? levelHasDl : subtreeHasDownload($0.path)
        }
    }

    /// The volumes a series screen's header counts and starts: the
    /// image-only folders directly under the level (spec 7.3).
    static func volumes(in folders: [(path: String, node: TreeNode)])
        -> [(path: String, node: TreeNode)] {
        folders.filter { BrowseModel.hasOnlyImages($0.node) }
    }

    func volumes(of path: String) -> [String] {
        Self.volumes(in: levelFolders(path: path)).map(\.path)
    }

    /// The volumes to read on through from `path`: what its level lists,
    /// also while the device lacks some of them. `isVisible`: another
    /// judgment than the level's, which goes by 全表示モード.
    func readingOrder(for path: String, isVisible: ((String) -> Bool)? = nil) -> ReadingOrder {
        ReadingOrder(for: path, in: browse.roots, isBroken: { isBroken($0) },
                     isVisible: isVisible ?? { self.isListed($0) })
    }

    /// Self/read tiles for a level (mixed children, or root loose images).
    /// Offline they follow the same node rule as their folder entry
    /// (subtree download); a `""` record can surface the root self tile
    /// even when the snapshot lost the loose images.
    func selfTiles(path: String) -> [(path: String, node: TreeNode)] {
        var tiles = browse.selfTiles(at: path)
        if let vis = visibility, !vis.showAll,
           !vis.failOpen(isOnline: !offlineMode) {
            tiles = tiles.filter { $0.path.isEmpty || vis.isVisible($0.path) }
        }
        guard offlineMode else { return tiles }
        let keep = ServerPathSet(levelFolders(path: path).map(\.path))
        tiles = tiles.filter { $0.path.isEmpty || keep.contains($0.path) }
        if path.isEmpty, readable(""),
           !tiles.contains(where: { $0.path.isEmpty }),
           let rec = offline?.records[""] {
            tiles.append(("", TreeNode(name: "", type: "folder",
                children: rec.names.map { TreeNode(name: $0, type: "image") })))
        }
        return tiles
    }

    /// All leaf folders under `path` (the path itself when it holds
    /// images). Kept per path with the browse surface — online and
    /// offline alike — since every tile asks on each render (review
    /// DC_kwDOU81-HM4BOHJA).
    func leafPaths(under path: String = "") -> [String] {
        let index = browse
        if let hit = browseCache?.leafPaths[path] { return hit }
        let out = index.leafPaths(under: path)
        browseCache?.leafPaths[path] = out
        return out
    }

    // MARK: - Hierarchy

    /// Composed path → composed parent path, built once per tree. A
    /// flattened node (`"Series/vol1"` as ONE name at the root) has the
    /// root as its parent, which a string split could never tell.
    private var parentIndexCache: ServerPathMap<String>?

    private var parentIndex: ServerPathMap<String> {
        if let parentIndexCache { return parentIndexCache }
        var index: ServerPathMap<String> = [:]
        func walk(_ nodes: [TreeNode], _ parent: String) {
            for n in nodes where n.isFolder {
                let full = BrowseModel.fullPath(parent, n.name)
                index[full] = parent
                walk(n.children ?? [], full)
            }
        }
        walk(tree, "")
        parentIndexCache = index
        return index
    }

    /// Parent folder of `path` ("" = the root). Paths the tree does not
    /// know (offline-synthesized records) fall back to the last "/".
    func parentPath(of path: String) -> String {
        if let p = parentIndex[path] { return p }
        return ServerPath.parent(of: path)
    }

    /// The folders above `path`, root first, as far as the tree knows.
    func ancestors(of path: String) -> [String] {
        var chain: [String] = []
        var cur = parentPath(of: path)
        while !cur.isEmpty {
            chain.insert(cur, at: 0)
            cur = parentPath(of: cur)
        }
        return chain
    }

    /// The levels down to the one with the tile that opens `book`, root
    /// first; none for a book at the top. The pages of a mixed folder are
    /// opened by a tile inside of it. Folders that are gone are left out.
    func levels(holding book: String) -> [String] {
        var levels = ancestors(of: book).filter { node(at: $0) != nil }
        if let folder = node(at: book), BrowseModel.isMixed(folder) { levels.append(book) }
        return levels
    }

    /// The work a leaf belongs to: its series folder, or the leaf itself
    /// when it sits at the root. Groups downloads per work and keeps the
    /// continue shelf to one card per series.
    func workKey(for leaf: String) -> String {
        let parent = parentPath(of: leaf)
        return parent.isEmpty ? leaf : parent
    }

    // MARK: - Local folder-name search (spec 7.4)

    /// Folders whose own name contains `query`, as written or as read
    /// (`TitleIndex`), in tree (preorder) order, at most `limit`. Applies
    /// the same gates as the browse grid: hidden roots stay hidden (unless
    /// showAll / fail-open), and while offline only branches holding a
    /// download survive — so it works without a network and never offers a
    /// work that cannot be read. The search's artist/tag chips are judged
    /// here too (`BrowseModel.matchesFacets`),
    /// before a match counts toward `limit`: filtering the first 100
    /// afterwards dropped a matching folder that came later, or emptied
    /// the section.
    ///
    /// A short query is part of a great many readings (every 第N巻 has a
    /// だい in it), so names found by their reading only fill what those
    /// found as written leave of `limit`.
    func folderMatches(_ query: String, limit: Int = 100,
                       artists: Set<String> = [], tags: Set<String> = []) -> [FolderMatch] {
        let needle = TitleIndex.Query(query)
        guard !needle.isEmpty, limit > 0 else { return [] }
        let vis = visibility.flatMap { v in
            (!v.showAll && !v.failOpen(isOnline: !offlineMode)) ? v : nil
        }
        // Every ancestor of a usable record, once — the per-node subtree
        // test becomes a set lookup instead of a scan of all records.
        var downloaded: ServerPathSet?
        if offlineMode {
            var set: ServerPathSet = []
            for (key, rec) in offline?.records ?? [:] where rec.cachedCount > 0 {
                set.insert(key)
                for ancestor in ServerPath.ancestors(of: key) { set.insert(ancestor) }
            }
            downloaded = set
        }
        let roots = browse.roots, titles = titles.index
        var written: [(at: Int, match: FolderMatch)] = [], read = written
        func walk(_ nodes: [TreeNode], _ parent: String, _ chain: [String]) {
            for n in nodes where n.isFolder {
                guard written.count < limit else { return }
                let full = BrowseModel.fullPath(parent, n.name)
                if let vis, !vis.isVisible(full) { continue }
                if let downloaded, !downloaded.contains(full) { continue }
                if let how = titles.match(n.name, needle),
                   BrowseModel.matchesFacets(n.subtreeFacets, artists: artists, tags: tags) {
                    let found = (at: written.count + read.count,
                                 match: FolderMatch(path: full, node: n, chain: chain))
                    if how == .written {
                        written.append(found)
                    } else if read.count < limit {
                        read.append(found)
                    }
                }
                walk(n.children ?? [], full, chain + [full])
            }
        }
        walk(roots, "", [])
        return (written + read.prefix(limit - written.count))
            .sorted { $0.at < $1.at }.map(\.match)
    }

    // MARK: - Downloads (spec 7.5)

    /// Offline records grouped per work (see `workKey`), plus a row for
    /// every download still in flight whose first leaf has not landed yet
    /// (records are written per finished leaf). Newest download first.
    ///
    /// Hidden works stay hidden here too: in normal mode a leaf (or an
    /// in-flight path) the visibility gate rejects is left out before
    /// grouping — the same gate as the browse levels, the shelf and the
    /// folder-name search. The Downloads tab listed them with cover and
    /// title, a row that then did nothing when tapped (`openWork` refuses
    /// a hidden path). showAll lists them, and deletes them, as before.
    func downloadGroups() -> [DownloadGroup] {
        downloadGroups(filtered: true)
    }

    private func downloadGroups(filtered: Bool) -> [DownloadGroup] {
        guard let offline else { return [] }
        var records = offline.records
        var inFlight = offline.downloading
        let gate = filtered ? visibilityGate : nil
        if let gate {
            var visible: ServerPathMap<OfflineStore.LeafRecord> = [:]
            for (leaf, rec) in records where gate.isVisible(leaf) { visible[leaf] = rec }
            records = visible
            inFlight = ServerPathSet(inFlight.filter { gate.isVisible($0) })
        }
        return DownloadGroup.build(
            records: records,
            inFlight: inFlight,
            workKey: workKey(for:),
            inFlightKey: inFlightWorkKey(for:),
            // The volumes of this group only — a folder of extras below it
            // is a group of its own — and no hidden ones.
            leaves: { key in
                self.leafPaths(under: key).filter {
                    ServerPath.same(self.workKey(for: $0), key) && (gate?.isVisible($0) ?? true)
                }
            })
    }

    /// The count every screen shows for the downloads — the ⋯ menu,
    /// Settings and the Downloads tab heading: the works with saved pages,
    /// grouped and filtered as the Downloads tab lists them, and their
    /// bytes. They counted three ways (leaf records as 件, groups as 作品
    /// with in-flight rows included), so one download of a 3-volume series
    /// read 3 in one place and 1 in another.
    func downloadSummary() -> DownloadGroup.Summary {
        // Until the hidden roots are known (online, no snapshot yet) the
        // fail-closed gate hides everything, and the count read 0 works,
        // 0 bytes: count what is on the device instead (the Downloads tab
        // shows its 読込中… meanwhile).
        if let gate = visibilityGate, gate.blockedState != .none {
            return DownloadGroup.summary(downloadGroups(filtered: false))
        }
        return DownloadGroup.summary(downloadGroups())
    }

    /// The visibility store when it filters (normal mode, a judgment that
    /// can complete) — nil under showAll and spec §9 fail-open, where the
    /// browse levels show everything too.
    private var visibilityGate: VisibilityStore? {
        guard let vis = visibility, !vis.showAll,
              !vis.failOpen(isOnline: !offlineMode) else { return nil }
        return vis
    }

    /// Whether a list made earlier (search matches) may still show `path`:
    /// the gate the browse levels apply, judged now.
    func isListed(_ path: String) -> Bool {
        visibilityGate?.isVisible(path) ?? true
    }

    /// Whether the reader may offer `path`, a leaf another device was reading
    /// or the one to go back to: it is listed, still in the tree, and its
    /// pages can be had.
    func canOffer(_ path: String) -> Bool {
        // The pictures at the top of the library belong to no folder: no node
        // of the tree stands for them, only a tile, and nothing can hide them.
        let isOnShelf = path.isEmpty ? selfTiles(path: path).contains { $0.path.isEmpty }
            : isListed(path) && node(at: path) != nil
        return isOnShelf && !isBroken(path) && (!offlineMode || workReadable(path))
    }

    /// Downloads that write into `key`'s records: the path itself, an
    /// ancestor whose download spans it, one of its leaves, or one that
    /// lands its records under it. The Downloads tab offers 停止 for them
    /// instead of 削除; the delete itself is refused while one runs
    /// (`OfflineStore.delete`).
    func activeDownloads(touching key: String) -> [String] {
        guard let offline else { return [] }
        return offline.downloading.filter { path in
            Self.download(path, touches: key, landsIn: inFlightWorkKey(for: path))
        }.sorted()
    }

    /// Pure core of `activeDownloads(touching:)`.
    nonisolated static func download(_ path: String, touches key: String,
                                     landsIn workKey: String) -> Bool {
        ServerPath.same(path, key)
            || ServerPath.same(workKey, key)
            || ServerPath.isDescendant(key, of: path)
            || ServerPath.isDescendant(path, of: key)
    }

    /// The group a download started on `path` lands its records in: its
    /// first leaf's work key. A series (or an author holding several
    /// series) is not keyed by the tapped folder's parent — that would add
    /// a second, empty row and tie the download to an unrelated work.
    func inFlightWorkKey(for path: String) -> String {
        leafPaths(under: path).first.map(workKey(for:)) ?? workKey(for: path)
    }
}

/// One row of the Downloads tab: every downloaded leaf of one work.
struct DownloadGroup: Identifiable, Equatable {
    /// The work path (series folder or the leaf itself).
    var key: String
    /// Leaves with a record, natural order.
    var leaves: [String]
    var pageCount: Int
    var cachedCount: Int
    var bytes: Int64
    /// First leaf that has a cover image, and that image's name.
    var coverLeaf: String?
    var coverName: String?
    var addedAt: Int64
    /// Leaves whose every page is saved.
    var completeLeaves = 0
    /// Leaves of the work, as the tree lists them, with no saved page.
    var missingLeaves = 0
    /// Of `leaves` and `bytes`, what the app keeps by itself.
    var automaticLeaves = 0
    var automaticBytes: Int64 = 0
    /// By bytes: NFC and NFD spellings are two works.
    var id: String { ServerPath.key(key) }

    /// Every page of every volume is here — not only of the volumes that
    /// were asked for: a series with 2 of its 10 volumes read 完了.
    var isComplete: Bool {
        pageCount > 0 && cachedCount >= pageCount && missingLeaves == 0
    }

    /// The row's state while nothing downloads: 完了, how many volumes are
    /// here when some are not, else how much of the pages.
    var stateText: String {
        if isComplete { return "完了" }
        if missingLeaves > 0 { return "\(completeLeaves)/\(leaves.count + missingLeaves) 冊" }
        return "一部 \(Int((fraction * 100).rounded()))%"
    }

    /// Who had the volumes saved; nil while none has a page.
    var originText: String? {
        if leaves.isEmpty { return nil }
        if automaticLeaves == 0 { return "ダウンロード済み" }
        return automaticLeaves == leaves.count ? "自動保存" : "ダウンロード済み・自動保存"
    }

    struct Summary: Equatable {
        var works: Int
        var bytes: Int64
        /// Of `bytes`, what the app keeps by itself.
        var automaticBytes: Int64 = 0
        var downloadedBytes: Int64 { bytes - automaticBytes }
    }

    /// Works with saved pages and their bytes. A download still waiting
    /// for its first leaf has a row but nothing saved, so it is not
    /// counted yet.
    static func summary(_ groups: [DownloadGroup]) -> Summary {
        let saved = groups.filter { $0.cachedCount > 0 }
        return Summary(works: saved.count, bytes: saved.reduce(0) { $0 + $1.bytes },
                       automaticBytes: saved.reduce(0) { $0 + $1.automaticBytes })
    }
    var fraction: Double {
        pageCount > 0 ? min(1, Double(cachedCount) / Double(pageCount)) : 0
    }

    /// Pure grouping — kept static so the rule is testable without a
    /// store: one group per `workKey`, leaves in Finder order, newest
    /// first; in-flight paths with no record yet get an empty group.
    /// `leaves` lists a work's leaves in the tree.
    static func build(records: ServerPathMap<OfflineStore.LeafRecord>,
                      inFlight: ServerPathSet,
                      workKey: (String) -> String,
                      inFlightKey: ((String) -> String)? = nil,
                      leaves: ((String) -> [String])? = nil) -> [DownloadGroup] {
        var groups: ServerPathMap<DownloadGroup> = [:]
        for (leaf, rec) in records where rec.cachedCount > 0 {
            let key = workKey(leaf)
            var g = groups[key] ?? DownloadGroup(
                key: key, leaves: [], pageCount: 0, cachedCount: 0, bytes: 0,
                coverLeaf: nil, coverName: nil, addedAt: 0)
            g.leaves.append(leaf)
            g.pageCount += rec.pageCount
            g.cachedCount += rec.cachedCount
            g.bytes += rec.bytes
            g.addedAt = max(g.addedAt, rec.addedAt)
            if rec.cachedCount >= rec.pageCount { g.completeLeaves += 1 }
            if rec.isAutomatic {
                g.automaticLeaves += 1
                g.automaticBytes += rec.bytes
            }
            groups[key] = g
        }
        for key in groups.keys {
            if let leaves {
                let saved = ServerPathSet(groups[key]?.leaves ?? [])
                groups[key]?.missingLeaves = leaves(key).filter { !saved.contains($0) }.count
            }
            groups[key]?.leaves.sort { $0.localizedStandardCompare($1) == .orderedAscending }
            if let first = groups[key]?.leaves.first(where: { records[$0]?.thumb != nil }) {
                groups[key]?.coverLeaf = first
                groups[key]?.coverName = records[first]?.thumb
            }
        }
        for path in inFlight {
            let key = inFlightKey?(path) ?? workKey(path)
            if groups[key] == nil {
                groups[key] = DownloadGroup(
                    key: key, leaves: [], pageCount: 0, cachedCount: 0, bytes: 0,
                    coverLeaf: nil, coverName: nil, addedAt: .max)
            }
        }
        return groups.values.sorted {
            $0.addedAt != $1.addedAt
                ? $0.addedAt > $1.addedAt
                : $0.key.localizedStandardCompare($1.key) == .orderedAscending
        }
    }
}
