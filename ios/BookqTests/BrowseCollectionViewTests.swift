import SwiftUI
import UIKit
import XCTest
@testable import Bookq

@MainActor
final class BrowseCollectionViewTests: XCTestCase {
    private func model(progress: Double) -> BrowseCellModel {
        BrowseCellModel(
            id: "folder|key", path: "folder", kind: .folder,
            title: "Folder", subtitle: nil, coverURL: nil, layoutRaw: "tile",
            progress: progress, metadataText: nil, visibilityBadge: nil,
            visibilityHidden: false, showsVisibilityToggle: false,
            unavailable: false, showsOfflineButton: false,
            offlineStateRaw: "idle", offlineProgress: 0,
            offlineCached: 0, offlineTotal: 0, accessibilityLabel: "Folder")
    }

    private func browseView(items: [BrowseCellModel]) -> BrowseCollectionView {
        BrowseCollectionView(
            items: items, layoutMode: .tile, minimumColumnWidth: 110,
            countText: "\(items.count) 件", emptyText: nil,
            onOpen: { _ in }, onOffline: { _ in }, onVisibility: { _ in })
    }

    private func firstCollectionView(in view: UIView) -> UICollectionView? {
        if let collection = view as? UICollectionView { return collection }
        for sub in view.subviews {
            if let found = firstCollectionView(in: sub) { return found }
        }
        return nil
    }

    func testProgressUpdateReconfiguresSameCellInstance() async throws {
        let host = UIHostingController(rootView: browseView(items: [model(progress: 0)]))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        var collection: UICollectionView?
        var cell: UICollectionViewCell?
        for _ in 0..<100 {
            host.view.frame = window.bounds
            host.view.layoutIfNeeded()
            collection = firstCollectionView(in: host.view)
            cell = collection?.cellForItem(at: IndexPath(item: 0, section: 0))
            if cell != nil { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        let initialCell = try XCTUnwrap(cell)
        XCTAssertTrue(initialCell is BrowseItemCell)

        host.rootView = browseView(items: [model(progress: 0.75)])
        for _ in 0..<100 {
            host.view.layoutIfNeeded()
            cell = collection?.cellForItem(at: IndexPath(item: 0, section: 0))
            if let browse = cell as? BrowseItemCell,
               browse.accessibilityValue == nil {
                // progress-only update does not change accessibilityValue
            }
            if cell === initialCell { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        let updatedCell = try XCTUnwrap(collection?.cellForItem(at: IndexPath(item: 0, section: 0)))
        XCTAssertTrue(updatedCell === initialCell,
                      "progress-only update must reconfigure the existing cell, not dequeue a new one")
    }
}
