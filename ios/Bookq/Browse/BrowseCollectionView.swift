import BookqCore
import SwiftUI
import UIKit

/// Native `UICollectionView`-backed browse grid.
///
/// Why UIKit instead of the old SwiftUI LazyVStack:
/// - cells are reused, so scrolling never re-creates SwiftUI view graphs
///   or drops decoded images;
/// - item identity is stable across progress / offline / visibility /
///   poll updates, so those updates reconfigure the handful of visible
///   cells in place and never reset the scroll position or reload covers;
/// - `UICollectionViewDataSourcePrefetching` warms covers just offscreen
///   through the off-main `RemoteImageLoader`;
/// - layout is deterministic (no `.id(items)` reset, no LazyVGrid
///   hit-test drift under `.searchable`).
struct BrowseCollectionView: UIViewRepresentable {
    var items: [BrowseItem]
    var layoutMode: AppConfig.LayoutMode
    var scrollKey: String
    var offline: OfflineStore
    var visibility: VisibilityStore
    var onFolderTap: (String) -> Void
    var onSelfTap: (String) -> Void
    var onVisibilityError: (String) -> Void
    var onRefresh: (() async -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> BrowseCollectionUIView {
        let layout = UICollectionViewFlowLayout()
        layout.scrollDirection = .vertical
        layout.minimumInteritemSpacing = BrowseCellMetrics.spacing
        layout.minimumLineSpacing = BrowseCellMetrics.spacing
        layout.sectionInset = UIEdgeInsets(
            top: 8, left: BrowseCellMetrics.horizontalInset,
            bottom: 32, right: BrowseCellMetrics.horizontalInset)
        let cv = BrowseCollectionUIView(frame: .zero, collectionViewLayout: layout)
        cv.backgroundColor = .clear
        cv.alwaysBounceVertical = true
        cv.keyboardDismissMode = .onDrag
        cv.contentInsetAdjustmentBehavior = .never
        cv.isPrefetchingEnabled = true
        cv.register(BrowseCell.self,
                    forCellWithReuseIdentifier: BrowseCell.reuseIdentifier)
        cv.delegate = context.coordinator
        cv.prefetchDataSource = context.coordinator
        let refresh = UIRefreshControl()
        refresh.addTarget(context.coordinator,
                          action: #selector(Coordinator.handleRefresh(_:)),
                          for: .valueChanged)
        cv.refreshControl = refresh
        cv.onWidthChange = { [weak coordinator = context.coordinator] width in
            coordinator?.handleWidthChange(width)
        }
        context.coordinator.attach(to: cv)
        return cv
    }

    func updateUIView(_ uiView: BrowseCollectionUIView, context: Context) {
        context.coordinator.update(
            items: items,
            layoutMode: layoutMode,
            scrollKey: scrollKey,
            offline: offline,
            visibility: visibility,
            onFolderTap: onFolderTap,
            onSelfTap: onSelfTap,
            onVisibilityError: onVisibilityError,
            onRefresh: onRefresh)
    }

    static func dismantleUIView(_ uiView: BrowseCollectionUIView,
                                coordinator: Coordinator) {
        coordinator.tearDown()
    }

    @MainActor
    final class Coordinator: NSObject,
                             UICollectionViewDelegateFlowLayout,
                             UICollectionViewDataSourcePrefetching,
                             UIScrollViewDelegate {
        private weak var collectionView: BrowseCollectionUIView?
        private var dataSource: UICollectionViewDiffableDataSource<Int, String>?

        private var items: [BrowseItem] = []
        private var itemMap: [String: BrowseItem] = [:]
        private var itemIDs: [String] = []

        private var layoutMode: AppConfig.LayoutMode = .tile
        private var scrollKey = ""
        private weak var offline: OfflineStore?
        private weak var visibility: VisibilityStore?
        private var onFolderTap: ((String) -> Void)?
        private var onSelfTap: ((String) -> Void)?
        private var onVisibilityError: ((String) -> Void)?
        private var onRefresh: (() async -> Void)?

        private var lastLayoutWidth: CGFloat = 0
        private var lastRegular: Bool?
        private var lastScrollKey: String?
        private var pendingRestore: BrowseScrollMemory.Position?
        private var isApplying = false
        private var suppressSaveUntil: CFTimeInterval = 0

        func attach(to cv: BrowseCollectionUIView) {
            collectionView = cv
            let ds = UICollectionViewDiffableDataSource<Int, String>(
                collectionView: cv
            ) { [weak self] cv, indexPath, id in
                let cell = cv.dequeueReusableCell(
                    withReuseIdentifier: BrowseCell.reuseIdentifier,
                    for: indexPath) as! BrowseCell
                self?.configure(cell, id: id, in: cv)
                return cell
            }
            dataSource = ds
        }

        func tearDown() {
            collectionView?.visibleCells.forEach {
                ($0 as? BrowseCell)?.prepareForReuse()
            }
            if let cv = collectionView, let key = lastScrollKey {
                saveScrollPosition(from: cv, key: key)
            }
        }

        // MARK: Update

        func update(items newItems: [BrowseItem],
                    layoutMode newLayout: AppConfig.LayoutMode,
                    scrollKey newKey: String,
                    offline: OfflineStore,
                    visibility: VisibilityStore,
                    onFolderTap: @escaping (String) -> Void,
                    onSelfTap: @escaping (String) -> Void,
                    onVisibilityError: @escaping (String) -> Void,
                    onRefresh: (() async -> Void)?) {
            guard let cv = collectionView, let dataSource else { return }
            self.offline = offline
            self.visibility = visibility
            self.onFolderTap = onFolderTap
            self.onSelfTap = onSelfTap
            self.onVisibilityError = onVisibilityError
            self.onRefresh = onRefresh
            cv.refreshControl?.isEnabled = onRefresh != nil
            cv.refreshControl?.isHidden = onRefresh == nil

            let oldMap = itemMap
            let oldIDs = itemIDs
            // Keep identifiers unique even if an upstream list repeats one.
            var seen = Set<String>()
            var uniqueIDs: [String] = []
            uniqueIDs.reserveCapacity(newItems.count)
            var uniqueMap: [String: BrowseItem] = [:]
            uniqueMap.reserveCapacity(newItems.count)
            for item in newItems where seen.insert(item.id).inserted {
                uniqueIDs.append(item.id)
                uniqueMap[item.id] = item
            }
            items = newItems
            itemMap = uniqueMap
            itemIDs = uniqueIDs

            let width = cv.bounds.width
            let regular = cv.traitCollection.horizontalSizeClass == .regular
            let widthChanged = width > 0 && abs(width - lastLayoutWidth) > 0.5
            let sizeClassChanged = lastRegular != nil && lastRegular != regular
            let layoutChanged = newLayout != layoutMode
            let keyChanged = newKey != lastScrollKey

            if keyChanged {
                if let oldKey = lastScrollKey, let stored = collectionView {
                    saveScrollPosition(from: stored, key: oldKey)
                }
                lastScrollKey = newKey
                pendingRestore = BrowseScrollMemory.shared.position(for: newKey)
                if pendingRestore == nil, let stored = collectionView {
                    stored.setContentOffset(CGPoint(x: 0, y: 0), animated: false)
                }
            }

            layoutMode = newLayout
            if width > 0 { lastLayoutWidth = width }
            lastRegular = regular

            let idsChanged = oldIDs != uniqueIDs
            isApplying = true
            if idsChanged {
                var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
                snapshot.appendSections([0])
                snapshot.appendItems(uniqueIDs, toSection: 0)
                dataSource.apply(snapshot, animatingDifferences: false)
            }
            isApplying = false

            if layoutChanged || widthChanged || sizeClassChanged {
                if pendingRestore == nil {
                    pendingRestore = currentPosition(from: cv)
                }
                cv.collectionViewLayout.invalidateLayout()
            }

            if idsChanged || layoutChanged || widthChanged || sizeClassChanged {
                cv.layoutIfNeeded()
                configureVisibleCells(force: true)
                restorePendingIfNeeded()
            } else {
                // Same identities: reconfigure only visible cells whose
                // content changed, and refresh download state in place.
                configureVisibleCells(oldMap: oldMap, force: false)
                if keyChanged { restorePendingIfNeeded() }
            }
        }

        private func configureVisibleCells(force: Bool) {
            guard let cv = collectionView else { return }
            for indexPath in cv.indexPathsForVisibleItems {
                guard let cell = cv.cellForItem(at: indexPath) as? BrowseCell,
                      indexPath.item < itemIDs.count else { continue }
                let id = itemIDs[indexPath.item]
                if force, itemMap[id] != nil {
                    configure(cell, id: id, in: cv)
                } else if let offline {
                    cell.refreshOffline(store: offline)
                }
            }
        }

        private func configureVisibleCells(oldMap: [String: BrowseItem],
                                           force: Bool) {
            guard let cv = collectionView else { return }
            for indexPath in cv.indexPathsForVisibleItems {
                guard let cell = cv.cellForItem(at: indexPath) as? BrowseCell,
                      indexPath.item < itemIDs.count else { continue }
                let id = itemIDs[indexPath.item]
                guard let item = itemMap[id] else { continue }
                if force || oldMap[id] != item {
                    configure(cell, id: id, in: cv)
                } else if let offline {
                    cell.refreshOffline(store: offline)
                }
            }
        }

        private func configure(_ cell: BrowseCell, id: String,
                               in cv: UICollectionView) {
            guard let item = itemMap[id], let offline else { return }
            let regular = cv.traitCollection.horizontalSizeClass == .regular
            let width = cv.bounds.width > 0 ? cv.bounds.width : 1
            let scale = cv.traitCollection.displayScale
            let itemWidth = BrowseCellMetrics.itemWidth(
                collectionWidth: width, layoutMode: layoutMode, regular: regular,
                scale: scale)
            let px = BrowseCellMetrics.coverPixelSize(
                layoutMode: layoutMode, itemWidth: itemWidth,
                scale: scale)
            cell.configure(
                item: item,
                layout: layoutMode,
                coverPixelSize: px,
                offlineStore: offline,
                onTap: { [weak self] item in self?.handleTap(item) },
                onOffline: { [weak self] item, source in
                    self?.handleOfflineTap(item, source: source)
                },
                onVisibility: { [weak self] item in
                    self?.handleVisibilityTap(item)
                })
        }

        // MARK: Actions

        private func handleTap(_ item: BrowseItem) {
            switch item.kind {
            case .folder: onFolderTap?(item.path)
            case .selfTile: onSelfTap?(item.path)
            }
        }

        private func handleOfflineTap(_ item: BrowseItem, source: UIView) {
            guard let store = offline else { return }
            let state = store.buttonState(item.path, leaves: item.leaves)
            switch state {
            case .idle:
                store.download(path: item.path, leaves: item.leaves)
            case .downloading, .listing:
                store.stop(path: item.path)
            case .partial:
                presentPartialDialog(item: item, source: source, store: store)
            case .complete, .confirmDelete:
                store.armConfirm(item.path) {
                    store.delete(path: item.path, leaves: item.leaves)
                }
            case .stopping, .deleting:
                break
            }
            refreshOfflineVisibleCells()
        }

        private func refreshOfflineVisibleCells() {
            guard let cv = collectionView, let offline else { return }
            for indexPath in cv.indexPathsForVisibleItems {
                if let cell = cv.cellForItem(at: indexPath) as? BrowseCell {
                    cell.refreshOffline(store: offline)
                }
            }
        }

        private func presentPartialDialog(item: BrowseItem, source: UIView,
                                          store: OfflineStore) {
            let p = store.partialProgress(leaves: item.leaves)
            let alert = UIAlertController(
                title: "一部ダウンロード済み (\(p.cached)/\(p.total) ページ)",
                message: nil,
                preferredStyle: .actionSheet)
            alert.addAction(UIAlertAction(title: "続きをダウンロード",
                                          style: .default) { _ in
                store.download(path: item.path, leaves: item.leaves)
            })
            alert.addAction(UIAlertAction(title: "削除 (\(p.cached) ページ)",
                                          style: .destructive) { _ in
                store.delete(path: item.path, leaves: item.leaves)
            })
            alert.addAction(UIAlertAction(title: "キャンセル", style: .cancel))
            if let pop = alert.popoverPresentationController {
                pop.sourceView = source
                pop.sourceRect = source.bounds
            }
            topViewController()?.present(alert, animated: true)
        }

        private func topViewController() -> UIViewController? {
            var top = collectionView?.window?.rootViewController
            while let presented = top?.presentedViewController {
                top = presented
            }
            return top
        }

        private func handleVisibilityTap(_ item: BrowseItem) {
            guard let visibility else { return }
            Task { @MainActor [weak self] in
                do {
                    let match = visibility.hiddenMatch(item.path)
                    let target = (match?.kind == .self_) ? match!.key : item.path
                    try await visibility.setHidden(target, hidden: !item.visHidden)
                } catch {
                    self?.onVisibilityError?("保存失敗")
                }
            }
        }

        @objc func handleRefresh(_ sender: UIRefreshControl) {
            let work = onRefresh
            Task { @MainActor in
                await work?()
                sender.endRefreshing()
            }
        }

        // MARK: Layout / prefetch / scroll

        func handleWidthChange(_ width: CGFloat) {
            guard width > 0, abs(width - lastLayoutWidth) > 0.5 else { return }
            lastLayoutWidth = width
            guard let cv = collectionView else { return }
            if pendingRestore == nil {
                pendingRestore = currentPosition(from: cv)
            }
            cv.collectionViewLayout.invalidateLayout()
            Task { @MainActor [weak self] in
                guard let self, let cv = self.collectionView else { return }
                cv.layoutIfNeeded()
                self.configureVisibleCells(force: true)
                self.restorePendingIfNeeded()
            }
        }

        func collectionView(_ collectionView: UICollectionView,
                            layout collectionViewLayout: UICollectionViewLayout,
                            sizeForItemAt indexPath: IndexPath) -> CGSize {
            guard indexPath.item < itemIDs.count,
                  let item = itemMap[itemIDs[indexPath.item]] else {
                return CGSize(width: 100, height: 100)
            }
            let regular = collectionView.traitCollection.horizontalSizeClass == .regular
            let width = collectionView.bounds.width > 0
                ? collectionView.bounds.width : UIScreen.main.bounds.width
            return BrowseCellMetrics.size(
                for: item, layoutMode: layoutMode,
                collectionWidth: width, regular: regular,
                scale: collectionView.traitCollection.displayScale)
        }

        func collectionView(_ collectionView: UICollectionView,
                            layout collectionViewLayout: UICollectionViewLayout,
                            minimumInteritemSpacingForSectionAt section: Int) -> CGFloat {
            BrowseCellMetrics.spacing
        }

        func collectionView(_ collectionView: UICollectionView,
                            layout collectionViewLayout: UICollectionViewLayout,
                            minimumLineSpacingForSectionAt section: Int) -> CGFloat {
            BrowseCellMetrics.spacing
        }

        func collectionView(_ collectionView: UICollectionView,
                            prefetchItemsAt indexPaths: [IndexPath]) {
            guard let cv = collectionView as? BrowseCollectionUIView else { return }
            let regular = cv.traitCollection.horizontalSizeClass == .regular
            let width = cv.bounds.width > 0 ? cv.bounds.width : 1
            let itemWidth = BrowseCellMetrics.itemWidth(
                collectionWidth: width, layoutMode: layoutMode, regular: regular,
                scale: cv.traitCollection.displayScale)
            let px = BrowseCellMetrics.coverPixelSize(
                layoutMode: layoutMode, itemWidth: itemWidth,
                scale: cv.traitCollection.displayScale)
            var urls: [URL] = []
            for ip in indexPaths where ip.item < itemIDs.count {
                if let item = itemMap[itemIDs[ip.item]], let url = item.coverURL {
                    urls.append(url)
                }
            }
            RemoteImageLoader.shared.prefetch(urls, maxPixelSize: px,
                                              priority: .utility)
        }

        func collectionView(_ collectionView: UICollectionView,
                            cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
            // Prefetch tasks are shared/deduped with visible loads and are
            // short-lived; cancelling could abort an image that is about to
            // become visible. Let NSCache eviction police memory instead.
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard !isApplying,
                  CACurrentMediaTime() > suppressSaveUntil,
                  let cv = collectionView,
                  let key = lastScrollKey else { return }
            saveScrollPosition(from: cv, key: key)
        }

        private func currentPosition(from cv: UICollectionView)
            -> BrowseScrollMemory.Position? {
            guard !itemIDs.isEmpty,
                  let first = cv.indexPathsForVisibleItems.min(by: {
                      $0.item < $1.item
                  }) else { return nil }
            let attr = cv.layoutAttributesForItem(at: first)
            let itemTop = attr?.frame.minY ?? cv.contentOffset.y
            return .init(itemID: itemIDs[first.item],
                         fallbackItem: first.item,
                         offsetDelta: cv.contentOffset.y - itemTop)
        }

        private func saveScrollPosition(from cv: UICollectionView, key: String) {
            guard let position = currentPosition(from: cv) else { return }
            BrowseScrollMemory.shared.save(key: key, position: position)
        }

        private func restorePendingIfNeeded() {
            guard let cv = collectionView,
                  let pending = pendingRestore,
                  !itemIDs.isEmpty,
                  cv.bounds.width > 0, cv.bounds.height > 0 else { return }
            let resolved = itemIDs.firstIndex(of: pending.itemID)
                ?? pending.fallbackItem
            let item = min(max(resolved, 0), itemIDs.count - 1)
            let ip = IndexPath(item: item, section: 0)
            cv.scrollToItem(at: ip, at: .top, animated: false)
            cv.layoutIfNeeded()
            let minY = -cv.adjustedContentInset.top
            let maxY = max(minY, cv.contentSize.height - cv.bounds.height
                           + cv.adjustedContentInset.bottom)
            let target = min(max(cv.contentOffset.y + pending.offsetDelta, minY), maxY)
            suppressSaveUntil = CACurrentMediaTime() + 0.12
            cv.setContentOffset(CGPoint(x: 0, y: target), animated: false)
            pendingRestore = nil
        }
    }
}

/// Caches the user's scroll position per browse level so pushing into a
/// folder / opening a reader and coming back never loses their place.
@MainActor
final class BrowseScrollMemory {
    static let shared = BrowseScrollMemory()

    struct Position: Equatable {
        /// Stable diffable ID of the first visible item; survives list
        /// insertions/reordering better than a raw index.
        var itemID: String
        var fallbackItem: Int
        var offsetDelta: CGFloat
    }

    private var positions: [String: Position] = [:]

    func save(key: String, position: Position) {
        positions[key] = position
    }

    func position(for key: String) -> Position? {
        positions[key]
    }

    func clear() { positions.removeAll() }
}

/// UICollectionView subclass that reports width changes (rotation, split
/// view, iPad multitasking) so item sizes and cover decode targets update.
final class BrowseCollectionUIView: UICollectionView {
    var onWidthChange: ((CGFloat) -> Void)?
    private var lastReportedWidth: CGFloat = 0

    /// `UIScrollView` returns false for UIControls by default, so a drag
    /// that starts on the full-cell tile button keeps tracking the button
    /// and opens the folder instead of scrolling. Cancel controls as soon
    /// as the scroll view wants to drag; taps without movement still fire.
    override func touchesShouldCancel(in view: UIView) -> Bool {
        if view is UIControl { return true }
        return super.touchesShouldCancel(in: view)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = bounds.width
        if width > 0, abs(width - lastReportedWidth) > 0.5 {
            lastReportedWidth = width
            onWidthChange?(width)
        }
    }
}
