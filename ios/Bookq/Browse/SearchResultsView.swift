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
    @Environment(\.horizontalSizeClass) private var hSize
    @State private var saveError: String?

    private static let gridSpacing: CGFloat = 12
    private static let sideInset: CGFloat = 16

    /// A hit on the metadata index rendered as a tile.
    private struct ServerHit: Identifiable {
        let meta: ComicMetadata
        let node: TreeNode
        var id: String { meta.folder_path }
    }

    var body: some View {
        // `_visibleResults` — raw results filtered by the visibility
        // predicate on every render (late responses / mode switches stay
        // consistent). Local matches are already gated by the store.
        let server = search.results
            .filter { visibility.isVisible($0.folder_path) }
            .map { ServerHit(meta: $0, node: library.node(at: $0.folder_path) ?? placeholder($0)) }
        let serverPaths = Set(server.map(\.id))
        // A folder the index already returned is not listed twice (two
        // cells with one `tile:` identifier would also be ambiguous).
        let local = search.localMatches.filter { !serverPaths.contains($0.path) }
        let tileMode = model.config.layoutMode == .tile
        GeometryReader { geo in
            let m = GridMetrics(width: max(geo.size.width - Self.sideInset * 2, 1),
                                tile: tileMode,
                                minimum: hSize == .regular ? 160 : 104,
                                spacing: Self.gridSpacing)
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if !server.isEmpty {
                        section(title: "作品", count: server.count) {
                            TileGrid(items: server, columns: m.columns,
                                     cellWidth: m.cellWidth,
                                     spacing: Self.gridSpacing) { hit in
                                BrowseTileCell(path: hit.id, node: hit.node, meta: hit.meta,
                                               width: m.cellWidth, library: library,
                                               onTap: { open(hit.id, node: hit.node, chain: nil) },
                                               onSaveError: { saveError = $0 })
                            }
                            .id(server.map(\.id))
                        }
                    }
                    if !local.isEmpty {
                        section(title: "フォルダ名で一致", count: local.count) {
                            TileGrid(items: local, columns: m.columns,
                                     cellWidth: m.cellWidth,
                                     spacing: Self.gridSpacing) { match in
                                BrowseTileCell(path: match.path, node: match.node,
                                               meta: match.node.metadata,
                                               width: m.cellWidth, library: library,
                                               onTap: { open(match.path, node: match.node,
                                                             chain: match.chain) },
                                               onSaveError: { saveError = $0 })
                            }
                            .id(local.map(\.id))
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("searchFolderMatches")
                    }
                    if server.isEmpty && local.isEmpty {
                        Group {
                            if search.searching {
                                ProgressView("検索中…")
                            } else {
                                Text("一致する結果がありません")
                                    .font(.callout)
                                    .foregroundStyle(Theme.secondaryText)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 48)
                    }
                }
                .padding(.horizontal, Self.sideInset)
                .padding(.top, 8)
                .padding(.bottom, 64)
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

    private func section<Content: View>(title: String, count: Int,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeading(title: title, trailing: "\(count) 件")
            content()
        }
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
