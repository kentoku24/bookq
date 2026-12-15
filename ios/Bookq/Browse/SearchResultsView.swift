import BookqCore
import SwiftUI

/// Global search results rendered through the same native collection
/// grid as browse levels (covers, metadata badges, progress, offline and
/// visibility controls all shared with `BrowseCell`).
struct SearchResultsView: View {
    @ObservedObject var search: SearchModel
    @ObservedObject var library: LibraryStore
    var onOpen: (String) -> Void

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var progress: ReadingProgressStore
    @EnvironmentObject private var offline: OfflineStore
    @EnvironmentObject private var visibility: VisibilityStore
    @EnvironmentObject private var online: OnlineStatusStore
    @State private var saveError: String?

    var body: some View {
        // `_visibleResults` — raw results filtered by the visibility
        // predicate on every render (late responses / mode switches stay
        // consistent).
        let visible = search.results.filter { visibility.isVisible($0.folder_path) }
        let items = visible.map { result -> BrowseItem in
            let path = result.folder_path
            let node = library.node(at: path) ?? placeholder(result)
            return BrowseItemBuilder.folderItem(
                path: path, node: node, library: library,
                progress: progress, visibility: visibility,
                online: online, api: model.api, metadataOverride: result)
        }
        return VStack(spacing: 0) {
            Text("\(visible.count) 件")
                .font(.caption2).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.horizontal, 12).padding(.top, 4)
            if visible.isEmpty {
                Text("一致する結果がありません")
                    .font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity).padding(.top, 40)
                Spacer()
            } else {
                BrowseCollectionView(
                    items: items,
                    layoutMode: model.config.layoutMode,
                    scrollKey: searchScrollKey,
                    offline: offline,
                    visibility: visibility,
                    onFolderTap: open,
                    onSelfTap: open,
                    onVisibilityError: { saveError = $0 },
                    onRefresh: nil)
            }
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

    private var searchScrollKey: String {
        "search|\(search.query)|\(search.artists.sorted().joined(separator: ","))|\(search.tags.sorted().joined(separator: ","))"
    }

    private func open(_ path: String) {
        search.clear()          // web clears the input on result-tap
        onOpen(path)
    }

    /// Result folder not present in the tree (index built vs. tree drift) —
    /// render a name-only placeholder tile.
    private func placeholder(_ r: ComicMetadata) -> TreeNode {
        TreeNode(name: r.folder_name, type: "folder")
    }
}
