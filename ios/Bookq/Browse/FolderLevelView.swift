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
    @EnvironmentObject private var progress: ReadingProgressStore
    @Environment(OfflineStore.self) private var offline
    @State private var query = ""
    @State private var saveError: String?
    @State private var partialPrompt: OfflinePartialPrompt?
    @State private var deleteRequest: OfflineDeleteRequest?
    @ObservedObject private var gpu = ShelfGPU.shared
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    private static let sideInset = BrowseGridCoordinator.sideInset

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

    /// The tile layout as shelves to walk along. The grid stays for whom
    /// it serves better: VoiceOver (one long list to swipe through),
    /// Reduce Motion, text sizes no shelf edge can carry — and for
    /// devices whose GPU refuses the shaders.
    private var shelfIsUsed: Bool {
        model.config.layoutMode == .tile && model.config.shelfEnabled
            && !voiceOver && !reduceMotion && !typeSize.isAccessibilitySize
            && gpu.state != .unavailable
    }

    @ViewBuilder
    private var levelScroll: some View {
        if !shelfIsUsed {
            grid
        } else if gpu.state == .ready {
            shelf
        } else {
            // Well under a second, once per launch.
            Theme.canvas.onAppear { gpu.prepare() }
        }
    }

    private var shelf: some View {
        let folders = BrowseModel.filter(library.levelFolders(path: path), query: query)
        let works = path.isEmpty || !query.isEmpty
            ? [] : folders.filter { library.shelfFacts($0.path, $0.node).form == .book }
        return ShelfLevel(
            path: path, folders: folders,
            selfTiles: query.isEmpty ? library.selfTiles(path: path) : [],
            works: works, heading: heading(hasWorks: !works.isEmpty), query: query,
            emptyText: emptyText, library: library,
            memoryLevel: path.isEmpty && searchExternal ? "" : nil,
            onFolderTap: { onFolderTap(path: $0, node: $1, stage: $2) },
            onSaveError: { saveError = $0 },
            onDelete: { deleteRequest = $0 })
            .offlineDeleteConfirmation($deleteRequest) { request in
                offline.delete(path: request.path, leaves: request.leaves)
            }
    }

    private var grid: some View {
        let folders = BrowseModel.filter(library.levelFolders(path: path), query: query)
        let selfTiles = query.isEmpty ? library.selfTiles(path: path) : []
        let items = folders.map {
            BrowseGridItem(kind: .folder, path: $0.path, node: $0.node, meta: $0.node.metadata)
        } + selfTiles.map {
            BrowseGridItem(kind: .selfTile, path: $0.path, node: $0.node)
        }
        // Works = image-only folders directly under this level (spec 7.3).
        let works = path.isEmpty || !query.isEmpty
            ? [] : folders.filter { BrowseModel.hasOnlyImages($0.node) }
        // The grid keeps its cells across updates (stable ids, diffable
        // snapshot) — see BrowseGrid for why there is no `.id(items)`.
        return BrowseGrid(
            header: levelHeader(itemCount: items.count, works: works),
            sections: [BrowseGridSection(id: "level", items: items)],
            layout: model.config.layoutMode,
            library: library,
            env: BrowseCellEnvironment(
                model: model, progress: progress, offline: offline,
                visibility: visibility, online: online, api: model.api,
                partialPrompt: OfflinePartialPromptAction(token: "level|\(path)") {
                    partialPrompt = $0
                },
                deletePrompt: OfflineDeletePromptAction(token: "level|\(path)") {
                    deleteRequest = $0
                }),
            onFolderTap: { onFolderTap(path: $0.path, node: $0.node) },
            onSaveError: { saveError = $0 },
            // Pull to refresh: tree + visibility again; a pull during a
            // running poll waits for it and fetches once more.
            onRefresh: { [library] in await library.reload() },
            // The root is replaced by the search results while a query is
            // live; its position comes back when search closes.
            scrollMemoryLevel: path.isEmpty && searchExternal ? "" : nil)
            .offlinePartialDialog($partialPrompt, store: offline)
            .offlineDeleteConfirmation($deleteRequest) { request in
                offline.delete(path: request.path, leaves: request.leaves)
            }
    }

    /// Everything above the tiles: 続きを読む (root), the series header,
    /// the level heading with its #folder-count ("N 件"), the empty state.
    /// One stack, so the 24 pt gaps only appear between parts that exist.
    private func levelHeader(itemCount: Int,
                             works: [(path: String, node: TreeNode)]) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            if path.isEmpty && query.isEmpty {
                ContinueShelf(library: library, sideInset: Self.sideInset)
            }
            if !works.isEmpty {
                SeriesHeader(path: path, works: works, library: library)
                    .padding(.horizontal, Self.sideInset)
            }
            VStack(alignment: .leading, spacing: 12) {
                SectionHeading(title: heading(hasWorks: !works.isEmpty),
                               trailing: "\(itemCount) 件")
                if itemCount == 0 { emptyState }
            }
            .padding(.horizontal, Self.sideInset)
        }
    }

    private func heading(hasWorks: Bool) -> String { Self.heading(path: path, hasWorks: hasWorks) }

    static func heading(path: String, hasWorks: Bool) -> String {
        if path.isEmpty { return "すべての作品" }
        return hasWorks ? "収録作品" : "フォルダ"
    }

    private var emptyText: String {
        let offlineEmpty = !online.isOnline && !library.hasAnyDownload()
        return offlineEmpty ? "ダウンロード済みの作品がありません"
            : (query.isEmpty ? "作品がありません" : "一致する作品がありません")
    }

    private var emptyState: some View {
        Text(emptyText)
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

    /// Drill-down taps keep the `guardPath` gate here — pending judgments
    /// queue behind a refresh, positive-hidden paths never open in normal
    /// mode, and spec §9 fail-open applies offline with no snapshot.
    /// Work taps go straight to `AppModel.openWork`, which runs the same
    /// gate (one guard per action, not two).
    ///
    /// `stage`: the shelf walks through the opened book into the next room
    /// and pushes the level at the end of it.
    private func onFolderTap(path: String, node: TreeNode, stage: ShelfStage? = nil) {
        guard BrowseModel.drillsDown(node) else {
            model.openWork(path, sourceID: "tile:\(path)", stage: stage)
            return
        }
        let push = { [model] in
            guard let stage else { return model.pushLevel(path) }
            stage.opening(nil) { model.pushLevel(path, still: true) }
        }
        let verdict: VisibilityStore.GuardResult =
            visibility.failOpen(isOnline: online.isOnline)
                ? .allow : visibility.guardPath(path)
        switch verdict {
        case .pending:
            Task {
                await visibility.refresh()
                guard visibility.guardPath(path) != .hidden else {
                    stage?.refused()
                    return
                }
                push()
            }
        case .hidden:
            stage?.refused()
        case .allow:
            push()
        }
    }
}
