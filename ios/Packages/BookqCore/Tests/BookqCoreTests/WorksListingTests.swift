import XCTest
@testable import BookqCore

/// `/api/v1/works`: decoded from the contract's own example, and the way
/// from a leaf folder to its volume.
final class WorksListingTests: XCTestCase {
    private func example() throws -> WorksListing {
        try JSONDecoder().decode(WorksListing.self, from: SpecBundle.data("listWorks", from: #filePath))
    }

    func testReadsTheContractExample() throws {
        let listing = try example()
        XCTAssertEqual(listing.works.count, 1)
        let work = try XCTUnwrap(listing.works.first)
        XCTAssertEqual(work.id, "潮風の町")
        XCTAssertEqual(work.title, "潮風の町")
        XCTAssertEqual(work.folder, "")
        XCTAssertEqual(work.roots, ["潮風の町 第1巻", "潮風の町 第2巻"])
        XCTAssertEqual(work.books.map(\.pages), [190, 188])
        XCTAssertEqual(work.books.map(\.kind), ["volume", "volume"])
        XCTAssertEqual(work.books.map(\.added), [1716000000, 1716000100])
        XCTAssertEqual(work.books.map(\.of), [nil, nil])
        XCTAssertEqual(work.books.map(\.cover),
                       ["潮風の町 第1巻/001.jpg", "潮風の町 第2巻/第8話/001.jpg"])
        XCTAssertTrue(work.books[0].parts.isEmpty)
        XCTAssertEqual(work.books[1].parts.map(\.title), ["第8話", "第9話"])
        XCTAssertEqual(work.books[1].parts.map(\.pages), [94, 94])
    }

    func testALeafIsFoundInItsVolume() throws {
        let listing = try example()
        let chapter = try XCTUnwrap(listing.place(ofLeaf: "潮風の町 第2巻/第9話"))
        XCTAssertEqual(chapter.book, "潮風の町 第2巻")
        XCTAssertEqual(chapter.start, 94)
        XCTAssertEqual(chapter.pages, 94)

        let whole = try XCTUnwrap(listing.place(ofLeaf: "潮風の町 第1巻"))
        XCTAssertEqual(whole.book, "潮風の町 第1巻")
        XCTAssertEqual(whole.start, 0)
        XCTAssertEqual(whole.pages, 190)

        XCTAssertNil(listing.place(ofLeaf: "潮風の町 第2巻"),
                     "a volume with chapters is not a leaf")
        XCTAssertNil(listing.place(ofLeaf: "潮風の町 第3巻"))
    }

    func testPathsAreComparedByTheirBytes() {
        let nfc = "\u{304C}", nfd = "\u{304B}\u{3099}"
        let listing = WorksListing(works: [.init(id: "w", title: "w", books: [
            .init(path: "w", label: "w", pages: 5, parts: [
                .init(path: "w/1", title: "1", pages: 2),
                .init(path: "w/" + nfd, title: "2", pages: 3),
            ]),
        ])])
        XCTAssertNil(listing.place(ofLeaf: "w/" + nfc))
        XCTAssertEqual(listing.place(ofLeaf: "w/" + nfd)?.start, 2)
    }
}
