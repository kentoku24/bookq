import XCTest
@testable import BookqCore

final class WorksListingTests: XCTestCase {
    private func example(_ operationId: String, _ name: String = "default") throws -> Any {
        let root = TestRepo.fixture("api/dist/examples.json", from: #filePath)
        let examples = try XCTUnwrap((root as? [String: Any])?["examples"] as? [[String: Any]])
        for e in examples where (e["operationId"] as? String) == operationId
            && (e["status"] as? String) == "200"
            && (e["name"] as? String) == name {
            return try XCTUnwrap(e["value"])
        }
        XCTFail("missing example \(operationId) \(name)")
        return [:]
    }

    private func listing() throws -> WorksListing {
        let data = try JSONSerialization.data(withJSONObject: try example("listWorks"))
        return try JSONDecoder().decode(WorksListing.self, from: data)
    }

    func testReadsTheContractExample() throws {
        let works = try listing()
        XCTAssertEqual(works.works.count, 1)
        let work = works.works[0]
        XCTAssertEqual(work.title, "潮風の町")
        XCTAssertEqual(work.books.count, 2)
        XCTAssertEqual(work.books[0].parts ?? [], [])
        let second = work.books[1]
        XCTAssertEqual(second.path, "潮風の町 第2巻")
        XCTAssertEqual(second.parts?.map(\.title), ["第8話", "第9話"])
        XCTAssertEqual(second.parts?.map(\.pages), [94, 94])
        XCTAssertEqual(work.books[0].added, 1716000000)
        XCTAssertEqual(work.books[1].added, 1716000100)
    }

    func testALeafIsFoundInItsVolume() throws {
        let works = try listing()
        let ninth = try XCTUnwrap(works.place(ofLeaf: "潮風の町 第2巻/第9話"))
        XCTAssertEqual(ninth.volume.path, "潮風の町 第2巻")
        XCTAssertEqual(ninth.start, 94)
        XCTAssertEqual(ninth.pages, 94)
        let first = try XCTUnwrap(works.place(ofLeaf: "潮風の町 第1巻"))
        XCTAssertEqual(first.volume.path, "潮風の町 第1巻")
        XCTAssertEqual(first.start, 0)
        XCTAssertEqual(first.pages, 190)
        XCTAssertNil(works.place(ofLeaf: "潮風の町 第2巻"))
    }

    func testPathsAreComparedByTheirBytes() throws {
        let nfd = "\u{30AC}"                 // ガ composed? Wait: カ + combining dakuten
        let nfdGa = "カ\u{3099}"
        let nfcGa = "ガ"
        XCTAssertFalse(ServerPath.same(nfdGa, nfcGa))
        let book = WorksListing.Book(path: "v", pages: 2,
                                     parts: [.init(path: "\(nfdGa)/第1話", title: "", pages: 2)])
        let works = WorksListing(works: [.init(id: "w", books: [book])])
        XCTAssertNil(works.place(ofLeaf: "\(nfcGa)/第1話"))
        XCTAssertNotNil(works.place(ofLeaf: "\(nfdGa)/第1話"))
        _ = nfd
    }
}
