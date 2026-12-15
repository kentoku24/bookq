import BookqCore
import SwiftUI

/// Global search results — `renderSearchTiles/List/Cards` equivalent.
/// Results render through the same reusable collection surface as browse,
/// sharing covers, metadata, progress, offline, and visibility controls.
struct SearchResultsView: View {
    @ObservedObject var search: SearchModel
    @ObservedObject var library: LibraryStore
    var onOpen: (String) -> Void

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var progress: ReadingProgressStore
    @EnvironmentObject private var offline: OfflineStore
    @EnvironmentObject private var visibility: VisibilityStore
    @Environment(\.horizontalSizeClass) private var hSize
    @State private var saveError: String?
    @State private var partialOffline: SearchPartialOfflineSelection?

    var body: some View {
        // Raw results are filtered by the visibility predicate on every
        // render (late responses / mode switches stay consistent).
        let visible = search.results.filter { visibility.isVisible($0.folder_path) }
        BrowseCollectionView(
            items: visible.map { cellModel(for: $0) },
            layoutMode: model.config.layoutMode,
            minimumColumnWidth: hSize == .regular ? 150 : 110,
            countText: "\(visible.count) 件",
            emptyText: "一致する結果がありません",
            onOpen: { cell in open(cell.path) },
            onOffline: { cell in handleOfflineTap(cell) },
            onVisibility: { cell in handleVisibilityTap(cell) }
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
        .overlay(alignment: .bottomLeading) {
            OnlineStatusBadge()
                .padding(.leading, 12).padding(.bottom, 20)
        }
        .overlay(alignment: .bottom) {
            if let saveError {
                Text(saveError)
                    .font(.caption)
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, 20)
                    .onAppear {
                        Task {
                            try? await Task.sleep(nanoseconds: 2_000_000_000)
                            self.saveError = nil
                        }
                    }
            }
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

    // MARK: - Cell model

    private func cellModel(for result: ComicMetadata) -> BrowseCellModel {
        let path = result.folder_path
        let node = library.node(at: path) ?? placeholder(result)
        let leaves = library.leafPaths(under: path)
        let presentation = visibility.presentation(
            path, editable: visibility.isTopLevel(path))
        let partial = offline.partialProgress(leaves: leaves)
        return BrowseCellModel.make(
            path: path,
            node: node,
            kind: .searchResult,
            layout: model.config.layoutMode,
            api: model.api,
            progress: progress.progress(for: path, leaves: leaves),
            metadata: result,
            visibility: presentation,
            unavailable: false,
            showsOfflineButton: !leaves.isEmpty,
            offlineState: offline.buttonState(path, leaves: leaves),
            offlineProgress: offline.progressFraction(for: path) ?? partial.pct,
            offlineCached: partial.cached,
            offlineTotal: partial.total)
    }

    /// Result folder not present in the tree (index built vs. tree drift) —
    /// render a name-only placeholder tile.
    private func placeholder(_ result: ComicMetadata) -> TreeNode {
        TreeNode(name: result.folder_name, type: "folder")
    }

    // MARK: - Actions

    private func open(_ path: String) {
        search.clear()          // web clears the input on result-tap
        onOpen(path)
    }

    private func handleOfflineTap(_ cell: BrowseCellModel) {
        let leaves = library.leafPaths(under: cell.path)
        guard !leaves.isEmpty else { return }
        switch offline.buttonState(cell.path, leaves: leaves) {
        case .idle:
            offline.download(path: cell.path, leaves: leaves)
        case .downloading, .listing:
            offline.stop(path: cell.path)
        case .partial:
            partialOffline = SearchPartialOfflineSelection(path: cell.path, leaves: leaves)
        case .complete, .confirmDelete:
            offline.armConfirm(cell.path) {
                offline.delete(path: cell.path, leaves: leaves)
            }
        case .stopping, .deleting:
            break
        }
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
}

/// Parent-hosted partial-download selection for search cells.
private struct SearchPartialOfflineSelection: Hashable {
    var path: String
    var leaves: [String]
}
