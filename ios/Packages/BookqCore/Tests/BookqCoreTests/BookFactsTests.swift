import XCTest
@testable import BookqCore

/// `/api/v1/book`: decoded from the contract's own examples, and the way
/// from a chapter's page to its facts.
final class BookFactsTests: XCTestCase {
    private func example(_ name: String) throws -> BookFacts {
        try JSONDecoder().decode(BookFacts.self,
                                 from: SpecBundle.data("getBook", name: name, from: #filePath))
    }

    func testReadsTheContractExample() throws {
        let facts = try example("default")
        XCTAssertEqual(facts.path, "潮風の町 第1巻")
        XCTAssertTrue(facts.complete)
        XCTAssertEqual(facts.pages.map(\.name), ["001.jpg", "002.jpg", "003.jpg"])

        let second = facts.pages[1]
        XCTAssertEqual(second.width, 1125)
        XCTAssertEqual(second.height, 1600)
        XCTAssertEqual(second.trim, PageMargins(left: 0.05, top: 0.04, right: 0, bottom: 0.04))
        XCTAssertEqual(second.lean, 1.5)
        XCTAssertEqual(second.join, 0.8)
        XCTAssertEqual(second.cuts, [0.33, 0.66])

        let first = facts.pages[0]
        XCTAssertEqual(first.trim, PageMargins.none)
        XCTAssertEqual(first.lean, 0)
        XCTAssertEqual(first.join, 0)
        XCTAssertEqual(first.cuts, [])

        // The copy kept on the device goes through the same decoder.
        let kept = try JSONDecoder().decode(BookFacts.self, from: JSONEncoder().encode(facts))
        XCTAssertTrue(kept.hasPages(of: facts))
        XCTAssertEqual(kept.pages[1].trim, second.trim)
        XCTAssertEqual(kept.pages[1].cuts, second.cuts)
    }

    func testMissingFactsAreZero() throws {
        let measuring = try example("measuring")
        XCTAssertFalse(measuring.complete)
        XCTAssertEqual(measuring.pages.map(\.width), [0])
        XCTAssertEqual(measuring.pages.map(\.height), [0])

        let json = Data(#"{"n":"a.jpg","v":"1","w":10,"h":20,"trim":[0.1,0.1,0.1]}"#.utf8)
        let page = try JSONDecoder().decode(PageFacts.self, from: json)
        XCTAssertEqual(page.width, 10)
        XCTAssertEqual(page.trim, PageMargins.none, "three numbers are not a margin")
    }

    func testAPageIsFoundByItsChapterAndName() throws {
        func part(_ name: String, _ pages: Int) -> WorksListing.Part {
            .init(path: "本/" + name, title: name, pages: pages)
        }
        // Chapter 2 was deleted: the listing still has it, the volume not.
        let listing = WorksListing(works: [.init(id: "本", title: "本", books: [
            .init(path: "本", label: "1", pages: 8,
                  parts: [part("第1話", 3), part("第2話", 3), part("第3話", 2)]),
        ])])
        let names = ["1.jpg", "2.jpg", "3.jpg", "1.jpg", "2.jpg"]
        let facts = BookFacts(path: "本", parts: [part("第1話", 3), part("第3話", 2)],
                              pages: names.enumerated().map {
                                  PageFacts(name: $1, version: "v", width: $0 + 1, height: 1)
                              })
        XCTAssertEqual(listing.place(ofLeaf: "本/第3話")?.start, 6)
        XCTAssertEqual(facts.index(ofLeaf: "本/第3話", name: "1.jpg"), 3)
        XCTAssertEqual(facts.page(ofLeaf: "本/第3話", name: "1.jpg")?.width, 4)
        XCTAssertEqual(facts.page(ofLeaf: "本/第1話", name: "1.jpg")?.width, 1)
        XCTAssertNil(facts.page(ofLeaf: "本/第2話", name: "1.jpg"))
        XCTAssertNil(facts.page(ofLeaf: "本/第3話", name: "3.jpg"), "only chapter 1 has it")

        // Without parts the volume is its own leaf.
        let flat = BookFacts(path: "巻", pages: [PageFacts(name: "a.jpg", width: 7, height: 9)])
        XCTAssertEqual(flat.index(ofLeaf: "巻", name: "a.jpg"), 0)
        XCTAssertNil(flat.index(ofLeaf: "別", name: "a.jpg"))
    }

    func testAPageTheServerCannotReadKeepsItsSize() {
        func facts(_ width: Int, version: String = "1") -> BookFacts {
            BookFacts(path: "b", pages: [
                PageFacts(name: "a", version: version, width: width, height: width),
                PageFacts(name: "b", version: "1", width: 5, height: 5),
            ])
        }
        XCTAssertEqual(facts(0).keepingSizes(of: facts(9)).pages.map(\.width), [9, 5])
        XCTAssertEqual(facts(8).keepingSizes(of: facts(9)).pages.map(\.width), [8, 5])
        XCTAssertEqual(facts(0, version: "2").keepingSizes(of: facts(9)).pages.map(\.width), [0, 5],
                       "another file")
    }
}
