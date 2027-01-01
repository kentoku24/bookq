import BookqCore
import SwiftUI
import XCTest
@testable import Bookq

/// The browse grid's item identity and the signature that decides
/// whether a same-id update reconfigures the cell.
@MainActor
final class BrowseGridItemTests: XCTestCase {
    private func folder(_ name: String, _ children: [TreeNode] = [],
                        thumb: String? = nil, thumbs: [String]? = nil) -> TreeNode {
        TreeNode(name: name, type: "folder", children: children, thumb: thumb, thumbs: thumbs)
    }

    private func image(_ name: String) -> TreeNode { TreeNode(name: name, type: "image") }

    // MARK: Identity and signature

    /// A mixed folder lists a folder tile AND a self tile at one path —
    /// the ids must differ or the diffable snapshot would reject them.
    func testFolderAndSelfTileIdsAreNamespaced() {
        let node = folder("Mixed", [image("p.jpg"), folder("sub", [image("q.jpg")])])
        let a = BrowseGridItem(kind: .folder, path: "Mixed", node: node)
        let b = BrowseGridItem(kind: .selfTile, path: "Mixed", node: node)
        XCTAssertNotEqual(a.id, b.id)
        XCTAssertEqual(a.id, "folder|Mixed")
        XCTAssertEqual(b.id, "self|Mixed")
    }

    /// Unchanged content → equal signature (no reconfigure); anything the
    /// cell draws from the node changes it.
    func testSignatureTracksWhatTheCellDraws() throws {
        let base = folder("S", [folder("v1", [image("a.jpg")])], thumb: "v1/a.jpg")
        let same = BrowseGridItem(kind: .folder, path: "S", node: base).signature
        XCTAssertEqual(same, BrowseGridItem(kind: .folder, path: "S", node: base).signature)

        var newThumb = base
        newThumb.thumb = "v2/b.jpg"
        XCTAssertNotEqual(same, BrowseGridItem(kind: .folder, path: "S", node: newThumb).signature)

        var newChild = base
        newChild.children?.append(folder("v2", [image("b.jpg")]))
        XCTAssertNotEqual(same, BrowseGridItem(kind: .folder, path: "S", node: newChild).signature,
                          "a new volume changes the tile (multi-thumb, drill vs open)")

        let meta = try JSONDecoder().decode(ComicMetadata.self, from: Data("""
            {"folder_path": "S", "folder_name": "S", "title_jp": "", "title_en": "",
             "artist": ["A"], "tags": [], "source": "", "has_metadata": true,
             "total_pages": 0}
            """.utf8))
        XCTAssertNotEqual(same, BrowseGridItem(kind: .folder, path: "S", node: base,
                                               meta: meta).signature)
    }

    /// The verdict on a volume comes after its tile: the tile is drawn
    /// again, in place.
    func testTheBrokenMarkChangesTheSignature() {
        let node = TreeNode(name: "v2.zip", type: "folder", children: [], archive: true)
        let before = BrowseGridItem(kind: .folder, path: "S/v2.zip", node: node)
        let after = BrowseGridItem(kind: .folder, path: "S/v2.zip", node: node, isBroken: true)
        XCTAssertEqual(before.id, after.id)
        XCTAssertNotEqual(before.signature, after.signature)
    }
}
