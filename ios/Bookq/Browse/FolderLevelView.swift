import BookqCore
import SwiftUI

/// One browse level backed by the native `UICollectionView` grid.
/// Folder / self-tile ordering mirrors `render.js` (folders first, then
/// mixed "read this folder" tiles). All visibility / offline / download
/// state is resolved into `BrowseItem` values once per level update.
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
    @State private var query = ""
    @State private var saveError: String?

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
        let folders = BrowseModel.filter(library.levelFolders(path: path),
                                         query: query)
        let selfTiles = query.isEmpty ? library.selfTiles(path: path) : []
        let items = folders.map { entry in
            BrowseItemBuilder.folderItem(
                path: entry.path, node: entry.node, library: library,
                progress: progress, visibility: visibility,
                online: online, api: model.api)
        } + selfTiles.map { entry in
            BrowseItemBuilder.selfTileItem(
                path: entry.path, node: entry.node, library: library,
                progress: progress, visibility: visibility,
                online: online, api: model.api)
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
                grid(items: items)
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
        .onChange(of: saveError) { _, value in
            guard value != nil else { return }
            Task {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                saveError = nil
            }
        }
    }

    private func grid(items: [BrowseItem]) -> some View {
        VStack(spacing: 0) {
            // #folder-count equivalent
            Text("\(items.count) 件")
                .font(.caption2).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.horizontal, 12).padding(.top, 4)
            BrowseCollectionView(
                items: items,
                layoutMode: model.config.layoutMode,
                scrollKey: BrowsePathKey.stableID(prefix: "level", path: path),
                offline: offline,
                visibility: visibility,
                onFolderTap: onFolderTap,
                onSelfTap: onOpen,
                onVisibilityError: { saveError = $0 },
                onRefresh: {
                    await library.load(force: true)
                    await visibility.refresh()
                })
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
        }
    }

    /// `guardPath` gate — pending judgments queue behind a refresh rather
    /// than opening a path whose visibility is unknown; positive-hidden
    /// paths never open in normal mode. spec §9 fail-open: offline with
    /// no snapshot the refresh can't complete — open and let the
    /// download filter (levelFolders) be the gate.
    private func onFolderTap(_ path: String) {
        guard let node = library.node(at: path) else { return }
        let verdict: VisibilityStore.GuardResult =
            visibility.failOpen(isOnline: online.isOnline)
                ? .allow : visibility.guardPath(path)
        switch verdict {
        case .pending:
            Task {
                await visibility.refresh()
                guard visibility.guardPath(path) != .hidden else { return }
                openFolder(path, node)
            }
        case .hidden:
            return
        case .allow:
            openFolder(path, node)
        }
    }

    private func openFolder(_ path: String, _ node: TreeNode) {
        if BrowseModel.drillsDown(node) {
            model.pushLevel(path)
        } else {
            onOpen(path)
        }
    }
}
