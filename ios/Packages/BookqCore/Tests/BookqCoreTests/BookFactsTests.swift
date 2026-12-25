import XCTest
@testable import BookqCore

final class BookFactsTests: XCTestCase {
    private func example(_ name: String) throws -> BookFacts {
        let root = TestRepo.fixture("api/dist/examples.json", from: #filePath)
        let examples = try XCTUnwrap((root as? [String: Any])?["examples"] as? [[String: Any]])
        for e in examples where (e["operationId"] as? String) == "getBook"
            && (e["status"] as? String) == "200"
            && (e["name"] as? String) == name {
            let data = try JSONSerialization.data(withJSONObject: try XCTUnwrap(e["value"]))
            return try JSONDecoder().decode(BookFacts.self, from: data)
        }
        XCTFail("missing getBook \(name)")
        return BookFacts(path: "")
    }

    func testReadsTheContractExample() throws {
        let book = try example("default")
        XCTAssertTrue(book.complete)
        XCTAssertEqual(book.pages.count, 3)
        let second = book.pages[1]
        XCTAssertEqual(second.name, "002.jpg")
        XCTAssertEqual(second.width, 1125)
        XCTAssertEqual(second.height, 1600)
        XCTAssertEqual(second.trim.left, 0.05, accuracy: 1e-9)
        XCTAssertEqual(second.trim.top, 0.04, accuracy: 1e-9)
        XCTAssertEqual(second.trim.right, 0, accuracy: 1e-9)
        XCTAssertEqual(second.trim.bottom, 0.04, accuracy: 1e-9)
        XCTAssertEqual(second.lean, 1.5)
        XCTAssertEqual(second.join, 0.8)
        XCTAssertEqual(second.cuts, [0.33, 0.66])
        let first = book.pages[0]
        XCTAssertEqual(first.trim, .none)
        XCTAssertEqual(first.lean, 0)
        XCTAssertEqual(first.cuts, [])
    }

    func testAPageIsFoundByItsChapterAndName() throws {
        let parts = [
            WorksListing.Part(path: "v/第1話", title: "第1話", pages: 3),
            WorksListing.Part(path: "v/第3話", title: "第3話", pages: 2),
        ]
        let pages = [
            PageFacts(name: "a1"), PageFacts(name: "a2"), PageFacts(name: "a3"),
            PageFacts(name: "b1"), PageFacts(name: "b2"),
        ]
        let book = BookFacts(path: "v", complete: true, parts: parts, pages: pages)
        // The works listing still has 第2話 (3 pages) in between; matching
        // must use the book's own parts, not the listing's.
        let listing = WorksListing(works: [.init(id: "w", books: [
            .init(path: "v", pages: 8, parts: [
                parts[0],
                .init(path: "v/第2話", title: "第2話", pages: 3),
                parts[1],
            ]),
        ])])
        XCTAssertNotNil(listing.place(ofLeaf: "v/第3話"))
        let place = try XCTUnwrap(book.pagePlace(part: "v/第3話", name: "b1"))
        XCTAssertEqual(place.start, 3)
        XCTAssertEqual(place.page, 3, "第3話's first page is the volume's 4th page")
        XCTAssertEqual(place.facts.name, "b1")
        XCTAssertNil(book.pagePlace(part: "v/第2話", name: "x"))
        XCTAssertNil(book.pagePlace(part: "v/第3話", name: "nope"))
    }

    func testMissingFactsAreZero() throws {
        let book = try example("measuring")
        XCTAssertFalse(book.complete)
        XCTAssertEqual(book.pages.count, 1)
        XCTAssertEqual(book.pages[0].width, 0)
        XCTAssertEqual(book.pages[0].height, 0)
        var raw = try JSONSerialization.jsonObject(with: JSONSerialization.data(
            withJSONObject: try {
                let root = TestRepo.fixture("api/dist/examples.json", from: #filePath)
                let examples = (root as? [String: Any])?["examples"] as? [[String: Any]] ?? []
                return examples.first { ($0["operationId"] as? String) == "getBook"
                    && ($0["name"] as? String) == "measuring" }?["value"] ?? [:]
            }())) as! [String: Any]
        var pages = raw["pages"] as! [[String: Any]]
        pages[0]["trim"] = [0.1, 0.2, 0.3]
        raw["pages"] = pages
        let data = try JSONSerialization.data(withJSONObject: raw)
        let decoded = try JSONDecoder().decode(BookFacts.self, from: data)
        XCTAssertEqual(decoded.pages[0].trim, .none, "a trim that is not 4 numbers is no trim")
    }
}
