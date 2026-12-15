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

    private func coverImageView(in cell: BrowseItemCell) -> UIImageView? {
        cell.contentView.subviews
            .compactMap { $0 as? UIImageView }
            .first { $0.contentMode == .scaleAspectFill }
    }

    private func browseModel(coverURL: URL) -> BrowseCellModel {
        BrowseCellModel(
            id: "folder|Series",
            path: "Series",
            kind: .folder,
            title: "Series",
            subtitle: nil,
            coverURL: coverURL,
            layoutRaw: AppConfig.LayoutMode.tile.rawValue,
            progress: 0,
            metadataText: nil,
            visibilityBadge: nil,
            visibilityHidden: false,
            showsVisibilityToggle: false,
            unavailable: false,
            showsOfflineButton: false,
            offlineStateRaw: OfflineStore.BtnState.idle.rawValue,
            offlineProgress: 0,
            offlineCached: 0,
            offlineTotal: 0,
            accessibilityLabel: "Series")
    }
}
