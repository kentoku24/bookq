import BookqCore
import SwiftUI

/// Search surface — replaces the browse grid while a query is live.
/// Two sections: server metadata hits (`renderSearchTiles` equivalent,
/// with artist/tag badges) and フォルダ名で一致, the local folder-name
/// matches that also work offline (spec 7.4). Both render through the
/// same cells as the browse grid.
struct SearchResultsView: View {
    @ObservedObject var search: SearchModel
    @ObservedObject var library: LibraryStore

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var visibility: VisibilityStore
    @EnvironmentObject private var progress: ReadingProgressStore
    @Environment(OfflineStore.self) private var offline
    @EnvironmentObject private var online: OnlineStatusStore
    @State private var saveError: String?
    @State private var partialPrompt: OfflinePartialPrompt?
    @State private var deleteRequest: OfflineDeleteRequest?

    var body: some View {
        // `_visibleResults` — raw results filtered by the visibility
        // predicate on every render (late responses / mode switches stay
        // consistent). The local matches below are judged again as well.
        let server = search.results
            .filter { visibility.isVisible($0.folder_path) }
            .map { BrowseGridItem(kind: .folder, path: $0.folder_path,
                                  node: library.node(at: $0.folder_path) ?? placeholder($0),
                                  meta: $0, isBroken: library.isBroken($0.folder_path)) }
        let serverPaths = ServerPathSet(server.map(\.path))
        let local = Self.localItems(search.localMatches, besides: serverPaths,
                                    in: library)
        Group {
            if server.isEmpty && local.isEmpty {
                Group {
                    if search.searching {
                        ProgressView("検索中…")
                    } else if search.serverStatus == .failed {
                        // Not "nothing matches": the works index never answered.
                        VStack(spacing: 12) {
                            Text("作品の検索に失敗しました")
                                .font(.callout)
                                .foregroundStyle(Theme.secondaryText)
                            Button("再試行") { Task { await search.search() } }
                                .frame(minHeight: 44)
                                .accessibilityIdentifier("searchRetry")
                        }
                    } else {
                        VStack(spacing: 8) {
                            Text("一致する結果がありません")
                                .font(.callout)
                                .foregroundStyle(Theme.secondaryText)
                            if search.serverStatus == .skipped {
                                Text(SearchNotice.offlineText)
                                    .font(.caption)
                                    .foregroundStyle(Theme.secondaryText)
                            }
                        }
                    }
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .padding(.top, 56)
                .padding(.horizontal, 24)
            } else {
                BrowseGrid(
                    header: SearchNotice.when(search.serverStatus, search: search,
                                              keptWorks: !server.isEmpty),
                    sections: [
                        BrowseGridSection(id: "server", title: "作品",
                                          trailing: "\(server.count) 件", items: server),
                        BrowseGridSection(id: "local", title: "フォルダ名で一致",
                                          trailing: "\(local.count) 件",
                                          accessibilityID: "searchFolderMatches",
                                          items: local),
                    ].filter { !$0.items.isEmpty },
                    layout: model.config.layoutMode,
                    library: library,
                    env: BrowseCellEnvironment(
                        model: model, progress: progress, offline: offline,
                        visibility: visibility, online: online, api: model.api,
                        partialPrompt: OfflinePartialPromptAction(token: "search") {
                            partialPrompt = $0
                        },
                        deletePrompt: OfflineDeletePromptAction(token: "search") {
                            deleteRequest = $0
                        }),
                    onFolderTap: { open($0.path, node: $0.node, chain: $0.chain) },
                    onSaveError: { saveError = $0 })
                    .offlinePartialDialog($partialPrompt, store: offline)
                    .offlineDeleteConfirmation($deleteRequest) { request in
                        offline.delete(path: request.path, leaves: request.leaves)
                    }
            }
        }
        .background(Theme.canvas)
        .overlay(alignment: .bottomLeading) {
            OnlineStatusBadge()
                .padding(.leading, 12).padding(.bottom, 12)
        }
        .overlay(alignment: .bottom) {
            if let saveError {
                Text(saveError)
                    .font(.caption)
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, 20)
                    .task(id: saveError) {
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        guard !Task.isCancelled else { return }
                        self.saveError = nil
                    }
            }
        }
    }

    /// The folder-name section's items. A folder the index already
    /// returned is not listed twice (two cells with one `tile:` identifier
    /// would also be ambiguous). By bytes: the NFD sibling of a returned
    /// NFC folder still shows. The matches were found when the search ran:
    /// a folder hidden since then is left out here.
    static func localItems(_ matches: [FolderMatch], besides serverPaths: ServerPathSet,
                           in library: LibraryStore) -> [BrowseGridItem] {
        matches
            .filter { !serverPaths.contains($0.path) && library.isListed($0.path) }
            .map { BrowseGridItem(kind: .folder, path: $0.path, node: $0.node,
                                  meta: $0.node.metadata, chain: $0.chain,
                                  isBroken: library.isBroken($0.path)) }
    }

    /// The web clears the input on a result tap. A shelf hit then drills
    /// to its level (rebuilding the stack from `chain` so Back walks up
    /// the hierarchy); a work — or an index hit the tree does not know,
    /// whose pages only `/api/v1/images` can list — opens the reader.
    private func open(_ path: String, node: TreeNode, chain: [String]?) {
        search.clear()
        if library.node(at: path) != nil, BrowseModel.drillsDown(node) {
            model.showLevel(path, chain: chain ?? ancestorChain(of: path))
        } else {
            model.openWork(path, sourceID: "tile:\(path)")
        }
    }

    /// Ancestors of a server hit, root first, as far as the tree knows.
    private func ancestorChain(of path: String) -> [String] {
        var chain: [String] = []
        var cur = library.parentPath(of: path)
        while !cur.isEmpty {
            chain.insert(cur, at: 0)
            cur = library.parentPath(of: cur)
        }
        return chain
    }

    /// Result folder not present in the tree (index built vs. tree drift) —
    /// render a name-only placeholder tile.
    private func placeholder(_ r: ComicMetadata) -> TreeNode {
        TreeNode(name: r.folder_name, type: "folder")
    }
}

/// One line above the search results when the works half of the search
/// did not run: the folder-name matches below are then all there is.
private struct SearchNotice: View {
    static let offlineText = "オフライン: ダウンロード済みのフォルダ名だけを検索しています"
    /// Offline, with works the same query found before still listed: the
    /// works are from then, only the folder names are fresh.
    static let offlineKeptText = "オフライン: 作品は前回の検索の結果です"

    let status: SearchModel.ServerStatus
    let search: SearchModel
    var keptWorks = false

    /// The notice, or none when the works search answered (or is out).
    static func when(_ status: SearchModel.ServerStatus, search: SearchModel,
                     keptWorks: Bool) -> SearchNotice? {
        status == .failed || status == .skipped
            ? SearchNotice(status: status, search: search, keptWorks: keptWorks) : nil
    }

    var body: some View {
        switch status {
        case .failed:
            HStack(spacing: 12) {
                Text("作品の検索に失敗しました")
                Spacer(minLength: 0)
                Button("再試行") { Task { await search.search() } }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("searchRetry")
            }
            .font(.caption)
            .foregroundStyle(Theme.secondaryText)
            .padding(.horizontal, BrowseGridCoordinator.sideInset)
        case .skipped:
            Text(keptWorks ? Self.offlineKeptText : Self.offlineText)
                .font(.caption)
                .foregroundStyle(Theme.secondaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, BrowseGridCoordinator.sideInset)
        case .idle, .ok:
            EmptyView()
        }
    }
}
