import XCTest
@testable import BookqCore

final class BrowseIndexTests: XCTestCase {
    private func image(_ name: String) -> TreeNode {
        TreeNode(name: name, type: "image")
    }

    private func folder(_ name: String, children: [TreeNode]) -> TreeNode {
        TreeNode(name: name, type: "folder", children: children)
    }

    /// Flattened single-child chains are represented by "/" inside one
    /// node name. Path lookup must compose hierarchy but never split that
    /// name back into synthetic ancestors.
    func testLookupRespectsFlattenedNames() {
        let flattened = folder("Series/Volume 1", children: [image("p1.png")])
        let index = BrowseIndex(roots: [flattened])

        XCTAssertEqual(index.node(at: "Series/Volume 1")?.name, "Series/Volume 1")
        XCTAssertNil(index.node(at: "Series"))
        XCTAssertNil(index.node(at: "Series/Volume"))
    }

    func testFoldersAtPreservesTreeOrderAndComposedPaths() {
        let series = folder("Series", children: [
            folder("ep2", children: [image("p1.png")]),
            folder("ep1", children: [image("p1.png")]),
        ])
        let roots = [folder("Z", children: [image("p.png")]), series]
        let index = BrowseIndex(roots: roots)

        XCTAssertEqual(index.folders(at: "").map(\.path), ["Z", "Series"])
        XCTAssertEqual(index.folders(at: "Series").map(\.path),
                       ["Series/ep2", "Series/ep1"])
        XCTAssertEqual(index.folders(at: "Series").map(\.node.name), ["ep2", "ep1"])
    }

    /// Canonical-equivalent Unicode folder names are distinct server paths.
    /// The index must not let Swift String key equality collapse either one.
    func testUnicodeCanonicalEquivalentSiblingsRemainDistinct() {
        let precomposed = "\u{30AC}"
        let decomposed = "\u{30AB}\u{3099}"
        let roots = [
            folder(precomposed, children: [image("precomposed.png")]),
            folder(decomposed, children: [image("decomposed.png")]),
        ]
        let index = BrowseIndex(roots: roots)

        XCTAssertEqual(index.node(at: precomposed)?.children?.first?.name,
                       "precomposed.png")
        XCTAssertEqual(index.node(at: decomposed)?.children?.first?.name,
                       "decomposed.png")
        XCTAssertEqual(index.folders(at: "").map { Array($0.path.utf8) },
                       [Array(precomposed.utf8), Array(decomposed.utf8)])
        XCTAssertEqual(Set(index.leafPaths(under: "").map { Array($0.utf8) }).count, 2)
    }

    /// Mirror LibraryStore.leafPaths semantics exactly:
    /// - querying "" prepends "" only for loose root images;
    /// - mixed self paths are included when querying that folder itself;
    /// - image-only descendants are leaves in preorder.
    func testLeafPathsMatchesLegacyTraversalSemantics() {
        let roots: [TreeNode] = [
            image("loose.png"),
            folder("Series", children: [
                image("series-cover.png"),
                folder("ep1", children: [image("p1.png")]),
                folder("ep2", children: [image("p1.png")]),
            ]),
            folder("Standalone", children: [image("p1.png")]),
        ]
        let index = BrowseIndex(roots: roots)

        XCTAssertEqual(index.leafPaths(under: ""),
                       ["", "Series/ep1", "Series/ep2", "Standalone"])
        XCTAssertEqual(index.leafPaths(under: "Series"),
                       ["Series", "Series/ep1", "Series/ep2"])
        XCTAssertEqual(index.leafPaths(under: "Series/ep1"), ["Series/ep1"])
    }

    func testEmptyTreeHasNoEntries() {
        let index = BrowseIndex(roots: [])
        XCTAssertNil(index.node(at: "anything"))
        XCTAssertEqual(index.children(at: ""), [])
        XCTAssertTrue(index.folders(at: "").isEmpty)
        XCTAssertEqual(index.leafPaths(under: ""), [])
    }

    func testMissingDeepPathDoesNotPartiallyMatch() {
        let roots = [folder("Series", children: [
            folder("ep1", children: [image("p1.png")])
        ])]
        let index = BrowseIndex(roots: roots)

        XCTAssertNil(index.node(at: "Series/ep1/extra"))
        XCTAssertEqual(index.children(at: "Series/nope"), [])
        XCTAssertEqual(index.leafPaths(under: "Series/nope"), [])
    }
}
