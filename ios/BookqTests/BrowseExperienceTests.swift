import BookqCore
import UIKit
import XCTest
@testable import Bookq

@MainActor
final class BrowseExperienceTests: XCTestCase {
    private let nfc = "\u{30AC}"        // ガ
    private let nfd = "\u{30AB}\u{3099}" // カ + combining voiced mark

    private var tempDirs: [URL] = []

    override func tearDown() async throws {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs = []
        StubURLProtocol.reset()
    }

    private func tempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("browse-test-\(UUID().uuidString)",
                                    isDirectory: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeItem(path: String, visBadge: String? = nil) -> BrowseItem {
        BrowseItem(
            id: BrowsePathKey.stableID(prefix: "folder", path: path),
            kind: .folder, path: path, title: path, parentTitle: nil,
            coverURL: nil, progress: 0, metadataText: nil,
            unavailable: false, visBadge: visBadge, visToggle: true,
            visHidden: visBadge != nil, leaves: [path], showOffline: false)
    }

    private func labels(in view: UIView) -> [UILabel] {
        var out: [UILabel] = []
        if let label = view as? UILabel { out.append(label) }
        for sub in view.subviews { out += labels(in: sub) }
        return out
    }

    /// Review fix: a same-id reconfigure that turns a badge on must lay
    /// the badge out; previously setNeedsLayout only ran when the layout
    /// mode or item id changed, leaving the badge frame at zero.
    func testReconfigureLaysOutNewBadge() {
        let store = OfflineStore(apiProvider: { nil }, root: tempDir())
        let cell = BrowseCell(frame: CGRect(x: 0, y: 0, width: 120, height: 240))
        let configure: (BrowseItem) -> Void = { item in
            cell.configure(item: item, layout: .tile, coverPixelSize: 128,
                           offlineStore: store, onTap: { _ in },
                           onOffline: { _, _ in }, onVisibility: { _ in })
        }
        configure(makeItem(path: "a"))
        cell.layoutIfNeeded()

        configure(makeItem(path: "a", visBadge: "非表示"))
        cell.layoutIfNeeded()
        let badge = labels(in: cell).first { $0.text == "非表示" }
        XCTAssertNotNil(badge)
        XCTAssertGreaterThan(badge?.frame.width ?? 0, 0)
        XCTAssertGreaterThan(badge?.frame.height ?? 0, 0)
    }

    func testCollectionViewCancelsControlTouchesForScrolling() {
        let cv = BrowseCollectionUIView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480),
            collectionViewLayout: UICollectionViewFlowLayout())
        let button = UIButton(type: .custom)
        XCTAssertTrue(cv.touchesShouldCancel(in: button))
        XCTAssertTrue(cv.touchesShouldCancel(in: UILabel()))
    }

    /// Flooring item widths to the pixel grid keeps n columns inside the
    /// available width instead of dropping to n-1 at certain iPad sizes.
    func testItemWidthNeverOverflowsItsColumns() {
        for width in stride(from: 320.0, through: 1400.0, by: 7.0) {
            for scale in [2.0, 3.0] {
                let regular = width >= 700
                let cols = BrowseCellMetrics.columns(
                    layoutMode: .tile, width: width, regular: regular)
                let itemW = BrowseCellMetrics.itemWidth(
                    collectionWidth: width, layoutMode: .tile,
                    regular: regular, scale: scale)
                let used = CGFloat(cols) * itemW
                    + BrowseCellMetrics.spacing * CGFloat(max(cols - 1, 0))
                let available = width - BrowseCellMetrics.horizontalInset * 2
                XCTAssertLessThanOrEqual(
                    used, available + 0.0001,
                    "width=\(width) scale=\(scale) cols=\(cols) item=\(itemW)")
            }
        }
    }

    /// Self-tile cover stays the single `node.thumb` (main parity), not a
    /// sibling-folder sprite.
    func testSelfTileCoverUsesSingleThumb() {
        let api = BookqAPI(baseURL: URL(string: "https://x.test")!,
                           tokenProvider: { nil })
        let node = TreeNode(
            name: "mixed", type: "folder",
            children: [TreeNode(name: "1.png", type: "image")],
            thumb: "cover.jpg",
            thumbs: ["cover.jpg", "b.jpg", "c.jpg", "d.jpg"])
        let selfURL = BrowseItem.coverURL(
            path: "mixed", node: node, api: api, allowSprite: false)
        XCTAssertNotNil(selfURL)
        XCTAssertTrue(selfURL?.absoluteString.contains("/thumb/") == true)
        XCTAssertFalse(selfURL?.absoluteString.contains("thumb-sprite") == true)

        let folderURL = BrowseItem.coverURL(
            path: "mixed", node: node, api: api, allowSprite: true)
        XCTAssertTrue(folderURL?.absoluteString.contains("thumb-sprite") == true)
    }

    /// Browse item IDs are byte-exact for canonically equivalent folder
    /// names so diffable snapshots cannot silently drop one folder.
    func testBrowseItemIDsDistinguishCanonicalEquivalentFolders() async {
        let host = "browse-\(UUID().uuidString.prefix(8)).test"
        let tree: [[String: Any]] = [
            ["name": nfc, "type": "folder", "children": [
                ["name": "p1.png", "type": "image"]]],
            ["name": nfd, "type": "folder", "children": [
                ["name": "p1.png", "type": "image"]]],
        ]
        StubURLProtocol.handler = { _ in
            StubURLProtocol.json(["kind": "tree", "nodes": tree,
                                  "generation": 1])
        }
        let api = StubURLProtocol.api(host: host)
        let library = LibraryStore(api: api)
        await library.load()
        XCTAssertEqual(library.levelFolders(path: "").count, 2)

        let progress = ReadingProgressStore(
            scopeProvider: { "browse-test|\(UUID().uuidString)" })
        let visibility = VisibilityStore(
            apiProvider: { nil }, cacheDir: tempDir())
        let online = OnlineStatusStore(apiProvider: { nil })
        let items = library.levelFolders(path: "").compactMap { entry -> BrowseItem? in
            guard let node = library.node(at: entry.path) else { return nil }
            return BrowseItemBuilder.folderItem(
                path: entry.path, node: node, library: library,
                progress: progress, visibility: visibility,
                online: online, api: nil)
        }
        XCTAssertEqual(items.count, 2)
        XCTAssertNotEqual(items[0].id, items[1].id)
        XCTAssertEqual(Set(items.map(\.id)).count, 2)
        // Snapshot IDs must be ASCII / path-safe for diffable identifiers.
        XCTAssertFalse(items[0].id.contains("/"))
    }

    /// Actual UICollectionViewFlowLayout first-row count for the regular
    /// iPad widths where unrounded fractional item widths wrapped to 6
    /// columns. Uses the same metrics and spacing as BrowseCollectionView.
    func testFlowLayoutFitsAllColumnsAtRegularIPadWidths() {
        let item = makeItem(path: "item")
        for index in 0..<22 {
            let width = 1118 + CGFloat(index) * 7
            let expected = BrowseCellMetrics.columns(
                layoutMode: .tile, width: width, regular: true)
            for scale in [CGFloat(2), CGFloat(3)] {
                let size = BrowseCellMetrics.size(
                    for: item, layoutMode: .tile,
                    collectionWidth: width, regular: true, scale: scale)
                let count = firstRowItemCount(width: width, itemSize: size)
                XCTAssertEqual(
                    count, expected,
                    "width=\(width) scale=\(scale) item=\(size.width)")
            }
        }
    }

    private func firstRowItemCount(width: CGFloat, itemSize: CGSize) -> Int {
        let layout = UICollectionViewFlowLayout()
        layout.scrollDirection = .vertical
        layout.minimumInteritemSpacing = BrowseCellMetrics.spacing
        layout.minimumLineSpacing = BrowseCellMetrics.spacing
        layout.sectionInset = UIEdgeInsets(
            top: 8, left: BrowseCellMetrics.horizontalInset,
            bottom: 32, right: BrowseCellMetrics.horizontalInset)
        layout.itemSize = itemSize
        let cv = UICollectionView(
            frame: CGRect(x: 0, y: 0, width: width, height: 1200),
            collectionViewLayout: layout)
        cv.register(UICollectionViewCell.self,
                    forCellWithReuseIdentifier: "cell")
        let dataSource = FixedCountDataSource(count: 40)
        cv.dataSource = dataSource
        cv.reloadData()
        cv.layoutIfNeeded()
        layout.prepare()
        let attrs = layout.layoutAttributesForElements(
            in: CGRect(x: 0, y: 0, width: width, height: 1200)) ?? []
        let cells = attrs.filter { $0.representedElementCategory == .cell }
        guard let firstY = cells.map(\.frame.minY).min() else { return 0 }
        defer { _ = dataSource }
        return cells.filter { abs($0.frame.minY - firstY) < 0.01 }.count
    }
}

private final class FixedCountDataSource: NSObject, UICollectionViewDataSource {
    let count: Int
    init(count: Int) { self.count = count }
    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { count }
    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        collectionView.dequeueReusableCell(withReuseIdentifier: "cell", for: indexPath)
    }
}
