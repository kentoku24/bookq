import XCTest
@testable import BookqCore

/// `/api/v1/book-previews`: one body cut into the pictures of its pages.
final class PreviewPackTests: XCTestCase {
    private func u32(_ values: UInt32...) -> Data {
        values.reduce(into: Data()) { data, value in
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
    }

    func testPagesAreCutByTheirLengths() throws {
        let body = u32(3, 2, 0, 3) + Data([1, 2, 3, 4, 5])
        // A slice of a longer buffer does not start at index 0.
        let slice = (Data([9, 9, 9]) + body).dropFirst(3)
        for data in [body, slice] {
            let pack = try XCTUnwrap(PreviewPack(data))
            XCTAssertEqual(pack.pageCount, 3)
            XCTAssertEqual(pack[0].map(Array.init), [1, 2])
            XCTAssertNil(pack[1], "length 0: the server has no picture of this page")
            XCTAssertEqual(pack[2].map(Array.init), [3, 4, 5])
            XCTAssertNil(pack[3])
            XCTAssertNil(pack[-1])
        }
    }

    func testBrokenPacksAreRefused() {
        XCTAssertNil(PreviewPack(Data()))
        XCTAssertNil(PreviewPack(Data([1, 0, 0])), "no whole page count")
        XCTAssertNil(PreviewPack(u32(0)), "no pages")
        XCTAssertNil(PreviewPack(u32(5, 1, 1)), "two lengths for five pages")
        XCTAssertNil(PreviewPack(u32(2, 2, 3) + Data([1, 2, 3, 4])),
                     "the lengths add up to one byte more than there is")
        XCTAssertNil(PreviewPack(u32(.max)))
        XCTAssertNil(PreviewPack(u32(.max, .max, .max) + Data(count: 64)))
        XCTAssertNil(PreviewPack(u32(2, .max, .max) + Data(count: 64)))
        // One byte more and the fifth case is whole.
        XCTAssertNotNil(PreviewPack(u32(2, 2, 3) + Data([1, 2, 3, 4, 5])))
    }

    func testPagesAreFoundByChapterAndName() throws {
        let pack = try XCTUnwrap(PreviewPack(u32(5, 1, 1, 1, 1, 1) + Data([10, 11, 12, 20, 21])))
        let parts = [WorksListing.Part(path: "Book/ch1", title: "ch1", pages: 3),
                     WorksListing.Part(path: "Book/ch2", title: "ch2", pages: 2)]
        let names = ["p00.jpg", "p01.jpg", "p02.jpg", "p00.jpg", "p01.jpg"]
        let facts = BookFacts(path: "Book", parts: parts, pages: names.map { PageFacts(name: $0) })

        XCTAssertEqual(pack.index(ofLeaf: "Book/ch1", name: "p00.jpg", in: facts), 0)
        let fourth = try XCTUnwrap(pack.index(ofLeaf: "Book/ch2", name: "p00.jpg", in: facts))
        XCTAssertEqual(fourth, 3)
        XCTAssertEqual(pack[fourth].map(Array.init), [20])
        XCTAssertNil(pack.index(ofLeaf: "Book/ch2", name: "p02.jpg", in: facts))
        XCTAssertNil(pack.index(ofLeaf: "Book/ch3", name: "p00.jpg", in: facts))

        var six = facts
        six.parts[1].pages = 3
        six.pages.append(PageFacts(name: "p02.jpg"))
        for (leaf, name) in [("Book/ch1", "p00.jpg"), ("Book/ch1", "p02.jpg"),
                             ("Book/ch2", "p00.jpg"), ("Book/ch2", "p02.jpg")] {
            XCTAssertNil(pack.index(ofLeaf: leaf, name: name, in: six),
                         "a pack of five pages says nothing about a volume of six")
        }
    }
}
