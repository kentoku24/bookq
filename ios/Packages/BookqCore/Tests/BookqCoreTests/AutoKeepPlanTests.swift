import XCTest
@testable import BookqCore

/// Which volumes are kept without being asked for.
final class AutoKeepPlanTests: XCTestCase {
    /// A library's volumes, a page each, in the order of its tree.
    private struct Library {
        var roots: [TreeNode] = []
        var isBroken: (String) -> Bool = { _ in false }
        var isVisible: (String) -> Bool = { _ in true }

        init(leaves: [String]) {
            for leaf in leaves { Self.add(ServerPath.components(leaf)[...], to: &roots) }
        }

        /// `path` ends with a page when it ends with ".jpg", with an empty
        /// folder when it ends with "/", else with a volume.
        private static func add(_ path: ArraySlice<String>, to nodes: inout [TreeNode]) {
            guard let name = path.first, !name.isEmpty else { return }
            if name.hasSuffix(".jpg") {
                nodes.append(TreeNode(name: name, type: "image"))
                return
            }
            let i = nodes.firstIndex { ServerPath.same($0.name, name) } ?? {
                nodes.append(TreeNode(name: name, type: "folder", children: []))
                return nodes.count - 1
            }()
            var children = nodes[i].children ?? []
            let rest = path.dropFirst()
            add(rest.isEmpty ? ["p.jpg"] : rest, to: &children)
            nodes[i] = TreeNode(name: name, type: "folder", children: children)
        }

        func next(_ leaf: String) -> String? { targets([.init(leaf: leaf, isFinished: true)]).first }

        func targets(_ cards: [AutoKeepPlan.Card]) -> [String] {
            AutoKeepPlan.targets(cards: cards, order: {
                ReadingOrder(for: $0, in: roots, isBroken: isBroken, isVisible: isVisible)
            })
        }
    }

    private let works = Library(leaves: ["a", "b", "c", "d"].flatMap { work in
        (1...5).map { "\(work)/\($0)" }
    })

    func testThreeCardsThenTheirNextVolumes() {
        XCTAssertEqual(works.targets([.init(leaf: "a/2"), .init(leaf: "b/1"), .init(leaf: "c/5"),
                                      .init(leaf: "d/1")]),
                       ["a/2", "b/1", "c/5", "a/3", "b/2"])
        XCTAssertEqual(works.targets([.init(leaf: "a/1"), .init(leaf: "a/2")]),
                       ["a/1", "a/2", "a/3"])
        XCTAssertEqual(works.targets([]), [])
    }

    func testNextStaysInsideTheWork() {
        let nfc = "\u{30AC}", nfd = "\u{30AB}\u{3099}"
        XCTAssertEqual(nfc, nfd, "the two spellings no longer look the same to Swift")
        let library = Library(leaves: ["A/1", "A/extra/x", "A/2", "Alone", "\(nfc)/1", "\(nfd)/1", "\(nfd)/2"])
        XCTAssertEqual(library.next("A/1"), "A/2", "the folder in between is another work")
        XCTAssertNil(library.next("A/2"))
        XCTAssertNil(library.next("Alone"))
        XCTAssertNil(library.next("gone/1"))
        XCTAssertNil(library.next("\(nfc)/1"))
        XCTAssertEqual(library.next("\(nfd)/1").map(ServerPath.key), ServerPath.key("\(nfd)/2"))
        // Two cards, not one and its double.
        XCTAssertEqual(library.targets([.init(leaf: "\(nfc)/1"), .init(leaf: "\(nfd)/1")])
                        .map(ServerPath.key),
                       ["\(nfc)/1", "\(nfd)/1", "\(nfd)/2"].map(ServerPath.key))
    }

    /// What the reader passes over is not kept in place of what it goes on to.
    func testNextIsTheOneTheReaderGoesOnTo() {
        var library = Library(leaves: ["A/1", "A/2/", "A/3/p.jpg", "A/3/more", "A/4", "A/5", "A/6"])
        XCTAssertEqual(library.next("A/1"), "A/4", "one has no pages, one is a book of its own")
        XCTAssertNil(library.next("A/3"), "the reader ends there")
        library.isBroken = { $0 == "A/4" }
        XCTAssertEqual(library.next("A/1"), "A/5")
        library.isVisible = { $0 != "A/5" }
        XCTAssertEqual(library.next("A/1"), "A/6")
        XCTAssertEqual(library.targets([.init(leaf: "A/1")]), ["A/1", "A/6"])
    }

    func testAFinishedVolumeGivesOnlyTheNext() {
        let three = Library(leaves: ["a/1", "a/2", "a/3", "b/1", "b/2", "b/3"])
        XCTAssertEqual(three.targets([.init(leaf: "a/1", isFinished: true),
                                      .init(leaf: "b/3", isFinished: true)]), ["a/2"])
    }
}
