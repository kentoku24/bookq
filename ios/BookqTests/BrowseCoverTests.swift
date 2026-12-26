import BookqCore
import SwiftUI
import XCTest
@testable import Bookq

/// The single cover request assembly (`BrowseCover`) shared by the browse
/// cells and the grid's cover prefetch.
@MainActor
final class BrowseCoverTests: XCTestCase {
    private func folder(_ name: String, _ children: [TreeNode] = [],
                        thumb: String? = nil, thumbs: [String]? = nil) -> TreeNode {
        TreeNode(name: name, type: "folder", children: children, thumb: thumb, thumbs: thumbs)
    }

    private func image(_ name: String) -> TreeNode { TreeNode(name: name, type: "image") }

    func testCoverSizePerLayout() {
        XCTAssertEqual(BrowseCover.coverSize(layout: .tile, cellWidth: 110),
                       CGSize(width: 110, height: 165))
        XCTAssertEqual(BrowseCover.coverSize(layout: .list, cellWidth: 358),
                       CGSize(width: 52 * Theme.coverAspect, height: 52))
        XCTAssertEqual(BrowseCover.coverSize(layout: .card, cellWidth: 358),
                       CGSize(width: 84 * Theme.coverAspect, height: 84))
    }

    func testThumbWidthBucketFollowsCoverPixels() {
        // 110 pt × 3 = 330 px → 400; a 52 pt list thumb (34.7 pt wide) → 200.
        XCTAssertEqual(BrowseCover.thumbWidth(layout: .tile, cellWidth: 110, scale: 3), 400)
        XCTAssertEqual(BrowseCover.thumbWidth(layout: .list, cellWidth: 358, scale: 3), 200)
        XCTAssertEqual(BrowseCover.thumbWidth(layout: .tile, cellWidth: 300, scale: 3), 800)
    }

    func testFolderCoverUsesSpriteForTwoOrMoreThumbs() {
        let api = StubURLProtocol.api(host: "cover.test")
        let sprite = BrowseCover.folderURL(
            path: "S", node: folder("S", thumbs: ["v1/a.jpg", "v2/b.jpg"]),
            api: api, thumbWidth: 400)
        XCTAssertEqual(sprite?.path, "/api/v1/thumb-sprite")
        let single = BrowseCover.folderURL(
            path: "S", node: folder("S", thumb: "v1/a.jpg"), api: api, thumbWidth: 400)
        XCTAssertEqual(single, api.thumbURL(folder: "S", name: "v1/a.jpg", w: 400))
        XCTAssertNil(BrowseCover.folderURL(path: "S", node: folder("S"), api: api,
                                           thumbWidth: 400))
        XCTAssertNil(BrowseCover.folderURL(path: "S", node: folder("S", thumb: "x.jpg"),
                                           api: nil, thumbWidth: 400))
    }

    /// The root loose-image tile has no folder thumb — its first image
    /// child stands in.
    func testSelfCoverFallsBackToFirstImageChild() {
        let api = StubURLProtocol.api(host: "cover.test")
        let node = folder("", [folder("sub"), image("p01.jpg"), image("p02.jpg")])
        XCTAssertEqual(BrowseCover.selfURL(path: "", node: node, api: api, thumbWidth: 200),
                       api.thumbURL(folder: "", name: "p01.jpg", w: 200))
    }

    /// The prefetch builds its request with the very function the cover
    /// view uses with its `decodeSize`: same URL, size and scale → the
    /// same `ImageRequest`, so the prefetched decode is the cell's hit.
    func testPrefetchRequestIsTheCellRequest() throws {
        let api = StubURLProtocol.api(host: "cover-\(UUID().uuidString.prefix(6)).test")
        let width: CGFloat = 117
        let scale: CGFloat = 3
        let size = BrowseCover.coverSize(layout: .tile, cellWidth: width)
        let url = try XCTUnwrap(BrowseCover.folderURL(
            path: "S", node: folder("S", thumb: "a.jpg"), api: api,
            thumbWidth: BrowseCover.thumbWidth(layout: .tile, cellWidth: width, scale: scale)))
        let prefetch = BrowseCover.request(url: url, coverSize: size, scale: scale)
        let cell = RemoteImageView.imageRequest(
            for: url, layoutSize: size, displayScale: scale, contentMode: .fill,
            resolutionScale: 1, aspectRatio: ImagePipeline.shared.aspectRatio(for: url))
        XCTAssertNotNil(prefetch)
        XCTAssertEqual(prefetch, cell)
        // Aspect-fill with no recorded ratio decodes a square of the long
        // side (175.5 pt × 3 = 526.5 px → quantized to 544), which covers
        // any page shape.
        XCTAssertEqual(prefetch?.target, .fit(width: 544, height: 544))
    }
}
