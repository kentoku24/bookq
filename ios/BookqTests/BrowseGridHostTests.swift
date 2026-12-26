import BookqCore
import SwiftUI
import UIKit
import XCTest
@testable import Bookq

/// The browse grid hosted in a real window: cells survive updates (no
/// reload, no rebuild) and the root's scroll position comes back by item
/// id after the grid is torn down and recreated (search open → closed).
@MainActor
final class BrowseGridHostTests: XCTestCase {
    private var window: UIWindow?
    private var host: UIHostingController<AnyView>?

    override func setUp() async throws {
        // A server URL left in the shared defaults would give AppModel a
        // live API and a background boot (see AppModelTests).
        UserDefaults.standard.removeObject(forKey: "serverURL")
        StubURLProtocol.reset()
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        host = nil
        UserDefaults.standard.removeObject(forKey: "serverURL")
        StubURLProtocol.reset()
    }

    private func items(_ names: [String], thumb: String? = nil) -> [BrowseGridItem] {
        names.map {
            BrowseGridItem(kind: .folder, path: $0, node: TreeNode(
                name: $0, type: "folder",
                children: [TreeNode(name: "p.jpg", type: "image")], thumb: thumb))
        }
    }

    private func grid(_ items: [BrowseGridItem], model: AppModel,
                      library: LibraryStore) -> AnyView {
        AnyView(BrowseGrid<EmptyView>(
            header: nil,
            sections: [BrowseGridSection(id: "level", items: items)],
            layout: .tile,
            library: library,
            env: BrowseCellEnvironment(model: model, progress: model.progress,
                                       offline: model.offline,
                                       visibility: model.visibility,
                                       online: model.online),
            onFolderTap: { _ in },
            scrollMemoryLevel: ""))
    }

    private func show(_ view: AnyView) {
        if let host {
            host.rootView = view
        } else {
            let host = UIHostingController(rootView: view)
            // A window in the host app's scene: a scene-less window never
            // gets the display cycle that commits SwiftUI's view removals.
            let scene = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }.first
            let window = scene.map { UIWindow(windowScene: $0) }
                ?? UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            window.rootViewController = host
            window.makeKeyAndVisible()
            self.host = host
            self.window = window
        }
    }

    /// Lets SwiftUI update, UIKit lay out and the hosted cells size.
    private func settle() async throws {
        for _ in 0..<6 {
            host?.view.layoutIfNeeded()
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    /// Polls `condition` while SwiftUI and UIKit catch up (a parallel test
    /// clone can take noticeably longer to commit a view removal).
    private func waitUntil(timeout: TimeInterval = 5,
                           _ condition: () -> Bool) async throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            host?.view.layoutIfNeeded()
            if condition() { return true }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        return condition()
    }

    private func grids() -> [BrowseCollectionView] {
        func find(_ view: UIView) -> [BrowseCollectionView] {
            if let cv = view as? BrowseCollectionView { return [cv] }
            return view.subviews.flatMap(find)
        }
        return host.map { find($0.view) } ?? []
    }

    private func collectionView() throws -> BrowseCollectionView {
        try XCTUnwrap(grids().last, "grid not in the window")
    }

    /// Distance of item `index`'s top edge from the viewport top.
    private func distance(of index: Int, in cv: UICollectionView) -> CGFloat? {
        cv.layoutAttributesForItem(at: IndexPath(item: index, section: 0))
            .map { $0.frame.minY - (cv.contentOffset.y + cv.adjustedContentInset.top) }
    }

    /// Topmost visible item and its top edge's distance from the viewport top.
    private func topItem(_ cv: UICollectionView) -> (index: Int, distance: CGFloat)? {
        let top = cv.contentOffset.y + cv.adjustedContentInset.top
        return cv.indexPathsForVisibleItems
            .compactMap { ip -> (Int, CGFloat, CGFloat)? in
                guard let f = cv.layoutAttributesForItem(at: ip)?.frame,
                      f.maxY > top else { return nil }
                return (ip.item, f.minY, f.minY - top)
            }
            .min { ($0.1, $0.0) < ($1.1, $1.0) }
            .map { ($0.0, $0.2) }
    }

    private func store() -> LibraryStore {
        LibraryStore(api: StubURLProtocol.api(host: "grid-\(UUID().uuidString.prefix(8)).test"))
    }

    /// What the first tile shows, as pixels. `drawHierarchy` goes through
    /// the render server, so SwiftUI's saturation/opacity are in it.
    private func firstTileLook(_ cv: UICollectionView) -> Data? {
        guard let cell = cv.cellForItem(at: IndexPath(item: 0, section: 0)),
              cell.bounds.width > 0, cell.bounds.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(bounds: cell.bounds, format: format).image { _ in
            _ = cell.drawHierarchy(in: cell.bounds, afterScreenUpdates: true)
        }
        return image.pngData()
    }

    /// Covers the grid with a full-screen presentation: UIKit takes the
    /// presenter's views out of the window, as under the reader's cover
    /// or a level pushed on top.
    private func cover(_ cv: UIView) async throws -> UIViewController {
        let host = try XCTUnwrap(host)
        let vc = UIViewController()
        vc.modalPresentationStyle = .fullScreen
        await withCheckedContinuation { done in
            host.present(vc, animated: false) { done.resume() }
        }
        let away = try await waitUntil { cv.window == nil }
        XCTAssertTrue(away, "the covered grid left the window")
        return vc
    }

    private func uncover(_ vc: UIViewController, _ cv: UIView) async throws {
        await withCheckedContinuation { done in
            vc.dismiss(animated: false) { done.resume() }
        }
        let back = try await waitUntil { cv.window != nil }
        XCTAssertTrue(back, "the grid came back to the window")
    }

    /// Same ids with changed content → the SAME cell object is
    /// reconfigured; an insertion moves the surviving cell, it is not
    /// rebuilt. (The SwiftUI grid recreated everything via `.id(items)`.)
    func testUpdatesKeepCellsInPlace() async throws {
        let model = AppModel()
        let library = store()
        let names = ["A", "B", "C", "D", "E", "F"]
        show(grid(items(names), model: model, library: library))
        try await settle()
        let cv = try collectionView()
        let cellA = try XCTUnwrap(cv.cellForItem(at: IndexPath(item: 0, section: 0)))

        show(grid(items(names, thumb: "p.jpg"), model: model, library: library))
        try await settle()
        XCTAssertTrue(cv.cellForItem(at: IndexPath(item: 0, section: 0)) === cellA,
                      "a changed item is reconfigured in place, not reloaded")

        show(grid(items(["0"] + names, thumb: "p.jpg"), model: model, library: library))
        try await settle()
        XCTAssertTrue(try collectionView() === cv, "the collection view itself is kept")
        XCTAssertTrue(cv.cellForItem(at: IndexPath(item: 1, section: 0)) === cellA,
                      "an insertion moves the surviving cell")
    }

    /// The root grid is torn down while search is up and recreated after;
    /// meanwhile a row of works was added at the front. The item that was
    /// at the top comes back at the same distance from the viewport top —
    /// found by id, so the offset moves by that row (a stored offset or
    /// position number would show other works).
    func testRootPositionRestoredByIdAfterRecreate() async throws {
        let model = AppModel()
        let library = store()
        let names = (1...60).map { String(format: "Work %02d", $0) }
        show(grid(items(names), model: model, library: library))
        try await settle()
        let cv = try collectionView()
        cv.setContentOffset(CGPoint(x: 0, y: 1500), animated: false)
        try await settle()
        let before = try XCTUnwrap(topItem(cv))
        XCTAssertGreaterThan(before.index, 3, "scrolled past the first rows")
        let offsetBefore = cv.contentOffset.y

        // Search replaces the root grid …
        show(AnyView(Color.clear))
        let left = try await waitUntil { grids().isEmpty }
        XCTAssertTrue(left, "the grid left the window")
        XCTAssertNotNil(model.browseAnchor(level: ""), "dismantle saved the position")

        // … and while it was away, a row of works arrived at the front
        // (3 columns at this width).
        let added = ["Aaa 1", "Aaa 2", "Aaa 3"]
        show(grid(items(added + names), model: model, library: library))
        let appeared = try await waitUntil { grids().contains { $0 !== cv } }
        XCTAssertTrue(appeared, "a new grid")
        let restored = try collectionView()
        let moved = before.index + added.count
        _ = try await waitUntil {
            distance(of: moved, in: restored).map { abs($0 - before.distance) <= 1 } ?? false
        }
        let after = try XCTUnwrap(distance(of: moved, in: restored))
        XCTAssertEqual(after, before.distance, accuracy: 1,
                       "\(names[before.index]) is back where it was")
        XCTAssertGreaterThan(restored.contentOffset.y, offsetBefore + 100,
                             "restored by id, not by the old offset")
    }

    /// Scrolling hands the pipeline the covers of the rows just past the
    /// visible ones — nearest first, none of them on screen — each built
    /// by `BrowseCover` with the cell's own geometry and scale, i.e. the
    /// request the cell will make when it scrolls in.
    func testScrollPrefetchesCoversOfTheNextRows() async throws {
        let model = AppModel()
        let library = store()
        let api = StubURLProtocol.api(host: "prefetch.test")
        let names = (1...60).map { String(format: "Work %02d", $0) }
        let list = items(names, thumb: "p.jpg")
        show(AnyView(BrowseGrid<EmptyView>(
            header: nil, sections: [BrowseGridSection(id: "level", items: list)],
            layout: .tile, library: library,
            env: BrowseCellEnvironment(model: model, progress: model.progress,
                                       offline: model.offline, visibility: model.visibility,
                                       online: model.online, api: api),
            onFolderTap: { _ in })))
        try await settle()
        let cv = try collectionView()
        let coordinator = try XCTUnwrap(cv.delegate as? BrowseGridCoordinator)
        var sets: [[ImageRequest]] = []
        coordinator.prefetchSink = { sets.append($0) }

        cv.setContentOffset(CGPoint(x: 0, y: 800), animated: false)
        try await settle()
        let requests = try XCTUnwrap(sets.last, "no prefetch after scrolling")
        let visible = Set(cv.indexPathsForVisibleItems.map(\.item))
        let last = try XCTUnwrap(visible.max())
        let cellWidth = try XCTUnwrap(cv.cellForItem(at: IndexPath(item: last, section: 0)))
            .bounds.width
        let scale = cv.traitCollection.displayScale
        func expected(_ i: Int) -> ImageRequest? {
            let url = BrowseCover.folderURL(
                path: list[i].path, node: list[i].node, api: api,
                thumbWidth: BrowseCover.thumbWidth(layout: .tile, cellWidth: cellWidth,
                                                   scale: scale))
            return url.flatMap {
                BrowseCover.request(url: $0, coverSize: BrowseCover.coverSize(
                    layout: .tile, cellWidth: cellWidth), scale: scale)
            }
        }
        XCTAssertEqual(requests.first, expected(last + 1), "nearest next cover first")
        XCTAssertGreaterThanOrEqual(requests.count, 3 * 3, "at least three rows ahead")
        let visibleRequests = Set(visible.compactMap(expected))
        XCTAssertTrue(requests.allSatisfy { !visibleRequests.contains($0) },
                      "covers on screen are the cells' own loads, not prefetch")
        XCTAssertTrue(requests.allSatisfy { r in (0..<list.count).contains { expected($0) == r } })
    }

    /// Connectivity drops while a level is on screen: the visible episode
    /// tile turns grey with the オフライン badge in place, and back when it
    /// recovers. Nothing else publishes on that change (the library store
    /// only stops its poll), so the cell must observe the connectivity
    /// store itself — the grid does not reconfigure an unchanged item.
    func testVisibleTilesFollowConnectivity() async throws {
        let model = AppModel()
        let library = store()
        library.offline = model.offline
        library.online = model.online
        let view = grid(items(["A", "B", "C"]), model: model, library: library)

        // Reference looks, each from a freshly configured cell. The store
        // starts offline (no download for "A": grey).
        XCTAssertFalse(model.online.isOnline)
        show(view)
        try await settle()
        let offlineLook = try XCTUnwrap(firstTileLook(try collectionView()))
        show(AnyView(Color.clear))
        let left = try await waitUntil { grids().isEmpty }
        XCTAssertTrue(left, "the grid left the window")
        model.online.reportSuccess()
        show(view)
        _ = try await waitUntil { !grids().isEmpty }
        try await settle()
        let cv = try collectionView()
        let onlineLook = try XCTUnwrap(firstTileLook(cv))
        XCTAssertNotEqual(onlineLook, offlineLook, "online tiles are not greyed")
        let cell = try XCTUnwrap(cv.cellForItem(at: IndexPath(item: 0, section: 0)))

        // Online → connecting (the offline presentation, spec §6).
        model.online.reportFail()
        XCTAssertFalse(model.online.isOnline)
        let greyed = try await waitUntil { firstTileLook(cv) == offlineLook }
        XCTAssertTrue(greyed, "the visible tile turns grey + オフライン in place")
        XCTAssertTrue(cv.cellForItem(at: IndexPath(item: 0, section: 0)) === cell,
                      "redrawn by the cell itself, not replaced")

        model.online.reportSuccess()
        let restored = try await waitUntil { firstTileLook(cv) == onlineLook }
        XCTAssertTrue(restored, "back to the online look when connectivity returns")
    }

    /// The pipeline holds ONE prefetch set, which the reader's pages or a
    /// pushed level's grid replace while this grid is covered. Once it is
    /// uncovered and the reader is gone — whichever comes last — the grid
    /// sends its range again although the range has not moved.
    func testPrefetchResentWhenUncoveredAndReaderClosed() async throws {
        let model = AppModel()
        let library = store()
        let api = StubURLProtocol.api(host: "prefetch-again.test")
        let list = items((1...60).map { String(format: "Work %02d", $0) }, thumb: "p.jpg")
        show(AnyView(BrowseGrid<EmptyView>(
            header: nil, sections: [BrowseGridSection(id: "level", items: list)],
            layout: .tile, library: library,
            env: BrowseCellEnvironment(model: model, progress: model.progress,
                                       offline: model.offline, visibility: model.visibility,
                                       online: model.online, api: api),
            onFolderTap: { _ in })))
        try await settle()
        let cv = try collectionView()
        let coordinator = try XCTUnwrap(cv.delegate as? BrowseGridCoordinator)
        var sets: [[ImageRequest]] = []
        coordinator.prefetchSink = { sets.append($0) }
        cv.setContentOffset(CGPoint(x: 0, y: 800), animated: false)
        try await settle()
        let range = try XCTUnwrap(sets.last, "no prefetch after scrolling")
        XCTAssertFalse(range.isEmpty)

        // A pushed level's grid took the set while this one was covered.
        sets.removeAll()
        let level = try await cover(cv)
        try await uncover(level, cv)
        try await settle()
        XCTAssertEqual(sets.last, range, "uncovered: the same range is sent again")

        // The reader: uncovered while it still reports itself presented
        // (the cover's dismissal and the on/off report are not ordered).
        sets.removeAll()
        model.setReaderPresented(true)
        let reader = try await cover(cv)
        try await uncover(reader, cv)
        try await settle()
        XCTAssertTrue(sets.isEmpty, "nothing while the reader still owns the set")
        model.setReaderPresented(false)
        try await settle()
        XCTAssertEqual(sets.last, range, "reader closed: the range again")

        // Reported closed first, uncovered after.
        sets.removeAll()
        model.setReaderPresented(true)
        let again = try await cover(cv)
        model.setReaderPresented(false)
        try await settle()
        XCTAssertTrue(sets.isEmpty, "covered: nothing")
        try await uncover(again, cv)
        try await settle()
        XCTAssertEqual(sets.last, range, "uncovered after the close: the range again")
    }

    /// Opt-in perf monitor: every tile that appears opens a span for its
    /// cover (the cell's own request, as `BrowseCover` builds it); a cover
    /// that lands closes it at the next frame; a cell scrolled away first
    /// is dropped as hidden instead of leaving the numbers silently.
    func testCoverSpansFollowTheCellsOnScreen() async throws {
        let monitor = PerfMonitor()
        PerfMonitor.shared = monitor
        defer { PerfMonitor.shared = nil }
        let model = AppModel()
        let library = store()
        let api = StubURLProtocol.api(host: "perf-cover.test")
        let names = (1...60).map { String(format: "Work %02d", $0) }
        let list = items(names, thumb: "p.jpg")
        show(AnyView(BrowseGrid<EmptyView>(
            header: nil, sections: [BrowseGridSection(id: "level", items: list)],
            layout: .tile, library: library,
            env: BrowseCellEnvironment(model: model, progress: model.progress,
                                       offline: model.offline, visibility: model.visibility,
                                       online: model.online, api: api),
            onFolderTap: { _ in })))
        try await settle()
        let cv = try collectionView()
        /// The tiles the layout has on screen. `indexPathsForVisibleItems`
        /// also names cells UIKit has made ahead, rows below the screen: they
        /// are not displayed, so nothing is timed.
        func onScreen() -> [Int] {
            (cv.collectionViewLayout.layoutAttributesForElements(in: cv.bounds) ?? [])
                .filter { $0.representedElementCategory == .cell && $0.frame.intersects(cv.bounds) }
                .map(\.indexPath.item).sorted()
        }
        let first = try XCTUnwrap(onScreen().first)
        let cellWidth = try XCTUnwrap(cv.cellForItem(at: IndexPath(item: first, section: 0)))
            .bounds.width
        func cover(_ i: Int) -> URL? {
            BrowseCover.folderURL(path: list[i].path, node: list[i].node, api: api,
                                  thumbWidth: BrowseCover.thumbWidth(
                                      layout: .tile, cellWidth: cellWidth,
                                      scale: cv.traitCollection.displayScale))
        }
        // The shared pipeline has no server in unit tests: nothing lands
        // by itself, every visible tile is still waiting.
        func untimed() -> [Int] {
            onScreen().filter { i in
                guard let url = cover(i) else { return true }
                return !monitor.recorder.isAwaiting(.coverShown, key: url.absoluteString)
            }
        }
        _ = try await waitUntil { untimed().isEmpty }
        XCTAssertEqual(untimed(), [], "tiles on screen that are not timed")
        let visible = onScreen()
        XCTAssertGreaterThan(visible.count, 6, "the screen is full of tiles")

        monitor.coverShown(try XCTUnwrap(cover(first)))
        let now = CACurrentMediaTime()
        monitor.tick(timestamp: now, targetTimestamp: now + 1.0 / 120)
        XCTAssertEqual(monitor.recorder.summary(.coverShown, variant: .cold).count, 1)

        cv.setContentOffset(CGPoint(x: 0, y: 4000), animated: false)
        try await settle()
        XCTAssertGreaterThanOrEqual(monitor.recorder.dropped(.coverShown)[.hidden] ?? 0,
                                    visible.count - 1, "scrolled-away tiles are counted as dropped")
    }

    /// Another account's library never inherits the position.
    func testAnchorDroppedOnScopeChange() {
        let model = AppModel()
        model.saveBrowseAnchor(BrowseScrollAnchor(entries: [.init(id: "x", top: 0)]),
                               level: "")
        XCTAssertNotNil(model.browseAnchor(level: ""))
        model.logout()
        XCTAssertNil(model.browseAnchor(level: ""))
    }
}
