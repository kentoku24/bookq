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
}
