import BookqCore
import SwiftUI

/// One browse level. The root reads 続きを読む (continue shelf) →
/// すべての作品 → grid; a drilled level whose direct children include
/// works opens with the series header. Tile order mirrors `render.js`
/// (folders, then the mixed folders' "read self" tiles).
struct FolderLevelView: View {
    let path: String
    @ObservedObject var library: LibraryStore
    /// Root level passes true — the global search field lives on the
    /// library's NavigationStack; deeper levels keep their own
    /// current-level filter field.
    var searchExternal: Bool = false

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var online: OnlineStatusStore
    @EnvironmentObject private var visibility: VisibilityStore
    @Environment(\.horizontalSizeClass) private var hSize
    @State private var query = ""
    @State private var saveError: String?

    private static let gridSpacing: CGFloat = 12
    private static let sideInset: CGFloat = 16

    var body: some View {
        if searchExternal {
            content
        } else {
            content.searchable(text: $query, prompt: "この階層を検索")
        }
    }

    private var content: some View {
        // `blockedGridHtml` — never paint an unfiltered list while the
        // visibility judgment is unknown (loading/error without snapshot).
        // spec §9 fail-open: while offline/connecting the visibility
        // service may be unreachable — the download filter (levelFolders)
        // is already the stricter gate, so open the grid instead of
        // hanging on a judgment that cannot complete.
        Group {
            switch online.isOnline ? visibility.blockedState : .none {
            case .loading:
                ProgressView("読込中…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .error:
                VStack(spacing: 10) {
                    Text("取得失敗").foregroundStyle(.red).font(.callout)
                    Button("再試行") { visibility.retry() }
                        .frame(minHeight: 44)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .none:
                levelScroll
                    .overlay(alignment: .bottom) { statusRow }
            }
        }
        .background(Theme.canvas)
        .overlay(alignment: .bottomLeading) {
            // #offline-status — persistent connectivity pill on every
            // browse level including loading/error (web sidebar-header
            // parity — it never leaves the header).
            OnlineStatusBadge()
                .padding(.leading, 12).padding(.bottom, 12)
        }
    }

    private var levelScroll: some View {
        let folders = BrowseModel.filter(library.levelFolders(path: path), query: query)
        let selfTiles = query.isEmpty ? library.selfTiles(path: path) : []
        let items = folders.map { BrowseTile.folder(path: $0.path, node: $0.node) }
            + selfTiles.map { BrowseTile.selfTile(path: $0.path, node: $0.node) }
        // Works = image-only folders directly under this level (spec 7.3).
        let works = path.isEmpty || !query.isEmpty
            ? [] : folders.filter { BrowseModel.hasOnlyImages($0.node) }
        let tileMode = model.config.layoutMode == .tile
        return GeometryReader { geo in
            let inner = max(geo.size.width - Self.sideInset * 2, 1)
            let m = GridMetrics(width: inner, tile: tileMode,
                                minimum: hSize == .regular ? 160 : 104,
                                spacing: Self.gridSpacing)
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if path.isEmpty && query.isEmpty {
                        ContinueShelf(library: library, sideInset: Self.sideInset)
                    }
                    if !works.isEmpty {
                        SeriesHeader(path: path, works: works, library: library)
                    }
                    VStack(alignment: .leading, spacing: 12) {
                        // #folder-count equivalent ("N 件")
                        SectionHeading(title: heading(hasWorks: !works.isEmpty),
                                       trailing: "\(items.count) 件")
                        TileGrid(items: items, columns: m.columns,
                                 cellWidth: m.cellWidth,
                                 spacing: Self.gridSpacing) { entry in
                            cell(entry, width: m.cellWidth)
                        }
                        // Recreate on membership/order changes — stale
                        // row frames otherwise keep the old hit regions.
                        .id(items.map(\.id))
                        if items.isEmpty { emptyState }
                    }
                }
                .padding(.horizontal, Self.sideInset)
                .padding(.top, 8)
                // Room for the connectivity pill so it never sits on top
                // of the last row's tap targets.
                .padding(.bottom, 64)
            }
        }
    }

    private func heading(hasWorks: Bool) -> String {
        if path.isEmpty { return "すべての作品" }
        return hasWorks ? "収録作品" : "フォルダ"
    }

    @ViewBuilder
    private var emptyState: some View {
        let offlineEmpty = !online.isOnline && !library.hasAnyDownload()
        Text(offlineEmpty ? "ダウンロード済みの作品がありません"
                          : (query.isEmpty ? "作品がありません" : "一致する作品がありません"))
            .font(.callout)
            .foregroundStyle(Theme.secondaryText)
            .frame(maxWidth: .infinity)
            .padding(.top, 32)
    }

    /// `visibility-status` row — showAll mode's save/readonly/error line.
    /// Normal mode shows nothing (web `body.fv-showall` gate): the cached
    /// snapshot is read-only until the first GET lands, which otherwise
    /// flashed 「オフライン（変更不可）」 on every launch.
    @ViewBuilder
    private var statusRow: some View {
        if visibility.showAll, let t = visibility.statusText {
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
                .task(id: saveError) {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    guard !Task.isCancelled else { return }
                    self.saveError = nil
                }
        }
    }

    @ViewBuilder
    private func cell(_ entry: BrowseTile, width: CGFloat) -> some View {
        switch entry {
        case .folder(let path, let node):
            BrowseTileCell(path: path, node: node, meta: node.metadata,
                           width: width, library: library,
                           onTap: { onFolderTap(path: path, node: node) },
                           onSaveError: { saveError = $0 })
        case .selfTile(let path, let node):
            SelfTileCell(path: path, node: node, width: width, library: library)
        }
    }

    /// Drill-down taps keep the `guardPath` gate here — pending judgments
    /// queue behind a refresh, positive-hidden paths never open in normal
    /// mode, and spec §9 fail-open applies offline with no snapshot.
    /// Work taps go straight to `AppModel.openWork`, which runs the same
    /// gate (one guard per action, not two).
    private func onFolderTap(path: String, node: TreeNode) {
        guard BrowseModel.drillsDown(node) else {
            model.openWork(path, sourceID: "tile:\(path)")
            return
        }
        let verdict: VisibilityStore.GuardResult =
            visibility.failOpen(isOnline: online.isOnline)
                ? .allow : visibility.guardPath(path)
        switch verdict {
        case .pending:
            Task {
                await visibility.refresh()
                guard visibility.guardPath(path) != .hidden else { return }
                model.pushLevel(path)
            }
        case .hidden:
            return
        case .allow:
            model.pushLevel(path)
        }
    }
}

/// Grid cell identity — a mixed folder shows BOTH a folder tile and a
/// "read self" tile at the same path, so the two kinds are namespaced.
enum BrowseTile: Identifiable {
    case folder(path: String, node: TreeNode)
    case selfTile(path: String, node: TreeNode)

    var id: String {
        switch self {
        case .folder(let p, _): return "folder|\(p)"
        case .selfTile(let p, _): return "self|\(p)"
        }
    }
}
