import BookqCore
import SwiftUI
import UIKit

/// UICollectionView that lets scrolling cancel button tracking inside cells.
/// UIScrollView's default returns false for UIControl descendants, which
/// leaves a full-cell button tracking after the finger has started scrolling.
final class BrowseCollectionSurface: UICollectionView {
    override func touchesShouldCancel(in view: UIView) -> Bool { true }
}

/// SwiftUI shell around a UICollectionView browse surface. Diffable data
/// keeps identity stable, cells are reused, and UIKit prefetching warms cover
/// bytes ahead of visibility without rebuilding the whole grid.
struct BrowseCollectionView: UIViewRepresentable {
    var items: [BrowseCellModel]
    var layoutMode: AppConfig.LayoutMode
    var minimumColumnWidth: CGFloat
    var countText: String
    var emptyText: String?
    var onOpen: (BrowseCellModel) -> Void
    var onOffline: (BrowseCellModel) -> Void
    var onVisibility: (BrowseCellModel) -> Void
    var onFirstContent: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UICollectionView {
        let coordinator = context.coordinator
        coordinator.layoutMode = layoutMode
        coordinator.minimumColumnWidth = minimumColumnWidth
        let collectionView = BrowseCollectionSurface(
            frame: .zero,
            collectionViewLayout: coordinator.makeLayout())
        collectionView.backgroundColor = .systemBackground
        collectionView.accessibilityIdentifier = "browseScroll"
        collectionView.alwaysBounceVertical = true
        collectionView.keyboardDismissMode = .interactive
        collectionView.isPrefetchingEnabled = true
        collectionView.delegate = coordinator
        collectionView.prefetchDataSource = coordinator
        collectionView.register(
            BrowseHeaderView.self,
            forSupplementaryViewOfKind: UICollectionView.elementKindSectionHeader,
            withReuseIdentifier: BrowseHeaderView.reuseIdentifier)
        coordinator.configureDataSource(for: collectionView)
        coordinator.update(self, collectionView: collectionView)
        return collectionView
    }

    func updateUIView(_ collectionView: UICollectionView, context: Context) {
        context.coordinator.update(self, collectionView: collectionView)
    }

    @MainActor
    final class Coordinator: NSObject, UICollectionViewDelegate, UICollectionViewDataSourcePrefetching {
        private enum Section: Hashable { case main }

        private var dataSource: UICollectionViewDiffableDataSource<Section, String>?
        private var modelsById: [String: BrowseCellModel] = [:]
        private var appliedItems: [BrowseCellModel] = []
        private var appliedLayoutMode: AppConfig.LayoutMode?
        private var appliedMinimumColumnWidth: CGFloat?
        private var hasFiredFirstContent = false
        private var emptyLabel: UILabel?

        var layoutMode: AppConfig.LayoutMode = .tile
        var minimumColumnWidth: CGFloat = 110
        private var countText = ""
        private var emptyText: String?
        private var onOpen: ((BrowseCellModel) -> Void)?
        private var onOffline: ((BrowseCellModel) -> Void)?
        private var onVisibility: ((BrowseCellModel) -> Void)?
        private var onFirstContent: (() -> Void)?

        func configureDataSource(for collectionView: UICollectionView) {
            let registration = UICollectionView.CellRegistration<BrowseItemCell, String> {
                [weak self] cell, _, identifier in
                guard let self, let model = self.modelsById[identifier] else { return }
                cell.configure(
                    model: model,
                    onOpen: { [weak self] in self?.onOpen?(model) },
                    onOffline: { [weak self] in self?.onOffline?(model) },
                    onVisibility: { [weak self] in self?.onVisibility?(model) })
            }
            let dataSource = UICollectionViewDiffableDataSource<Section, String>(
                collectionView: collectionView
            ) { collectionView, indexPath, identifier in
                collectionView.dequeueConfiguredReusableCell(
                    using: registration, for: indexPath, item: identifier)
            }
            dataSource.supplementaryViewProvider = { [weak self] collectionView, kind, indexPath in
                guard kind == UICollectionView.elementKindSectionHeader,
                      let self else { return nil }
                let header = collectionView.dequeueReusableSupplementaryView(
                    ofKind: kind,
                    withReuseIdentifier: BrowseHeaderView.reuseIdentifier,
                    for: indexPath) as? BrowseHeaderView
                header?.configure(self.countText)
                return header
            }
            self.dataSource = dataSource
            collectionView.dataSource = dataSource
        }

        func update(_ parent: BrowseCollectionView, collectionView: UICollectionView) {
            let oldModels = modelsById
            let layoutChanged = layoutMode != parent.layoutMode
                || minimumColumnWidth != parent.minimumColumnWidth
            layoutMode = parent.layoutMode
            minimumColumnWidth = parent.minimumColumnWidth
            countText = parent.countText
            emptyText = parent.emptyText
            onOpen = parent.onOpen
            onOffline = parent.onOffline
            onVisibility = parent.onVisibility
            onFirstContent = parent.onFirstContent

            if layoutChanged {
                collectionView.setCollectionViewLayout(makeLayout(), animated: false)
            }

            // Defensive dedupe: Dictionary(uniqueKeysWithValues:) and
            // NSDiffableDataSource both trap on duplicate identifiers. Keep
            // first occurrence order while ensuring stable unique IDs.
            var seen = Set<String>()
            var uniqueItems: [BrowseCellModel] = []
            uniqueItems.reserveCapacity(parent.items.count)
            for item in parent.items where seen.insert(item.id).inserted {
                uniqueItems.append(item)
            }
            let ids = uniqueItems.map(\.id)
            modelsById = Dictionary(uniqueKeysWithValues: uniqueItems.map { ($0.id, $0) })
            // SwiftUI can re-run updateUIView on unrelated parent updates
            // (scroll/perf/pair state). Avoid rebuilding the diffable snapshot
            // when every model and layout input is unchanged.
            let needsApply = uniqueItems != appliedItems
                || appliedLayoutMode != layoutMode
                || appliedMinimumColumnWidth != minimumColumnWidth
                || layoutChanged
            if needsApply {
                appliedItems = uniqueItems
                appliedLayoutMode = layoutMode
                appliedMinimumColumnWidth = minimumColumnWidth
                var snapshot = NSDiffableDataSourceSnapshot<Section, String>()
                snapshot.appendSections([.main])
                snapshot.appendItems(ids, toSection: .main)
                dataSource?.apply(snapshot, animatingDifferences: false)

                let changedIDs = ids.filter { id in
                    guard let old = oldModels[id], let new = modelsById[id] else { return false }
                    return old != new
                }
                if !changedIDs.isEmpty, var current = dataSource?.snapshot() {
                    // changedIDs came from the ids just applied above, so every
                    // one exists in the snapshot. Filtering with
                    // current.itemIdentifiers.contains(_:) rebuilt the identifier
                    // array per item and was O(n^2) on layout-mode switches.
                    current.reconfigureItems(changedIDs)
                    dataSource?.apply(current, animatingDifferences: false)
                }
            }

            updateEmptyState(collectionView, itemCount: ids.count)
            updateVisibleHeader(collectionView)
            if !ids.isEmpty && !hasFiredFirstContent {
                hasFiredFirstContent = true
                onFirstContent?()
            }
        }

        private func updateEmptyState(_ collectionView: UICollectionView, itemCount: Int) {
            if emptyLabel == nil {
                let label = UILabel()
                label.font = .preferredFont(forTextStyle: .caption1)
                label.textColor = .secondaryLabel
                label.textAlignment = .center
                label.numberOfLines = 0
                emptyLabel = label
                collectionView.backgroundView = label
            }
            emptyLabel?.text = emptyText
            emptyLabel?.isHidden = itemCount != 0 || emptyText == nil
        }

        private func updateVisibleHeader(_ collectionView: UICollectionView) {
            collectionView.visibleSupplementaryViews(
                ofKind: UICollectionView.elementKindSectionHeader)
                .compactMap { $0 as? BrowseHeaderView }
                .forEach { $0.configure(countText) }
        }

        func makeLayout() -> UICollectionViewLayout {
            let mode = layoutMode
            let minimum = minimumColumnWidth
            return UICollectionViewCompositionalLayout { _, environment in
                let availableWidth = max(0, environment.container.effectiveContentSize.width - 16)
                let itemHeight: NSCollectionLayoutDimension
                let groupCount: Int
                switch mode {
                case .tile:
                    groupCount = BrowseModel.gridColumns(
                        isTileLayout: true,
                        minimum: minimum,
                        availableWidth: availableWidth)
                    itemHeight = .estimated(230)
                case .list:
                    groupCount = 1
                    itemHeight = .absolute(54)
                case .card:
                    groupCount = 1
                    itemHeight = .absolute(84)
                }

                let itemSize = NSCollectionLayoutSize(
                    widthDimension: .fractionalWidth(1 / CGFloat(groupCount)),
                    heightDimension: itemHeight)
                let item = NSCollectionLayoutItem(layoutSize: itemSize)
                let groupSize = NSCollectionLayoutSize(
                    widthDimension: .fractionalWidth(1),
                    heightDimension: itemHeight)
                let group = NSCollectionLayoutGroup.horizontal(
                    layoutSize: groupSize,
                    subitem: item,
                    count: groupCount)
                group.interItemSpacing = .fixed(8)
                let section = NSCollectionLayoutSection(group: group)
                section.interGroupSpacing = 8
                section.contentInsets = NSDirectionalEdgeInsets(
                    top: 0, leading: 8, bottom: 8, trailing: 8)
                let header = NSCollectionLayoutBoundarySupplementaryItem(
                    layoutSize: NSCollectionLayoutSize(
                        widthDimension: .fractionalWidth(1),
                        heightDimension: .absolute(24)),
                    elementKind: UICollectionView.elementKindSectionHeader,
                    alignment: .top)
                section.boundarySupplementaryItems = [header]
                return section
            }
        }

        // MARK: Prefetch / scroll instrumentation

        func collectionView(_ collectionView: UICollectionView,
                            prefetchItemsAt indexPaths: [IndexPath]) {
            guard let dataSource else { return }
            for indexPath in indexPaths {
                guard let id = dataSource.itemIdentifier(for: indexPath),
                      let url = modelsById[id]?.coverURL else { continue }
                RemoteImageLoader.shared.warm(url, purpose: .cover)
            }
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            if PerfRuntime.enabled {
                PerfMonitor.shared.noteScrollOffsetChanged()
            }
        }
    }
}

/// Scrolling count header (`N 件`) used by both browse and search surfaces.
final class BrowseHeaderView: UICollectionReusableView {
    static let reuseIdentifier = "BrowseHeaderView"

    private let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.font = .preferredFont(forTextStyle: .caption2)
        label.textColor = .secondaryLabel
        label.textAlignment = .right
        label.adjustsFontForContentSizeCategory = true
        addSubview(label)
        label.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            label.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    func configure(_ text: String) {
        label.text = text
    }
}
