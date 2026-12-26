import XCTest
@testable import BookqCore

/// Which volumes are kept without being asked for.
final class AutoKeepPlanTests: XCTestCase {
    /// A library's volumes in the order of its tree; a volume belongs to the
    /// folder it lies in, one at the top to itself.
    private struct Library {
        var leaves: [String]

        func next(_ leaf: String) -> String? {
            AutoKeepPlan.next(after: leaf, in: leaves, workKey: {
                let parent = ServerPath.parent(of: $0)
                return parent.isEmpty ? $0 : parent
            })
        }

        func targets(_ cards: [AutoKeepPlan.Card]) -> [String] {
            AutoKeepPlan.targets(cards: cards, next: next)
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

    func testAFinishedVolumeGivesOnlyTheNext() {
        let three = Library(leaves: ["a/1", "a/2", "a/3", "b/1", "b/2", "b/3"])
        XCTAssertEqual(three.targets([.init(leaf: "a/1", isFinished: true),
                                      .init(leaf: "b/3", isFinished: true)]), ["a/2"])
    }
}
