import BookqCore
import Combine
import SwiftUI
import UIKit

/// One tile of the browse grid (a folder, or a mixed folder's "read
/// self" tile).
struct BrowseGridItem {
    enum Kind: Hashable { case folder, selfTile }

    var kind: Kind
    var path: String
    var node: TreeNode
    /// Search-result metadata — the badge row under the title.
    var meta: ComicMetadata? = nil
    /// Ancestors of a search hit, root first (search results only).
    var chain: [String]? = nil
    /// The volume cannot be opened (`LibraryStore.isBroken`).
    var isBroken = false

    /// A mixed folder shows BOTH a folder tile and a "read self" tile at
    /// the same path, so the two kinds are namespaced. The path goes in as
    /// `ServerPath.key` (ASCII paths unchanged): as a plain `String` id the
    /// NFD sibling of an NFC folder was the "same" item, and the grid
    /// dropped it as a duplicate.
    var id: String { (kind == .folder ? "folder|" : "self|") + ServerPath.key(path) }

    /// What the cell draws from the item itself. A same-id update whose
    /// signature is unchanged leaves the cell alone; a changed one is
    /// reconfigured in place. No subtree walk: one pass over the direct
    /// children at most.
    struct Signature: Hashable {
        var name: String
        var thumb: String?
        var thumbs: [String]?
        var meta: ComicMetadata?
        var childCount: Int
        var imageChildren: Int
        var firstImage: String?
        var archive: Bool?
        var pdf: Bool?
        var isBroken: Bool
    }

    var signature: Signature {
        let children = node.children ?? []
        var images = 0
        var firstImage: String?
        for child in children where child.isImage {
            images += 1
            if firstImage == nil { firstImage = child.name }
        }
        return Signature(name: node.name, thumb: node.thumb, thumbs: node.thumbs,
                         meta: meta, childCount: children.count, imageChildren: images,
                         firstImage: firstImage, archive: node.archive, pdf: node.pdf,
                         isBroken: isBroken)
    }
}

/// A run of tiles under an optional heading ("作品 N 件").
struct BrowseGridSection {
    var id: String
    var title: String? = nil
    var trailing: String? = nil
    var accessibilityID: String? = nil
    var items: [BrowseGridItem]
}

/// Stores the hosted cells observe. SwiftUI content inside a
/// `UIHostingConfiguration` does not inherit the environment of the view
/// that owns the collection view, so every cell gets these injected.
struct BrowseCellEnvironment {
    let model: AppModel
    let progress: ReadingProgressStore
    let offline: OfflineStore
    let visibility: VisibilityStore
    let online: OnlineStatusStore
    /// Builds the cover URLs the grid prefetches (`model.api`).
    var api: BookqAPI? = nil
    var zoomNamespace: Namespace.ID? = nil
    /// Receives a partial download's choice — presented by the level
    /// view, not from inside a hosted cell.
    var partialPrompt: OfflinePartialPromptAction? = nil
    /// Receives a delete request from a cell's menu — confirmed by the
    /// level view, for the same reason.
    var deletePrompt: OfflineDeletePromptAction? = nil
}

private struct BrowseCellEnvironmentModifier: ViewModifier {
    let env: BrowseCellEnvironment

    func body(content: Content) -> some View {
        content
            .environmentObject(env.model)
            .environmentObject(env.progress)
            .environment(env.offline)
            .environmentObject(env.visibility)
            .environmentObject(env.online)
            .environment(\.readerZoomNamespace, env.zoomNamespace)
            .environment(\.offlinePartialPrompt, env.partialPrompt)
            .environment(\.offlineDeletePrompt, env.deletePrompt)
            .tint(Theme.accent)
    }
}

/// The browse grid: a UICollectionView with a diffable data source whose
/// cells host the SwiftUI tile views (`BrowseTileCell` / `SelfTileCell`).
///
/// Why UIKit: the SwiftUI version (row-chunked LazyVStack) had to be
/// rebuilt with `.id(items)` whenever an item came or went — #390's
/// guard against stale hit regions — which threw away the scroll
/// position and every cell's state on each poll that added a work.
/// Here UIKit owns every cell frame (hit regions are the frames, by
/// construction), item ids are stable, and an update either applies a
/// new snapshot (membership/order changed: surviving cells move, they
/// are not rebuilt) or reconfigures in place only the items whose
/// content changed. Progress, download, visibility and connectivity
/// changes never touch the collection view at all: the hosted cells
/// observe those stores themselves (connectivity included — the library
/// store publishes nothing when only that flips, so a cell judging the
/// greying through it alone would keep its online look).
///
/// Taps stay SwiftUI `Button`s (gesture-based, so a drag that starts on
/// a tile scrolls — unlike a cell-covering UIButton, which
/// `touchesShouldCancel(in:)` refuses to cancel).
struct BrowseGrid<Header: View>: UIViewRepresentable {
    /// Full-width content above the first section (shelf, series header,
    /// the level heading). nil = none.
    var header: Header?
    var sections: [BrowseGridSection]
    var layout: AppConfig.LayoutMode
    var library: LibraryStore
    var env: BrowseCellEnvironment
    var onFolderTap: (BrowseGridItem) -> Void
    var onSaveError: (String) -> Void = { _ in }
    /// Pull-to-refresh action; nil = no refresh control.
    var onRefresh: (() async -> Void)? = nil
    /// Level whose scroll position outlives this grid (the root, which
    /// search replaces while a query is live). nil = not kept.
    var scrollMemoryLevel: String? = nil

    func makeCoordinator() -> BrowseGridCoordinator { BrowseGridCoordinator() }

    func makeUIView(context: Context) -> BrowseCollectionView {
        context.coordinator.makeCollectionView()
    }

    func updateUIView(_ view: BrowseCollectionView, context: Context) {
        var env = self.env
        env.zoomNamespace = context.environment.readerZoomNamespace
        context.coordinator.update(BrowseGridCoordinator.State(
            header: header.map { AnyView($0) },
            sections: sections, layout: layout, library: library, env: env,
            onFolderTap: onFolderTap, onSaveError: onSaveError,
            onRefresh: onRefresh, scrollMemoryLevel: scrollMemoryLevel))
    }

    static func dismantleUIView(_ view: BrowseCollectionView,
                                coordinator: BrowseGridCoordinator) {
        coordinator.dismantle()
    }
}

/// Reports bounds-width changes so the coordinator can keep the reading
/// position across rotation / split-view resizes.
final class BrowseCollectionView: UICollectionView {
    var willChangeWidth: (() -> Void)?
    var didLayout: (() -> Void)?
    /// Entered or left a window — a full-screen cover (the reader) or a
    /// level pushed on top takes the grid out of it.
    var windowChanged: (() -> Void)?
    private var lastWidth: CGFloat = 0

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { linkToNavigationItem() }
        windowChanged?()
    }

    /// SwiftUI tells the navigation bar only about its own ScrollViews.
    /// Without this link the level's `.searchable` drawer (revealed by
    /// pulling the content down) and the bars' scroll-edge appearance
    /// never see this collection view — the per-level filter field was
    /// simply unreachable. The link goes on the view controller the
    /// navigation stack holds (the one whose navigation item carries the
    /// search bar).
    private func linkToNavigationItem() {
        var responder: UIResponder? = next
        while let current = responder {
            if let vc = current as? UIViewController, vc.parent is UINavigationController {
                vc.setContentScrollView(self)
                return
            }
            responder = current.next
        }
    }

    override func layoutSubviews() {
        let width = bounds.width
        if width != lastWidth {
            if lastWidth > 0 { willChangeWidth?() }
            lastWidth = width
        }
        super.layoutSubviews()
        didLayout?()
    }
}

@MainActor
final class BrowseGridCoordinator: NSObject, UICollectionViewDelegate {
    struct State {
        var header: AnyView?
        var sections: [BrowseGridSection]
        var layout: AppConfig.LayoutMode
        var library: LibraryStore
        var env: BrowseCellEnvironment
        var onFolderTap: (BrowseGridItem) -> Void
        var onSaveError: (String) -> Void
        var onRefresh: (() async -> Void)?
        var scrollMemoryLevel: String?
    }

    /// Layout constants — the SwiftUI grid's values.
    static let sideInset: CGFloat = 16
    static let columnSpacing: CGFloat = 12
    static let rowSpacing: CGFloat = 18
    static let headingGap: CGFloat = 12
    static let sectionGap: CGFloat = 24
    static let topInset: CGFloat = 8
    /// Room for the connectivity pill under the last row.
    static let bottomInset: CGFloat = 64
    static let prefetchRowsAhead = 3
    static let prefetchRowsBehind = 1

    private enum SectionKind: Equatable {
        case header
        case heading(Int)
        case grid(Int)
    }

    private static let headerID = "header"

    private weak var collectionView: BrowseCollectionView?
    private var dataSource: UICollectionViewDiffableDataSource<String, String>?
    private var state: State?

    // Snapshot bookkeeping.
    private var sectionKinds: [String: SectionKind] = [:]
    private var sectionOrder: [String] = []
    private var signatures: [(id: String, signature: AnyHashable)] = []
    private var tiles: [String: BrowseGridItem] = [:]
    /// Grid items in display order (all sections) — the prefetch range.
    private var flatTiles: [String] = []
    private var flatIndex: [String: Int] = [:]
    private var headings: [String: BrowseGridSection] = [:]

    // Geometry.
    private var geometry: BrowseGridGeometry?
    /// Geometry the tile cells were last configured with; nil = none yet.
    private var configuredGeometry: BrowseGridGeometry?
    private var reconfigureScheduled = false

    // Scroll position.
    private var pendingRestore: BrowseScrollAnchor?
    private var widthAnchor: BrowseScrollAnchor?

    // Prefetch.
    private struct PrefetchKey: Equatable {
        var ids: [String]
        var cellWidth: CGFloat
        var layout: AppConfig.LayoutMode
        var server: URL
    }
    private var lastOffsetY: CGFloat = 0
    private var scrollingDown = true
    private var lastPrefetchKey: PrefetchKey?
    private var prefetchTask: Task<Void, Never>?
    /// The model whose reader on/off reports `readerChanges` follows.
    private weak var readerModel: AppModel?
    private var readerChanges: AnyCancellable?
    /// Test seam: receives each prefetch set instead of the pipeline.
    var prefetchSink: (([ImageRequest]) -> Void)?
    /// Opt-in perf monitor: the cover each displayed cell waits for.
    private var perfCovers: [ObjectIdentifier: URL] = [:]

    // MARK: - Setup

    func makeCollectionView() -> BrowseCollectionView {
        let layout = UICollectionViewCompositionalLayout { [weak self] index, environment in
            self?.layoutSection(at: index, environment: environment)
        }
        let cv = BrowseCollectionView(frame: .zero, collectionViewLayout: layout)
        cv.backgroundColor = .clear
        cv.alwaysBounceVertical = true
        cv.keyboardDismissMode = .onDrag
        // Taps are the hosted SwiftUI buttons; UIKit selection would be a
        // second, competing tap path.
        cv.allowsSelection = false
        cv.contentInset.bottom = Self.bottomInset
        cv.delegate = self
        cv.willChangeWidth = { [weak self] in self?.widthWillChange() }
        cv.didLayout = { [weak self] in self?.didLayout() }
        cv.windowChanged = { [weak self] in self?.prefetchSetMayBeReplaced() }

        let registration = UICollectionView.CellRegistration<UICollectionViewCell, String> {
            [weak self] cell, _, id in
            self?.configure(cell, id: id)
        }
        dataSource = UICollectionViewDiffableDataSource<String, String>(collectionView: cv) {
            cv, indexPath, id in
            cv.dequeueConfiguredReusableCell(using: registration, for: indexPath, item: id)
        }
        collectionView = cv
        return cv
    }

    // MARK: - Update

    func update(_ new: State) {
        guard let cv = collectionView, let dataSource else { return }
        let old = state
        state = new
        observeReader(new.env.model)
        updateRefreshControl(cv, enabled: new.onRefresh != nil)
        if old == nil, let level = new.scrollMemoryLevel {
            pendingRestore = new.env.model.browseAnchor(level: level)
        }

        // Build the new section/item lists.
        var kinds: [String: SectionKind] = [:]
        var order: [String] = []
        var itemsPerSection: [(String, [String])] = []
        var newSignatures: [(id: String, signature: AnyHashable)] = []
        var newTiles: [String: BrowseGridItem] = [:]
        var newHeadings: [String: BrowseGridSection] = [:]
        var newFlat: [String] = []
        if new.header != nil {
            kinds[Self.headerID] = .header
            order.append(Self.headerID)
            itemsPerSection.append((Self.headerID, [Self.headerID]))
            // The header's own views observe their stores; what changes
            // from outside is reapplied below on every update.
            newSignatures.append((Self.headerID, AnyHashable(0)))
        }
        for (i, section) in new.sections.enumerated() {
            if section.title != nil {
                let headingID = "heading|\(section.id)"
                kinds[headingID] = .heading(i)
                order.append(headingID)
                itemsPerSection.append((headingID, [headingID]))
                newHeadings[headingID] = section
                newSignatures.append((headingID, AnyHashable(
                    [section.title ?? "", section.trailing ?? "", section.accessibilityID ?? ""])))
            }
            let gridID = "grid|\(section.id)"
            kinds[gridID] = .grid(i)
            order.append(gridID)
            var ids: [String] = []
            for item in section.items {
                let id = "\(section.id)|\(item.id)"
                guard newTiles[id] == nil else { continue }
                newTiles[id] = item
                ids.append(id)
                newFlat.append(id)
                newSignatures.append((id, AnyHashable(item.signature)))
            }
            itemsPerSection.append((gridID, ids))
        }

        let plan = BrowseDiffPlan.make(old: signatures, new: newSignatures)
        let structureChanged = plan.idsChanged || order != sectionOrder
        let layoutChanged = old.map { $0.layout != new.layout } ?? false
        let envChanged = old.map { $0.env.zoomNamespace != new.env.zoomNamespace } ?? false

        // Position to keep across a layout-mode switch (cells change size).
        let anchor = layoutChanged ? captureAnchor() : nil
        // Only items already on screen can be reconfigured — an item the
        // same apply inserts is configured fresh anyway.
        let previous = Set(signatures.map(\.id))

        sectionKinds = kinds
        sectionOrder = order
        signatures = newSignatures
        tiles = newTiles
        headings = newHeadings
        flatTiles = newFlat
        flatIndex = Dictionary(uniqueKeysWithValues: newFlat.enumerated().map { ($1, $0) })

        if layoutChanged {
            // Cells reconfigured below must already get the new width —
            // the layout pass that would compute it runs after them.
            geometry = cv.bounds.width > 0 ? Self.geometry(
                width: cv.bounds.width - cv.adjustedContentInset.left
                    - cv.adjustedContentInset.right,
                traits: cv.traitCollection, layout: new.layout) : nil
            cv.collectionViewLayout.invalidateLayout()
        }

        // Everything rendered from `state` outside the items' own data.
        let reconfigureAll = layoutChanged || envChanged
        var reconfigure = reconfigureAll ? plan.ids : plan.changed
        if new.header != nil, !reconfigureAll { reconfigure.append(Self.headerID) }
        reconfigure = reconfigure.filter { previous.contains($0) }

        if structureChanged {
            var snapshot = NSDiffableDataSourceSnapshot<String, String>()
            for (section, ids) in itemsPerSection {
                snapshot.appendSections([section])
                snapshot.appendItems(ids, toSection: section)
            }
            // Survivors whose content changed are reconfigured in place;
            // a snapshot never reloads (a reload swaps the cell — and the
            // button under a finger — for a new one).
            let present = Set(plan.ids)
            snapshot.reconfigureItems(reconfigure.filter { present.contains($0) })
            dataSource.apply(snapshot, animatingDifferences: false)
        } else if !reconfigure.isEmpty {
            var snapshot = dataSource.snapshot()
            snapshot.reconfigureItems(reconfigure)
            dataSource.apply(snapshot, animatingDifferences: false)
        }

        if let anchor {
            cv.layoutIfNeeded()
            restore(anchor)
        }
        restorePendingIfPossible()
        schedulePrefetch()
    }

    private func updateRefreshControl(_ cv: UICollectionView, enabled: Bool) {
        if enabled, cv.refreshControl == nil {
            let control = UIRefreshControl()
            control.addTarget(self, action: #selector(refreshPulled(_:)), for: .valueChanged)
            cv.refreshControl = control
        } else if !enabled, let control = cv.refreshControl, !control.isRefreshing {
            cv.refreshControl = nil
        }
    }

    @objc private func refreshPulled(_ control: UIRefreshControl) {
        guard let action = state?.onRefresh else {
            control.endRefreshing()
            return
        }
        Task { @MainActor in
            await action()
            control.endRefreshing()
        }
    }

    func dismantle() {
        prefetchTask?.cancel()
        guard let state, let level = state.scrollMemoryLevel else { return }
        // A restore still waiting (the grid never got a width) is the
        // position to keep — not the top the empty view would report.
        state.env.model.saveBrowseAnchor(pendingRestore ?? captureAnchor(), level: level)
    }

    // MARK: - Cells

    private func configure(_ cell: UICollectionViewCell, id: String) {
        guard let state else { return }
        cell.backgroundConfiguration = .clear()
        let env = state.env
        if id == Self.headerID {
            cell.contentConfiguration = UIHostingConfiguration {
                (state.header ?? AnyView(EmptyView()))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .modifier(BrowseCellEnvironmentModifier(env: env))
            }
            .margins(.all, 0)
            .minSize(width: 0, height: 0)
            return
        }
        if let section = headings[id] {
            cell.contentConfiguration = UIHostingConfiguration {
                SectionHeading(title: section.title ?? "", trailing: section.trailing)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier(section.accessibilityID ?? "")
                    .modifier(BrowseCellEnvironmentModifier(env: env))
            }
            .margins(.all, 0)
            .minSize(width: 0, height: 0)
            return
        }
        guard let item = tiles[id], let g = geometry else { return }
        let width = g.cellWidth
        configuredGeometry = g
        let library = state.library
        cell.contentConfiguration = UIHostingConfiguration {
            Group {
                switch item.kind {
                case .folder:
                    BrowseTileCell(path: item.path, node: item.node, meta: item.meta,
                                   isBroken: item.isBroken, width: width, library: library,
                                   onTap: { [weak self] in self?.tap(id) },
                                   onSaveError: { [weak self] in self?.state?.onSaveError($0) })
                case .selfTile:
                    SelfTileCell(path: item.path, node: item.node, width: width,
                                 library: library)
                }
            }
            // Fill the cell UIKit sized (a width change reaches the frame
            // at once; `width` above only feeds the cover/eye metrics).
            .frame(maxWidth: .infinity, alignment: .topLeading)
            // A reused cell showing another item starts from fresh SwiftUI
            // state; a reconfigure of the same item keeps it (no flicker).
            .id(id)
            .modifier(BrowseCellEnvironmentModifier(env: env))
        }
        .margins(.all, 0)
        .minSize(width: 0, height: 0)
    }

    /// Resolves the tap against the CURRENT item for the id, so a cell
    /// configured before an update never acts on stale data.
    private func tap(_ id: String) {
        guard let state, let item = tiles[id] else { return }
        state.onFolderTap(item)
    }

    // MARK: - Layout

    private func layoutSection(at index: Int,
                               environment: NSCollectionLayoutEnvironment) -> NSCollectionLayoutSection? {
        guard let id = dataSource?.sectionIdentifier(for: index),
              let kind = sectionKinds[id], let state else { return nil }
        let width = environment.container.effectiveContentSize.width
        let traits = environment.traitCollection
        switch kind {
        case .header:
            let section = fullWidthSection(estimated: 120)
            section.contentInsets = NSDirectionalEdgeInsets(top: Self.topInset, leading: 0,
                                                            bottom: 0, trailing: 0)
            return section
        case .heading:
            let section = fullWidthSection(estimated: 28)
            let first = sectionOrder.first == id
            section.contentInsets = NSDirectionalEdgeInsets(
                top: first ? Self.topInset : Self.sectionGap, leading: Self.sideInset,
                bottom: 0, trailing: Self.sideInset)
            return section
        case .grid(let i):
            let g = Self.geometry(width: width, traits: traits, layout: state.layout)
            noteGeometry(g)
            let estimate: CGFloat
            switch state.layout {
            case .tile: estimate = g.cellWidth / Theme.coverAspect + 50
            case .list: estimate = 64
            case .card: estimate = 96
            }
            let item = NSCollectionLayoutItem(layoutSize: NSCollectionLayoutSize(
                widthDimension: .absolute(g.cellWidth), heightDimension: .estimated(estimate)))
            let group = NSCollectionLayoutGroup.horizontal(
                layoutSize: NSCollectionLayoutSize(widthDimension: .fractionalWidth(1),
                                                   heightDimension: .estimated(estimate)),
                subitems: Array(repeating: item, count: g.columns))
            group.interItemSpacing = .fixed(g.spacing)
            let section = NSCollectionLayoutSection(group: group)
            section.interGroupSpacing = Self.rowSpacing
            // The level header carries its own heading; a titled search
            // section's heading is the section just above.
            let headed = state.sections.indices.contains(i)
                && (state.sections[i].title != nil || state.header != nil)
            section.contentInsets = NSDirectionalEdgeInsets(
                top: headed ? Self.headingGap : Self.topInset, leading: Self.sideInset,
                bottom: 0, trailing: Self.sideInset)
            return section
        }
    }

    /// Grid geometry for a container `width` (before the side insets).
    private static func geometry(width: CGFloat, traits: UITraitCollection,
                                 layout: AppConfig.LayoutMode) -> BrowseGridGeometry {
        BrowseGridGeometry(
            availableWidth: width - sideInset * 2, tile: layout == .tile,
            minimum: traits.horizontalSizeClass == .regular ? 160 : 104,
            spacing: columnSpacing, scale: traits.displayScale)
    }

    private func fullWidthSection(estimated: CGFloat) -> NSCollectionLayoutSection {
        let size = NSCollectionLayoutSize(widthDimension: .fractionalWidth(1),
                                          heightDimension: .estimated(estimated))
        let group = NSCollectionLayoutGroup.vertical(
            layoutSize: size, subitems: [NSCollectionLayoutItem(layoutSize: size)])
        return NSCollectionLayoutSection(group: group)
    }

    /// The layout computed a (new) geometry. Cells configured with
    /// another width are redone once the pass is over.
    private func noteGeometry(_ g: BrowseGridGeometry) {
        geometry = g
        guard configuredGeometry != nil, configuredGeometry != g,
              !reconfigureScheduled else { return }
        reconfigureScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.reconfigureForGeometry()
        }
    }

    private func reconfigureForGeometry() {
        reconfigureScheduled = false
        // Every tile, not just those still on the old geometry: cells
        // dequeued since the change already overwrote `configuredGeometry`.
        guard let dataSource else { return }
        var snapshot = dataSource.snapshot()
        let ids = flatTiles.filter { snapshot.indexOfItem($0) != nil }
        guard !ids.isEmpty else { return }
        snapshot.reconfigureItems(ids)
        dataSource.apply(snapshot, animatingDifferences: false)
        if let anchor = widthAnchor {
            widthAnchor = nil
            collectionView?.layoutIfNeeded()
            restore(anchor)
        }
        schedulePrefetch()
    }

    private func widthWillChange() {
        // Old frames are still in place: remember what the user was
        // looking at before the columns reflow.
        if widthAnchor == nil { widthAnchor = captureAnchor() }
    }

    private func didLayout() {
        restorePendingIfPossible()
        if let anchor = widthAnchor, !reconfigureScheduled {
            widthAnchor = nil
            restore(anchor)
        }
        // After layout, not in scrollViewDidScroll: the visible set is
        // only updated by the layout pass that follows a scroll.
        schedulePrefetch()
    }

    // MARK: - Scroll position

    /// Viewport top in content coordinates.
    private func viewportTop(_ cv: UICollectionView) -> CGFloat {
        cv.contentOffset.y + cv.adjustedContentInset.top
    }

    private func captureAnchor() -> BrowseScrollAnchor? {
        guard let cv = collectionView, let dataSource, cv.bounds.height > 0 else { return nil }
        let frames = cv.indexPathsForVisibleItems
            .sorted()
            .compactMap { ip -> (id: String, minY: CGFloat, maxY: CGFloat)? in
                guard let id = dataSource.itemIdentifier(for: ip),
                      let frame = cv.layoutAttributesForItem(at: ip)?.frame else { return nil }
                return (id, frame.minY, frame.maxY)
            }
        return BrowseScrollAnchor.capture(items: frames, viewportTop: viewportTop(cv))
    }

    /// Puts the first surviving anchor item back at its recorded distance
    /// from the viewport top. Returns false when it could not be applied
    /// yet (no width, nothing laid out).
    @discardableResult
    private func restore(_ anchor: BrowseScrollAnchor) -> Bool {
        guard let cv = collectionView, let dataSource,
              cv.bounds.width > 0, cv.bounds.height > 0 else { return false }
        let inset = cv.adjustedContentInset
        let maxTop = max(0, cv.collectionViewLayout.collectionViewContentSize.height
                         + inset.top + inset.bottom - cv.bounds.height)
        guard let top = anchor.restoredViewportTop(
            minY: { id in
                dataSource.indexPath(for: id)
                    .flatMap { cv.collectionViewLayout.layoutAttributesForItem(at: $0)?.frame.minY }
            },
            range: 0...maxTop) else { return true }   // nothing survives: stay put
        let target = CGPoint(x: cv.contentOffset.x, y: top - inset.top)
        if abs(target.y - cv.contentOffset.y) > 0.5 {
            cv.setContentOffset(target, animated: false)
        }
        return true
    }

    private func restorePendingIfPossible() {
        guard let anchor = pendingRestore, let cv = collectionView,
              cv.bounds.width > 0, !flatTiles.isEmpty,
              cv.collectionViewLayout.collectionViewContentSize.height > 0 else { return }
        if restore(anchor) { pendingRestore = nil }
    }

    // MARK: - Cover prefetch

    /// Only the direction is noted here; `didLayout` plans the prefetch.
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        let y = scrollView.contentOffset.y
        if abs(y - lastOffsetY) > 1 { scrollingDown = y > lastOffsetY }
        lastOffsetY = y
    }

    /// The reader's on/off reports, followed per model (one per grid in
    /// practice). Its close is the one trigger sure to see
    /// `isReaderPresented == false`: the update the cover's dismissal
    /// causes can run before the report.
    private func observeReader(_ model: AppModel) {
        guard readerModel !== model else { return }
        readerModel = model
        readerChanges = model.readerPresentedChanges.sink { [weak self] presented in
            if !presented { self?.prefetchSetMayBeReplaced() }
        }
    }

    /// The grid came back to (or left) the window, or the reader closed:
    /// meanwhile another owner — the reader's pages, a pushed level's
    /// grid — may have replaced the pipeline's single prefetch set, so
    /// plan again and send even an unchanged range.
    private func prefetchSetMayBeReplaced() {
        lastPrefetchKey = nil
        schedulePrefetch()
    }

    /// Warms the covers a few rows past the visible ones — through the
    /// same `BrowseCover` assembly the cells use, so each prefetched
    /// decode is the request its cell will make. Skipped while the grid
    /// is out of the window or the reader is up: the pipeline has ONE
    /// prefetch set and another owner (the reader's pages, a pushed
    /// level's grid) takes it then.
    private func schedulePrefetch() {
        guard let cv = collectionView, let dataSource, let state, let g = geometry,
              let api = state.env.api else { return }
        guard cv.window != nil, !state.env.model.isReaderPresented else {
            // What this grid sent no longer counts: the next plan — back
            // in the window with the reader gone — sends even the same
            // range (the key alone would skip it).
            lastPrefetchKey = nil
            return
        }
        let visible = cv.indexPathsForVisibleItems.compactMap {
            dataSource.itemIdentifier(for: $0).flatMap { flatIndex[$0] }
        }
        guard let lo = visible.min(), let hi = visible.max() else { return }
        let indices = BrowsePrefetchPlan.indices(
            visible: lo...hi, count: flatTiles.count, columns: g.columns,
            rowsAhead: Self.prefetchRowsAhead, rowsBehind: Self.prefetchRowsBehind,
            scrollingDown: scrollingDown)
        let layout = state.layout
        let key = PrefetchKey(ids: indices.map { flatTiles[$0] }, cellWidth: g.cellWidth,
                              layout: layout, server: api.baseURL)
        guard key != lastPrefetchKey else { return }
        lastPrefetchKey = key
        let requests = indices.compactMap { index -> ImageRequest? in
            tiles[flatTiles[index]].flatMap {
                coverRequest(for: $0, layout: layout, geometry: g, api: api, in: cv)
            }
        }
        if let prefetchSink {
            prefetchSink(requests)
            return
        }
        // Chained so a newer set can never be overtaken by an older one.
        let previous = prefetchTask
        prefetchTask = Task {
            await previous?.value
            guard !Task.isCancelled else { return }
            await ImagePipeline.shared.prefetch(requests)
        }
    }

    /// The cover request a tile's cell makes (`BrowseCover`, as the cell
    /// builds it) — shared by the prefetch and the perf monitor.
    private func coverRequest(for item: BrowseGridItem, layout: AppConfig.LayoutMode,
                              geometry g: BrowseGridGeometry, api: BookqAPI,
                              in cv: UICollectionView) -> ImageRequest? {
        let scale = cv.traitCollection.displayScale
        let size = BrowseCover.coverSize(layout: layout, cellWidth: g.cellWidth)
        let thumbWidth = BrowseCover.thumbWidth(layout: layout, cellWidth: g.cellWidth,
                                                scale: scale)
        let url = item.kind == .folder
            ? BrowseCover.folderURL(path: item.path, node: item.node, api: api,
                                    thumbWidth: thumbWidth)
            : BrowseCover.selfURL(path: item.path, node: item.node, api: api,
                                  thumbWidth: thumbWidth)
        return url.flatMap { BrowseCover.request(url: $0, coverSize: size, scale: scale) }
    }

    // MARK: - Perf (opt-in)

    /// A tile cell is about to show: the perf monitor times it until its
    /// cover is on screen. A cover the memory cache already holds is drawn
    /// by the cell's first render (warm).
    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell,
                        forItemAt indexPath: IndexPath) {
        guard let perf = PerfMonitor.shared, let state, let g = geometry,
              let api = state.env.api,
              let id = dataSource?.itemIdentifier(for: indexPath), let item = tiles[id],
              let request = coverRequest(for: item, layout: state.layout, geometry: g,
                                         api: api, in: collectionView) else { return }
        let pipeline = ImagePipeline.shared
        let warm = pipeline.cached(request) != nil || pipeline.cachedAnySize(for: request.url) != nil
        perfCovers[ObjectIdentifier(cell)] = request.url
        perf.coverAppeared(request.url, warm: warm, at: CACurrentMediaTime())
    }

    /// The cell left the screen; a cover that had not shown yet is dropped
    /// (counted, not left out of the numbers silently).
    func collectionView(_ collectionView: UICollectionView,
                        didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        guard let url = perfCovers.removeValue(forKey: ObjectIdentifier(cell)) else { return }
        PerfMonitor.shared?.coverHidden(url)
    }
}
