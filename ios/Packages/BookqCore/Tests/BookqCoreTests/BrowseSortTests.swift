import XCTest
@testable import BookqCore

/// The order of a browse level's folders.
final class BrowseSortTests: XCTestCase {
    private func folder(_ name: String) -> (path: String, node: TreeNode) {
        (name, TreeNode(name: name, type: "folder"))
    }

    private func sorted(_ names: [String], by latest: ServerPathMap<Int> = [:]) -> [String] {
        BrowseSort.order(of: names.map(folder), times: names.map { latest[$0] }) { $0 }
            .map { names[$0] }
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
            let order = BrowseSort.order(of: pair.map(folder)) { _ in 0 }
            XCTAssertEqual(order.map { Array(pair[$0].utf8) }, [Array(nfd.utf8), Array(nfc.utf8)])
        }
    }

    /// Until it is known how a title is read, its folder has no place among
    /// the others: it keeps the one it was given, after them.
    func testUnknownTitlesKeepTheGivenOrder() {
        let names = ["c", "?2", "a", "?1", "b"], folders = names.map(folder)
        func order(_ times: [Int?] = [], known: Bool) -> [String] {
            BrowseSort.order(of: folders, times: times) { known && !$0.hasPrefix("?") ? $0 : nil }
                .map { names[$0] }
        }
        XCTAssertEqual(order(known: false), names)
        XCTAssertEqual(order(known: true), ["a", "b", "c", "?2", "?1"])
        XCTAssertEqual(order([1, 1, nil, 2, nil], known: false), ["?1", "c", "?2", "a", "b"])
    }

    /// 0 is what the server says when it cannot tell.
    func testUnknownArrivalsAreNoTimes() throws {
        let listing = WorksListing(works: [
            .init(id: "1", title: "1", books: [book("A/1", 0), book("B/1", 5), book("C/1", -1)])])
        let read = try JSONDecoder().decode(WorksListing.self, from: Data("""
            {"works": [{"id": "1", "title": "1", "books": [
              {"path": "A/1", "label": "1", "kind": "volume", "pages": 1, "added": 0},
              {"path": "B/1", "label": "1", "kind": "volume", "pages": 1, "added": 5}]}]}
            """.utf8))
        for arrivals in [listing.arrivals, read.arrivals] {
            XCTAssertNil(arrivals["A"])
            XCTAssertEqual(arrivals["B"], 5)
            XCTAssertNil(arrivals["C"])
        }
    }

    func testTimesTheServerCannotTellAreTheOnesBefore() {
        let old = WorksListing(works: [
            .init(id: "1", title: "1", books: [book("A/1", 10), book("A/2", 20), book("gone", 30)])])
        let new = WorksListing(works: [
            .init(id: "2", title: "2", books: [book("A/2", 0), book("A/3", 0), book("A/1", 11)])])
        let kept = new.keepingTimes(of: old)
        XCTAssertEqual(kept.works.map(\.id), ["2"])
        XCTAssertEqual(kept.works[0].books.map(\.path), ["A/2", "A/3", "A/1"])
        XCTAssertEqual(kept.works[0].books.map(\.added), [20, nil, 11])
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
