import BookqCore
import SwiftUI

/// Cache key for the per-level cell models. Revisions are cheap integers
/// bumped by the owning stores; unrelated SwiftUI updates (scroll, pair/toast
/// state) keep the same key and reuse the built models instead of rebuilding
/// every cell.
struct BrowseLevelCacheKey: Equatable {
    var path: String
    var query: String
    var layoutRaw: String
    var apiBaseURL: URL?
    var libraryRevision: Int
    var progressRevision: Int
    var offlineRevision: Int
    var visibilityHidden: Set<String>
    var visibilityShowAll: Bool
    var visibilityTopLevelRevision: Int
}

@MainActor
final class BrowseLevelCache: ObservableObject {
    private var cachedKey: BrowseLevelCacheKey?
    private var cachedItems: [BrowseCellModel] = []
    private(set) var buildCount = 0

    func items(for key: BrowseLevelCacheKey,
               build: () -> [BrowseCellModel]) -> [BrowseCellModel] {
        if key == cachedKey { return cachedItems }
        let built = build()
        cachedKey = key
        cachedItems = built
        buildCount += 1
        return built
    }
}

/// One browse level: reusable collection cells for folder tiles + "read
/// self" tiles for mixed children. Mirrors `render.js` tile ordering
/// (folders, then images) while UIKit owns reuse, diffing, and prefetch.
struct FolderLevelView: View {
    let path: String
    @ObservedObject var library: LibraryStore
    var onOpen: (String) -> Void
    /// Root level passes true — the global metadata search field lives in
    /// LibraryView (`.searchable` applied there); deeper levels keep their
    /// own current-level filter field.
    var searchExternal: Bool = false

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var progress: ReadingProgressStore
    @EnvironmentObject private var offline: OfflineStore
    @EnvironmentObject private var online: OnlineStatusStore
    @EnvironmentObject private var visibility: VisibilityStore
    @Environment(\.horizontalSizeClass) private var hSize
    @State private var query = ""
    @State private var saveError: String?
    @State private var partialOffline: BrowsePartialOfflineSelection?
    @StateObject private var levelCache = BrowseLevelCache()

    var body: some View {
        if searchExternal {
            content(library: library)
        } else {
            content(library: library)
                .searchable(text: $query, prompt: "この階層を検索")
        }
    }

    @ViewBuilder
    private func content(library: LibraryStore) -> some View {
        let folders = PerfMonitor.measureSync(
            "browse.levelQuery",
            meta: ["path": path, "query": query.isEmpty ? "0" : "1"]
        ) {
            BrowseModel.filter(library.levelFolders(path: path), query: query)
        }
        let selfTiles = PerfMonitor.measureSync(
            "browse.selfTiles", meta: ["path": path]
        ) {
            query.isEmpty ? library.selfTiles(path: path) : []
        }

        // `blockedGridHtml` — never paint an unfiltered list while the
        // visibility judgment is unknown (loading/error without snapshot).
        // spec §9 fail-open: while offline/connecting the visibility
        // service may be unreachable — the download filter (levelFolders)
        // is already the stricter gate, so open the grid instead of
        // hanging on a judgment that cannot complete.
        Group {
            switch online.isOnline ? visibility.blockedState : .none {
            case .loading:
                VStack { Spacer(); ProgressView("読込中…"); Spacer() }
            case .error:
                VStack(spacing: 10) {
                    Spacer()
                    Text("取得失敗").foregroundStyle(.red).font(.caption)
                    Button("再試行") { visibility.retry() }
                    Spacer()
                }
            case .none:
                grid(folders: folders, selfTiles: selfTiles)
                    .overlay(alignment: .bottom) { statusRow }
            }
        }
        .overlay(alignment: .bottomLeading) {
            // #offline-status — persistent connectivity pill on every
            // browse level including loading/error (web sidebar-header
            // parity — it never leaves the header).
            OnlineStatusBadge()
                .padding(.leading, 12).padding(.bottom, 14)
        }
        .onAppear {
            PerfMonitor.shared.endDeferred(
                key: "drilldown|\(path)",
                meta: ["outcome": "firstAppear"])
        }
    }

    /// `visibility-status` row — showAll mode's save/readonly/error line.
    @ViewBuilder
    private var statusRow: some View {
        if let t = visibility.statusText {
            HStack(spacing: 8) {
                Text(t).font(.caption)
                if visibility.status == .error {
                    Button("再試行") { visibility.retry() }
                        .font(.caption)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
            .padding(.bottom, 14)
        } else if let saveError {
            Text(saveError).font(.caption)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.bottom, 14)
                .onAppear {
                    Task {
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        self.saveError = nil
                    }
                }
        }
    }

    private func grid(folders: [(path: String, node: TreeNode)],
                      selfTiles: [(path: String, node: TreeNode)]) -> some View {
        let key = BrowseLevelCacheKey(
            path: path,
            query: query,
            layoutRaw: model.config.layoutMode.rawValue,
            apiBaseURL: model.api?.baseURL,
            libraryRevision: library.contentRevision,
            progressRevision: progress.revision,
            offlineRevision: offline.viewRevision,
            visibilityHidden: visibility.hiddenRoots,
            visibilityShowAll: visibility.showAll,
            visibilityTopLevelRevision: visibility.topLevelRevision)
        let items = levelCache.items(for: key) {
            folders.map { folderModel(path: $0.path, node: $0.node) }
                + selfTiles.map { selfTileModel(path: $0.path, node: $0.node) }
        }
        return BrowseCollectionView(
            items: items,
            layoutMode: model.config.layoutMode,
            minimumColumnWidth: hSize == .regular ? 150 : 110,
            countText: "\(items.count) 件",
            emptyText: nil,
            onOpen: { cell in handleOpen(cell) },
            onOffline: { cell in handleOfflineTap(cell) },
            onVisibility: { cell in handleVisibilityTap(cell) },
            onFirstContent: path.isEmpty ? {
                PerfMonitor.shared.endDeferred(
                    key: "initialGrid",
                    meta: ["outcome": "firstNonEmptyGrid"])
            } : nil
        )
        .confirmationDialog(
            partialDialogTitle,
            isPresented: partialDialogPresented,
            titleVisibility: .visible
        ) {
            if let selection = partialOffline {
                Button("続きをダウンロード") {
                    offline.download(path: selection.path, leaves: selection.leaves)
                }
                Button("削除 (\(offline.partialProgress(leaves: selection.leaves).cached) ページ)",
                       role: .destructive) {
                    offline.delete(path: selection.path, leaves: selection.leaves)
                }
            }
            Button("キャンセル", role: .cancel) {}
        }
    }

    private var partialDialogPresented: Binding<Bool> {
        Binding(
            get: { partialOffline != nil },
            set: { presented in
                if !presented { partialOffline = nil }
            })
    }

    private var partialDialogTitle: String {
        guard let selection = partialOffline else { return "" }
        let progress = offline.partialProgress(leaves: selection.leaves)
        return "一部ダウンロード済み (\(progress.cached)/\(progress.total) ページ)"
    }

    // MARK: - Cell models

    private func folderModel(path: String, node: TreeNode) -> BrowseCellModel {
        let leaves = library.leafPaths(under: path)
        let presentation = visibility.presentation(
            path, editable: visibility.isTopLevel(path))
        let unavailable = library.tileUnavailable(
            path: path, episodeLike: BrowseModel.hasOnlyImages(node))
        let partial = offline.partialProgress(leaves: leaves)
        return BrowseCellModel.make(
            path: path,
            node: node,
            kind: .folder,
            layout: model.config.layoutMode,
            api: model.api,
            progress: progress.progress(for: path, leaves: leaves),
            metadata: node.metadata,
            visibility: presentation,
            unavailable: unavailable,
            showsOfflineButton: !leaves.isEmpty,
            offlineState: offline.buttonState(path, leaves: leaves),
            offlineProgress: offline.progressFraction(for: path) ?? partial.pct,
            offlineCached: partial.cached,
            offlineTotal: partial.total)
    }

    private func selfTileModel(path: String, node: TreeNode) -> BrowseCellModel {
        let leaves = [path]
        let partial = offline.partialProgress(leaves: leaves)
        return BrowseCellModel.make(
            path: path,
            node: node,
            kind: .selfTile,
            layout: model.config.layoutMode,
            api: model.api,
            progress: 0,
            metadata: node.metadata,
            visibility: nil,
            unavailable: library.tileUnavailable(path: path, episodeLike: true),
            showsOfflineButton: true,
            offlineState: offline.buttonState(path, leaves: leaves),
            offlineProgress: offline.progressFraction(for: path) ?? partial.pct,
            offlineCached: partial.cached,
            offlineTotal: partial.total)
    }

    // MARK: - Cell actions

    private func handleOpen(_ cell: BrowseCellModel) {
        switch cell.kind {
        case .folder:
            guard let node = library.node(at: cell.path) else { return }
            onFolderTap((path: cell.path, node: node))
        case .selfTile, .searchResult:
            onOpen(cell.path)
        }
    }

    private func handleOfflineTap(_ cell: BrowseCellModel) {
        let leaves = offlineLeaves(for: cell)
        guard !leaves.isEmpty else { return }
        switch offline.buttonState(cell.path, leaves: leaves) {
        case .idle:
            offline.download(path: cell.path, leaves: leaves)
        case .downloading, .listing:
            offline.stop(path: cell.path)
        case .partial:
            partialOffline = BrowsePartialOfflineSelection(path: cell.path, leaves: leaves)
        case .complete, .confirmDelete:
            offline.armConfirm(cell.path) {
                offline.delete(path: cell.path, leaves: leaves)
            }
        case .stopping, .deleting:
            break
        }
    }

    private func offlineLeaves(for cell: BrowseCellModel) -> [String] {
        cell.kind == .selfTile ? [cell.path] : library.leafPaths(under: cell.path)
    }

    private func handleVisibilityTap(_ cell: BrowseCellModel) {
        Task {
            do {
                let match = visibility.hiddenMatch(cell.path)
                let target = (match?.kind == .self_) ? match!.key : cell.path
                try await visibility.setHidden(target, hidden: !cell.visibilityHidden)
            } catch {
                saveError = "保存失敗"
            }
        }
    }

    /// `guardPath` gate — pending judgments queue behind a refresh rather
    /// than opening a path whose visibility is unknown; positive-hidden
    /// paths never open in normal mode. spec §9 fail-open: offline with
    /// no snapshot the refresh can't complete — open and let the
    /// download filter (levelFolders) be the gate.
    private func onFolderTap(_ entry: (path: String, node: TreeNode)) {
        let perfToken = PerfMonitor.shared.begin(
            "bookq.ux.browseDrilldown", key: entry.path, animation: true,
            meta: ["path": entry.path])
        let verdict: VisibilityStore.GuardResult =
            visibility.failOpen(isOnline: online.isOnline)
                ? .allow : visibility.guardPath(entry.path)
        switch verdict {
        case .pending:
            Task {
                await visibility.refresh()
                guard visibility.guardPath(entry.path) != .hidden else {
                    PerfMonitor.shared.cancel(perfToken, reason: "hiddenAfterRefresh")
                    return
                }
                open(entry, drilldownToken: perfToken)
            }
        case .hidden:
            PerfMonitor.shared.cancel(perfToken, reason: "hidden")
            return
        case .allow:
            open(entry, drilldownToken: perfToken)
        }
    }

    private func open(_ entry: (path: String, node: TreeNode), drilldownToken: String?) {
        if BrowseModel.drillsDown(entry.node) {
            PerfMonitor.shared.deferEnd(drilldownToken, key: "drilldown|\(entry.path)")
            model.pushLevel(entry.path)
        } else {
            PerfMonitor.shared.cancel(drilldownToken, reason: "readerInsteadOfDrilldown")
            onOpen(entry.path)
        }
    }
}

/// In-flight partial-download selection for the parent-hosted confirmation
/// dialog (the collection cell itself stays presentation-free).
private struct BrowsePartialOfflineSelection: Hashable {
    var path: String
    var leaves: [String]
}
