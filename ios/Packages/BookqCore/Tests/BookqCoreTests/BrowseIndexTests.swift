import XCTest
@testable import BookqCore

/// `BrowseIndex` answers what `BrowseModel` answers for the same roots —
/// it only skips the walk from the root on every call.
final class BrowseIndexTests: XCTestCase {
    private let nfc = "\u{30AC}"            // ガ
    private let nfd = "\u{30AB}\u{3099}"    // カ + combining dakuten

    private func folder(_ name: String, _ children: [TreeNode]? = nil) -> TreeNode {
        TreeNode(name: name, type: "folder", children: children)
    }

    private func image(_ name: String) -> TreeNode {
        TreeNode(name: name, type: "image")
    }

    private func bytes(_ s: String?) -> [UInt8]? { s.map { Array($0.utf8) } }

    /// Flattened names, a mixed folder, loose root images, NFC and NFD
    /// siblings, an archive-like leaf whose images sit in an inner dir.
    private var tree: [TreeNode] {
        [
            image("cover.jpg"),
            folder("Series/vol1", [image("p1.jpg"), image("p2.jpg")]),
            folder("Series", [
                folder("vol2", [image("p1.jpg")]),
                folder("extras/art", [folder("a", [image("x.jpg")])]),
            ]),
            folder("Mixed", [image("m.jpg"), folder("ch1", [image("1.jpg")])]),
            folder(nfc, [folder("v", [image("c.jpg")])]),
            folder(nfd, [folder("v", [image("d.jpg")]), folder("w", [image("e.jpg")])]),
            folder("book.zip", [image("sub/p1.jpg"), image("sub/p2.jpg")]),
            folder("empty", []),
        ]
    }

    /// Every composed folder path of `roots`, NFC and NFD kept apart.
    private func allFolderPaths(_ roots: [TreeNode]) -> [String] {
        var out: [String] = []
        func walk(_ nodes: [TreeNode], _ parent: String) {
            for n in nodes where n.isFolder {
                let full = BrowseModel.fullPath(parent, n.name)
                out.append(full)
                walk(n.children ?? [], full)
            }
        }
        walk(roots, "")
        return out
    }

    /// The leaf walk `LibraryStore` ran on every call before the index.
    private func referenceLeafPaths(_ roots: [TreeNode], under path: String) -> [String] {
        var out: [String] = []
        func walk(_ nodes: [TreeNode], _ parent: String) {
            for n in nodes where n.isFolder {
                let full = BrowseModel.fullPath(parent, n.name)
                if BrowseModel.hasOnlyImages(n) { out.append(full) }
                walk(n.children ?? [], full)
            }
        }
        let start = path.isEmpty ? roots : (BrowseModel.node(at: path, in: roots)?.children ?? [])
        if path.isEmpty {
            if roots.contains(where: { $0.isImage }) { out.append("") }
        } else if let n = BrowseModel.node(at: path, in: roots), BrowseModel.hasImages(n) {
            out.append(path)
        }
        walk(start, path)
        return out
    }

    private func assertSameAnswers(_ roots: [TreeNode], extra: [String] = [],
                                   file: StaticString = #filePath, line: UInt = #line) {
        let index = BrowseIndex(roots: roots)
        for path in [""] + allFolderPaths(roots) + extra {
            let want = BrowseModel.node(at: path, in: roots)
            let got = index.node(at: path)
            XCTAssertEqual(bytes(got?.name), bytes(want?.name), "node(at: \(path))", file: file, line: line)
            XCTAssertEqual(got, want, "node(at: \(path))", file: file, line: line)
            XCTAssertEqual(index.folders(at: path).map { bytes($0.path) },
                           BrowseModel.folders(at: path, in: roots).map { bytes($0.path) },
                           "folders(at: \(path))", file: file, line: line)
            XCTAssertEqual(index.selfTiles(at: path).map { bytes($0.path) },
                           BrowseModel.selfTiles(at: path, in: roots).map { bytes($0.path) },
                           "selfTiles(at: \(path))", file: file, line: line)
            XCTAssertEqual(index.leafPaths(under: path).map { bytes($0) },
                           referenceLeafPaths(roots, under: path).map { bytes($0) },
                           "leafPaths(under: \(path))", file: file, line: line)
        }
    }

    func testAnswersMatchBrowseModel() {
        assertSameAnswers(tree, extra: [
            "missing", "Series/missing", "Series/vol1/p1.jpg",   // unknown, image under a flattened leaf
            "book.zip/sub/p1.jpg", "cover.jpg", "Series/extras",  // inner-dir image, root image, half a name
        ])
    }

    func testFlattenedNameIsNeverSplit() {
        let index = BrowseIndex(roots: tree)
        XCTAssertEqual(index.node(at: "Series/vol1")?.children?.count, 2)
        XCTAssertNil(index.node(at: "Series/extras"), "half of a flattened name is no folder")
        XCTAssertEqual(index.leafPaths(under: "Series/extras/art"), ["Series/extras/art/a"])
        XCTAssertEqual(index.leafPaths(under: "Series"),
                       ["Series/vol2", "Series/extras/art/a"])
    }

    func testRootLeavesAndLevels() {
        let index = BrowseIndex(roots: tree)
        let rootLeaves = index.leafPaths(under: "")
        XCTAssertEqual(rootLeaves.first, "", "loose root images come first")
        XCTAssertEqual(index.selfTiles(at: "").map(\.path), [""])
        XCTAssertEqual(index.selfTiles(at: "Mixed").map(\.path), [])
        XCTAssertEqual(index.folders(at: "Mixed").map(\.path), ["Mixed/ch1"])
        XCTAssertEqual(index.leafPaths(under: "Mixed"), ["Mixed", "Mixed/ch1"])
        XCTAssertEqual(index.leafPaths(under: "empty"), [])
        XCTAssertEqual(index.leafPaths(under: "missing"), [])
        XCTAssertEqual(index.leafPaths(under: "book.zip"), ["book.zip"])
    }

    /// NFC and NFD siblings are two folders, each with its own children.
    func testNFCAndNFDSiblingsStayApart() {
        let index = BrowseIndex(roots: tree)
        XCTAssertEqual(bytes(index.node(at: nfc)?.name), bytes(nfc))
        XCTAssertEqual(bytes(index.node(at: nfd)?.name), bytes(nfd))
        XCTAssertEqual(index.node(at: nfc)?.children?.count, 1)
        XCTAssertEqual(index.node(at: nfd)?.children?.count, 2)
        XCTAssertEqual(index.leafPaths(under: nfc).map { bytes($0) }, [bytes(nfc + "/v")])
        XCTAssertEqual(index.leafPaths(under: nfd).map { bytes($0) },
                       [bytes(nfd + "/v"), bytes(nfd + "/w")])
        XCTAssertEqual(index.node(at: nfd + "/w")?.children?.first?.name, "e.jpg")
        XCTAssertNil(index.node(at: nfc + "/w"), "the NFC folder has no w")
    }

    /// Two folders with one composed path (a flattened root "a/b" beside a
    /// synthesized "a" → "b"): the root wins, like `BrowseModel`, and the
    /// walk still reaches what only the second one holds.
    func testSharedComposedPathKeepsBrowseModelPrecedence() {
        let roots = [
            folder("a/b", [folder("x", [image("1.jpg")])]),
            folder("a", [folder("b", [folder("y", [image("2.jpg")])])]),
        ]
        // In either order: a plain depth-first walk would let "a" → "b"
        // win when "a" comes first.
        for order in [roots, roots.reversed()] {
            let index = BrowseIndex(roots: order)
            XCTAssertEqual(index.node(at: "a/b")?.children?.first?.name, "x")
            XCTAssertEqual(index.node(at: "a/b/y")?.children?.first?.name, "2.jpg")
            assertSameAnswers(order, extra: ["a/b/x", "a/b/y"])
        }

        // Deeper in an earlier sibling beats a later sibling's exact name.
        let nested = [folder("R", [
            folder("x", [folder("y", [image("deep.jpg")])]),
            folder("x/y", [image("flat.jpg")]),
        ])]
        XCTAssertEqual(BrowseIndex(roots: nested).node(at: "R/x/y")?.children?.first?.name,
                       "deep.jpg")
        assertSameAnswers(nested)
    }

    func testEmptyTree() {
        let index = BrowseIndex(roots: [])
        XCTAssertNil(index.node(at: ""))
        XCTAssertNil(index.node(at: "a"))
        XCTAssertEqual(index.leafPaths(under: "").count, 0)
        XCTAssertEqual(index.folders(at: "").count, 0)
        XCTAssertEqual(index.selfTiles(at: "").count, 0)
    }
}
