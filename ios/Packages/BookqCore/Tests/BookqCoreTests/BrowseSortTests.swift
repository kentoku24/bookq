import XCTest
@testable import BookqCore

/// The order of a browse level's folders.
final class BrowseSortTests: XCTestCase {
    private func folder(_ name: String) -> (path: String, node: TreeNode) {
        (name, TreeNode(name: name, type: "folder"))
    }

    private func sorted(_ names: [String], by latest: ServerPathMap<Int> = [:]) -> [String] {
        BrowseSort.sorted(names.map(folder), time: { latest[$0] }, titles: { $0.compare($1) })
            .map(\.path)
    }

    private func book(_ path: String, _ added: Int?, parts: [String] = []) -> WorksListing.Book {
        .init(path: path, label: path, pages: 1, added: added,
              parts: parts.map { .init(path: $0, title: $0, pages: 1) })
    }

    func testArrivalUsesTheNewestBookBelow() {
        let listing = WorksListing(works: [
            .init(id: "1", title: "1", books: [book("A/1", 10), book("A/x/2", 90)]),
            .init(id: "2", title: "2", books: [book("B", 50)]),
            // Its own path is elsewhere: only a chapter lies in C.
            .init(id: "3", title: "3", books: [book("elsewhere", 70, parts: ["C/3/1"])]),
            .init(id: "4", title: "4", books: [book("D", nil)]),
        ])
        let arrivals = listing.arrivals
        XCTAssertEqual(["A", "A/1", "A/x", "B", "C", "C/3"].map { arrivals[$0] }, [90, 10, 90, 50, 70, 70])
        XCTAssertNil(arrivals["D"])
        XCTAssertEqual(sorted(["D", "B", "C", "A"], by: arrivals), ["A", "C", "B", "D"])
        // "AB" is not below "A".
        XCTAssertNil(BrowseSort.latest([(path: "AB/1", time: 5)])["A"])
    }

    func testReadingUsesTheNewestPositionBelow() {
        let read = BrowseSort.latest([(path: "A/1", time: 100), (path: "B/1", time: 200),
                                      (path: "A/2", time: 300)])
        XCTAssertEqual(sorted(["B", "A"], by: read), ["A", "B"])
        XCTAssertEqual(sorted(["A/1", "A/2"], by: read), ["A/2", "A/1"])
    }

    func testMissingTimesGoLastAndTiesUseTheTitle() {
        let times: ServerPathMap<Int> = ["う": 5, "え": 5]
        XCTAssertEqual(sorted(["い", "え", "あ", "う"], by: times), ["う", "え", "あ", "い"])

        // Two folders on the server, one title to whoever compares titles.
        let nfc = "\u{304C}", nfd = "\u{304B}\u{3099}"
        for pair in [[nfc, nfd], [nfd, nfc]] {
            let order = BrowseSort.sorted(pair.map(folder), titles: { _, _ in .orderedSame })
            XCTAssertEqual(order.map { Array($0.path.utf8) }, [Array(nfd.utf8), Array(nfc.utf8)])
        }
    }

    /// Below the top, a level with a volume in it is in reading order.
    func testLevelsWithVolumesAreNotPutInOrder() {
        func level(_ children: TreeNode...) -> TreeNode {
            TreeNode(name: "S", type: "folder", children: children)
        }
        let image = TreeNode(name: "1.jpg", type: "image")
        let volume = level(image), shelf = level(image, volume)
        XCTAssertFalse(BrowseSort.applies(to: level(shelf, volume)))
        XCTAssertTrue(BrowseSort.applies(to: level(shelf, image)))
        XCTAssertTrue(BrowseSort.applies(to: nil))
    }
}
