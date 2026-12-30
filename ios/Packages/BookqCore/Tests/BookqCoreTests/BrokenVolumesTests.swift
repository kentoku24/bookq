import XCTest
@testable import BookqCore

final class BrokenVolumesTests: XCTestCase {
    func testOnlyEmptyArchivesAreCandidates() {
        let page = TreeNode(name: "1.png", type: "image")
        let tree = [
            TreeNode(name: "S", type: "folder", children: [
                TreeNode(name: "empty", type: "folder", children: []),
                TreeNode(name: "a.zip", type: "folder", children: [], archive: true),
                TreeNode(name: "b.pdf", type: "folder", children: [], archive: true, pdf: true),
                TreeNode(name: "c.zip", type: "folder", children: [page], archive: true),
                TreeNode(name: "d", type: "folder", children: [page]),
            ]),
        ]
        XCTAssertEqual(BrokenVolumes.candidates(in: tree), ["S/a.zip", "S/b.pdf"])
    }

    /// Only a volume without pages takes any, also below a folder the server
    /// joined with its only child.
    func testPagesAreGivenBackToEmptyVolumesOnly() {
        let page = TreeNode(name: "1.png", type: "image")
        func tree(_ filled: Bool) -> [TreeNode] {
            [
                TreeNode(name: "S", type: "folder", children: [
                    TreeNode(name: "empty", type: "folder", children: []),
                    TreeNode(name: "a.zip", type: "folder", children: filled ? [page] : [],
                             thumb: filled ? "1.png" : nil, archive: true),
                    TreeNode(name: "c.zip", type: "folder", children: [page, page], archive: true),
                ]),
                TreeNode(name: "T/one", type: "folder", children: [
                    TreeNode(name: "b.pdf", type: "folder", children: filled ? [page] : nil,
                             thumb: filled ? "1.png" : nil, archive: true, pdf: true),
                ]),
            ]
        }
        var nodes = tree(false)
        for path in ["S/empty", "S/a.zip", "S/c.zip", "T/one/b.pdf", "S/gone.zip"] {
            BrokenVolumes.fill(path, with: ["1.png"], in: &nodes)
        }
        XCTAssertEqual(nodes, tree(true))
    }
}
