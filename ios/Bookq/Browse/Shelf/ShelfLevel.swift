import BookqCore
import Combine
import SwiftUI

/// One browse level as shelves to walk along. Shows the same items, in
/// the same order, with the same actions as `BrowseGrid`; what the tap on
/// a folder may do is still decided by the level view.
struct ShelfLevel: View {
    let path: String
    let folders: [(path: String, node: TreeNode)]
    let selfTiles: [(path: String, node: TreeNode)]
    /// Image-only folders directly under this level (spec 7.3).
    let works: [(path: String, node: TreeNode)]
    let heading: String
    let query: String
    /// Said over an empty bookcase.
    let emptyText: String
    @ObservedObject var library: LibraryStore
    var memoryLevel: String?
    let onFolderTap: (_ path: String, _ node: TreeNode, _ stage: ShelfStage) -> Void
    let onSaveError: @MainActor (String) -> Void
    let onDelete: @MainActor (OfflineDeleteRequest) -> Void

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var online: OnlineStatusStore
    @EnvironmentObject private var visibility: VisibilityStore
    @EnvironmentObject private var progress: ReadingProgressStore
    @Environment(OfflineStore.self) private var offline
    @State private var handle = ShelfHandle()

    static let maxResumes = 6
    /// Primary button and the walk bar under it.
    private static let buttonReserve: CGFloat = 64

    var body: some View {
        let (sections, columns) = shelves
        ShelfSurface(state: state(sections, columns: columns), handle: handle)
            .ignoresSafeArea()
            .overlay {
                if folders.isEmpty && selfTiles.isEmpty {
                    Text(emptyText)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.white.opacity(0.8))
                        .padding(.horizontal, 18).padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: Capsule())
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottom) {
                if !works.isEmpty {
                    SeriesPrimaryButton(path: path, works: works, library: library,
                                        stage: { handle.stage(for: $0) })
                        .frame(maxWidth: 420)
                        .padding(.horizontal, 28)
                        .padding(.bottom, 54)
                }
            }
    }

    // MARK: - What stands on the shelves

    private var shelves: (sections: [ShelfSection], columns: Int) {
        var out: [ShelfSection] = []
        if path.isEmpty && query.isEmpty {
            let resumes = resumeItems
            if !resumes.isEmpty {
                out.append(ShelfSection(id: "resume", title: "続きを読む", items: resumes))
            }
        }
        let contents = Self.contents(folders: folders, selfTiles: selfTiles, heading: heading,
                                     isRoot: path.isEmpty || !query.isEmpty, library: library,
                                     progress: progress)
        out.append(contents.section)
        guard !path.isEmpty else { return (out, ShelfMetrics.columns) }
        // The furniture stays as it is while a filter is being typed.
        let count = query.isEmpty ? contents.total
            : library.levelFolders(path: path).count + library.selfTiles(path: path).count
        return (out, ShelfMetrics.columns(for: count))
    }

    /// The sign and the items of one level — of this one, and of the room
    /// a small bookcase shows the start of (`limit`).
    static func contents(folders: [(path: String, node: TreeNode)],
                         selfTiles: [(path: String, node: TreeNode)], heading: String,
                         isRoot: Bool, limit: Int = .max, library: LibraryStore,
                         progress: ReadingProgressStore) -> ShelfInside {
        let works = isRoot ? [] : folders.filter { library.shelfFacts($0.path, $0.node).form == .book }
        let total = folders.count + selfTiles.count
        let detail: String
        if works.isEmpty {
            detail = "\(total) 件"
        } else {
            let read = works.filter { progress.entries[$0.path].map { $0.total > 0 && $0.isFinished } ?? false }
            detail = "読了 \(read.count) / \(works.count)"
        }
        var items = folders.prefix(limit).map { folderItem($0, library: library) }
        items += selfTiles.prefix(max(limit - items.count, 0)).map(selfItem)
        return ShelfInside(section: ShelfSection(id: "level", title: heading, detail: detail, items: items),
                           total: total)
    }

    /// What stands in the room behind a folder — by the same rules as when
    /// one is in it.
    static func inside(_ item: ShelfItem, library: LibraryStore,
                       progress: ReadingProgressStore) -> ShelfInside {
        let folders = library.levelFolders(path: item.path)
        return contents(folders: folders, selfTiles: library.selfTiles(path: item.path),
                        heading: FolderLevelView.heading(
                            path: item.path, hasWorks: folders.contains { library.shelfFacts($0.path, $0.node).form == .book }),
                        isRoot: false, limit: ShelfMiniature.capacity, library: library,
                        progress: progress)
    }

    private static func folderItem(_ entry: (path: String, node: TreeNode),
                                   library: LibraryStore) -> ShelfItem {
        let node = entry.node
        let name = BrowseModel.splitDisplayName(node.name)
        let thumb = node.thumb.flatMap { $0.isEmpty ? nil : $0 }
        let facts = library.shelfFacts(entry.path, node)
        guard facts.form != .book else {
            return ShelfItem(kind: .work, path: entry.path, title: name.leaf, detail: name.parent,
                             pages: facts.pages, coverName: thumb)
        }
        return ShelfItem(kind: facts.form == .volumes ? .series : .shelf, path: entry.path,
                         title: name.leaf, detail: facts.countLabel,
                         volumes: facts.form == .volumes ? facts.folders : 0,
                         pages: facts.pages, coverName: thumb)
    }

    private static func selfItem(_ entry: (path: String, node: TreeNode)) -> ShelfItem {
        let images = entry.node.children?.filter(\.isImage) ?? []
        return ShelfItem(kind: .selfTile, path: entry.path, title: "このフォルダを読む",
                         pages: images.count, coverName: Self.cover(entry.node))
    }

    private var resumeItems: [ShelfItem] {
        let gate = (!visibility.showAll && !visibility.failOpen(isOnline: online.isOnline))
            ? visibility : nil
        return ContinueShelf.select(
            progress.recentEntries,
            include: { library.node(at: $0) != nil && (gate?.isVisible($0) ?? true) },
            workKey: { isVolume($0) ? library.workKey(for: $0) : $0 }, limit: Self.maxResumes)
            .map { path, entry in
                let own = library.node(at: path).map { BrowseModel.splitDisplayName($0.name).leaf }
                // 作品名 · 第3巻 for a volume; a work in a group is known
                // by its own name, not the group's.
                let names = isVolume(path) ? WorkTitle.of(path, in: library)
                    : (title: own ?? WorkTitle.lastComponent(path), chapter: nil)
                let page = min(entry.page + 1, entry.total)
                return ShelfItem(
                    kind: .resume, path: path, title: names.title,
                    detail: [names.chapter, "p.\(page) / \(entry.total)"].compactMap { $0 }
                        .joined(separator: " · "),
                    pages: entry.total, coverName: library.node(at: path).flatMap(Self.cover),
                    spokenLabel: [names.title, names.chapter].compactMap { $0 }.joined(separator: " "),
                    spokenValue: "\(page) ページ目 / \(entry.total)")
            }
    }

    /// One of the numbered parts of a work. (A chain the server made into
    /// one name, "作品名/第1巻", is one too.)
    private func isVolume(_ path: String) -> Bool {
        let parent = library.parentPath(of: path)
        guard !parent.isEmpty, let node = library.node(at: parent) else {
            return library.node(at: path).map { BrowseModel.areVolumes([$0.name]) } ?? true
        }
        return library.shelfFacts(parent, node).holdsVolumes
    }

    private static func cover(_ node: TreeNode) -> String? {
        node.thumb.flatMap { $0.isEmpty ? nil : $0 } ?? node.children?.first(where: \.isImage)?.name
    }

    // MARK: - What the stores say

    private func state(_ sections: [ShelfSection], columns: Int) -> ShelfHostView.State {
        let model = model, library = library, online = online, visibility = visibility
        let progress = progress, offline = offline
        var nodes: ServerPathMap<TreeNode> = [:]
        for folder in folders { nodes[folder.path] = folder.node }
        return ShelfHostView.State(
            sections: sections,
            columns: columns,
            resetToken: query,
            bottomReserve: works.isEmpty ? 0 : Self.buttonReserve,
            memoryLevel: memoryLevel,
            scope: model.browseScope,
            model: model,
            look: { item in
                Self.look(item, episode: item.kind != .series && item.kind != .shelf,
                          library: library, online: online,
                          visibility: visibility, progress: progress, offline: offline)
            },
            coverURL: { item, width in
                guard let api = model.api, let name = item.coverName else { return nil }
                return api.thumbURL(folder: item.path, name: name, w: width)
            },
            inside: { item in
                Self.inside(item, library: library, progress: progress)
            },
            sheetURL: { folder, items, width in
                guard let api = model.api, !items.isEmpty else { return nil }
                return api.thumbSpriteURL(folder: folder.path, names: items.map { Self.name(of: $0, in: folder) },
                                          rows: [3, 3, 3], w: width)
            },
            open: { [nodes] item, stage in
                if item.isFolder, let node = nodes[item.path] {
                    onFolderTap(item.path, node, stage)
                } else {
                    model.openWork(item.path, stage: stage)
                }
            },
            menu: { [nodes] item in menu(item, node: nodes[item.path]) },
            onRefresh: { await library.reload() },
            changes: Publishers.MergeMany([
                progress.objectWillChange, visibility.objectWillChange,
                online.objectWillChange, library.objectWillChange,
            ]).eraseToAnyPublisher(),
            watch: {
                // The offline store is `@Observable`: reading is subscribing.
                _ = (offline.recordsRevision, offline.downloading, offline.listing,
                     offline.stopping, offline.deleting, offline.progressPct)
            },
            isOnline: { online.isOnline })
    }

    /// The cover's path from `folder` down. Cut by bytes: a name may hold
    /// anything but its own end.
    private static func name(of item: ShelfItem, in folder: ShelfItem) -> String {
        let full = item.path + "/" + (item.coverName ?? "")
        return String(decoding: full.utf8.dropFirst(folder.path.utf8.count + 1), as: UTF8.self)
    }

    static func look(_ item: ShelfItem, episode: Bool, library: LibraryStore,
                     online: OnlineStatusStore, visibility: VisibilityStore,
                     progress: ReadingProgressStore, offline: OfflineStore) -> ShelfLook {
        let leaves = item.isFolder
            ? library.leafPaths(under: item.path) : [item.path]
        var look = ShelfLook()
        switch item.kind {
        case .work, .series, .shelf: look.progress = Float(progress.progress(for: item.path, leaves: leaves))
        case .resume: look.progress = Float(progress.entries[item.path]?.fraction ?? 0)
        case .selfTile: break
        }
        look.unavailable = library.tileUnavailable(path: item.path, episodeLike: episode,
                                                   isOnline: online.isOnline)
        look.hidden = visibility.presentation(item.path)?.hidden ?? false
        guard item.kind != .resume, !leaves.isEmpty else { return look }
        switch offline.buttonState(item.path, leaves: leaves) {
        case .idle: break
        case .partial: look.badge = .partial(Float(offline.partialProgress(leaves: leaves).pct))
        case .complete, .confirmDelete: look.badge = .complete
        case .downloading: look.badge = .downloading(Float(offline.progressPct[item.path] ?? 0))
        case .listing, .stopping, .deleting: look.badge = .waiting
        }
        return look
    }

    private func menu(_ item: ShelfItem, node: TreeNode?) -> UIMenu? {
        let model = model, handle = handle
        let open: @MainActor (String, Bool) -> Void = { target, fromStart in
            model.openWork(target, fromStart: fromStart, stage: handle.stage(of: item.id))
        }
        let items: [BrowseMenuItem]
        if let node, item.isFolder {
            let leaves = library.leafPaths(under: item.path)
            let library = library, offline = offline
            items = BrowseMenu.items(
                path: item.path, node: node, leaves: leaves, progress: progress,
                offline: offline, visibility: visibility, open: open,
                requestDelete: {
                    onDelete(OfflineDeleteRequest.make(path: item.path, leaves: leaves,
                                                       offline: offline, library: library))
                },
                onSaveError: onSaveError)
        } else {
            let library = library, offline = offline
            items = BrowseMenu.selfItems(
                path: item.path, offline: item.kind == .selfTile ? offline : nil,
                requestDelete: {
                    onDelete(OfflineDeleteRequest.make(path: item.path, leaves: [item.path],
                                                       offline: offline, library: library))
                },
                open: open)
        }
        return UIMenu(children: items.map(\.action))
    }
}

/// Lets the SwiftUI side ask the shelf on screen for a book's stage.
@MainActor
final class ShelfHandle {
    weak var host: ShelfHostView?

    /// The item a work stands on the shelf as, if its book is in sight.
    func stage(for path: String) -> ShelfStage? {
        stage(of: ShelfItem(kind: .work, path: path, title: "").id)
    }

    func stage(of id: String) -> ShelfStage? { host?.stage(of: id, leadsToRoom: false) }
}

private struct ShelfSurface: UIViewRepresentable {
    let state: ShelfHostView.State
    let handle: ShelfHandle

    func makeUIView(context: Context) -> UIView {
        // Only made once the GPU is ready (`FolderLevelView.shelfIsUsed`).
        guard let host = ShelfHostView(gpu: .shared) else { return UIView() }
        handle.host = host
        host.update(state)
        return host
    }

    func updateUIView(_ view: UIView, context: Context) {
        (view as? ShelfHostView)?.update(state)
    }

    static func dismantleUIView(_ view: UIView, coordinator: ()) {
        (view as? ShelfHostView)?.dismantle()
    }
}
