import XCTest
@testable import Bookq

/// UIKit browse-cell image continuity. Diffable reloads often carry only
/// progress/offline state changes; the immutable cover pixels already on
/// screen must survive those reloads even when the decoded memory cache was
/// evicted and the pipeline can only restore them asynchronously from disk.
@MainActor
final class BrowseItemCellTests: XCTestCase {
    private let png = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAIAAAD8GO2jAAAAOUlEQVR4nO3RQQ0AQAjEwOXU4D8IPAnlw68jYElKTXcuvdP1eGDBHyATIRMhEyETIRMhEyETIROFfN/nAUTFOdz1AAAAAElFTkSuQmCC")!

    func testSameCoverReloadKeepsImageWhenMemoryIsColdButDiskWarm() async {
        let url = URL(string: "https://x.example/thumb/\(UUID().uuidString)/cover.png?w=400")!
        let png = self.png
        let loader = RemoteImageLoader.shared
        loader.fetcher = { _ in png }
        defer {
            loader.clear()
            loader.fetcher = nil
        }
        let seeded = await loader.load(url, purpose: .cover)
        XCTAssertNotNil(seeded)

        let cell = BrowseItemCell(frame: CGRect(x: 0, y: 0, width: 120, height: 230))
        let model = browseModel(coverURL: url)
        cell.configure(model: model, onOpen: {}, onOffline: {}, onVisibility: {})
        let cover = try! XCTUnwrap(coverImageView(in: cell))
        let firstImage = try! XCTUnwrap(cover.image)

        // Simulate memory pressure evicting the decoded cover while the
        // compressed-byte disk cache remains warm. A same-cell model reload
        // must not drop the already-visible pixels for even one frame.
        loader.clear()
        var changed = model
        changed.progress = 0.5
        cell.configure(model: changed, onOpen: {}, onOffline: {}, onVisibility: {})

        XCTAssertEqual(cover.image, firstImage)
    }

    func testTileSelfBadgeDoesNotOverlapOfflineControl() {
        let cell = BrowseItemCell(frame: CGRect(x: 0, y: 0, width: 120, height: 230))
        let model = browseModel(
            coverURL: nil,
            kind: .selfTile,
            layout: .tile,
            showsOfflineButton: true)
        cell.configure(model: model, onOpen: {}, onOffline: {}, onVisibility: {})
        cell.layoutIfNeeded()

        let book = try! XCTUnwrap(child(named: "bookBadgeView", in: cell, as: UIImageView.self))
        let offline = try! XCTUnwrap(child(named: "offlineButton", in: cell, as: UIButton.self))
        XCTAssertFalse(book.isHidden)
        XCTAssertFalse(offline.isHidden)
        XCTAssertFalse(
            book.frame.intersects(offline.frame),
            "book badge \(book.frame) must not overlap offline control \(offline.frame)")
    }

    func testListOfflineControlDoesNotOverlapTrailingIcon() {
        let cell = BrowseItemCell(frame: CGRect(x: 0, y: 0, width: 300, height: 54))
        let model = browseModel(
            coverURL: nil,
            kind: .folder,
            layout: .list,
            showsOfflineButton: true)
        cell.configure(model: model, onOpen: {}, onOffline: {}, onVisibility: {})
        cell.layoutIfNeeded()

        let offline = try! XCTUnwrap(child(named: "offlineButton", in: cell, as: UIButton.self))
        let trailing = try! XCTUnwrap(child(named: "trailingIconView", in: cell, as: UIImageView.self))
        XCTAssertFalse(offline.isHidden)
        XCTAssertFalse(trailing.isHidden)
        XCTAssertFalse(
            offline.frame.intersects(trailing.frame),
            "offline control \(offline.frame) must not overlap trailing icon \(trailing.frame)")
    }

    func testListVisibilityControlDoesNotOverlapTrailingIcon() {
        let cell = BrowseItemCell(frame: CGRect(x: 0, y: 0, width: 300, height: 54))
        var model = browseModel(
            coverURL: nil,
            kind: .folder,
            layout: .list,
            showsOfflineButton: true)
        model.showsVisibilityToggle = true
        cell.configure(model: model, onOpen: {}, onOffline: {}, onVisibility: {})
        cell.layoutIfNeeded()

        let visibility = try! XCTUnwrap(child(named: "visibilityButton", in: cell, as: UIButton.self))
        let trailing = try! XCTUnwrap(child(named: "trailingIconView", in: cell, as: UIImageView.self))
        XCTAssertFalse(visibility.isHidden)
        XCTAssertFalse(
            visibility.frame.intersects(trailing.frame),
            "visibility control \(visibility.frame) must not overlap trailing icon \(trailing.frame)")
        let textStack = try! XCTUnwrap(child(named: "textStack", in: cell, as: UIStackView.self))
        XCTAssertFalse(
            textStack.frame.intersects(visibility.frame),
            "text stack \(textStack.frame) must not run underneath visibility control \(visibility.frame)")
    }

    func testProgressOnlyReconfigureKeepsLayoutConstraints() {
        let cell = BrowseItemCell(frame: CGRect(x: 0, y: 0, width: 120, height: 230))
        let model = browseModel(coverURL: nil, layout: .tile)
        cell.configure(model: model, onOpen: {}, onOffline: {}, onVisibility: {})
        let before = cell.contentView.constraints.map(ObjectIdentifier.init)

        var progressOnly = model
        progressOnly.progress = 0.6
        cell.configure(model: progressOnly, onOpen: {}, onOffline: {}, onVisibility: {})

        XCTAssertEqual(cell.contentView.constraints.map(ObjectIdentifier.init), before,
                       "progress-only update must not deactivate/rebuild mode constraints")

        var layoutChanged = progressOnly
        layoutChanged.layoutRaw = AppConfig.LayoutMode.list.rawValue
        cell.configure(model: layoutChanged, onOpen: {}, onOffline: {}, onVisibility: {})
        XCTAssertNotEqual(cell.contentView.constraints.map(ObjectIdentifier.init), before,
                          "layout-mode change must rebuild mode constraints")
    }

    func testCollectionSurfaceCancelsTouchesDuringScroll() {
        let surface = BrowseCollectionSurface(
            frame: .zero, collectionViewLayout: UICollectionViewFlowLayout())
        XCTAssertTrue(surface.touchesShouldCancel(in: UIView()))
    }

    private func coverImageView(in cell: BrowseItemCell) -> UIImageView? {
        cell.contentView.subviews
            .compactMap { $0 as? UIImageView }
            .first { $0.contentMode == .scaleAspectFill }
    }

    private func child<T>(named name: String, in cell: BrowseItemCell, as type: T.Type) -> T? {
        Mirror(reflecting: cell).children.first { $0.label == name }?.value as? T
    }

    private func browseModel(
        coverURL: URL?,
        kind: BrowseCellModel.Kind = .folder,
        layout: AppConfig.LayoutMode = .tile,
        showsOfflineButton: Bool = false
    ) -> BrowseCellModel {
        BrowseCellModel(
            id: "folder|Series",
            path: "Series",
            kind: kind,
            title: "Series",
            subtitle: nil,
            coverURL: coverURL,
            layoutRaw: layout.rawValue,
            progress: 0,
            metadataText: nil,
            visibilityBadge: nil,
            visibilityHidden: false,
            showsVisibilityToggle: false,
            unavailable: false,
            showsOfflineButton: showsOfflineButton,
            offlineStateRaw: OfflineStore.BtnState.idle.rawValue,
            offlineProgress: 0,
            offlineCached: 0,
            offlineTotal: 0,
            accessibilityLabel: "Series")
    }
}
