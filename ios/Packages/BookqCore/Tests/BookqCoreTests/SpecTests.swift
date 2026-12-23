import Foundation
import Testing
@testable import BookqCore

/// The library, read from the examples of `api/openapi.v1.yaml` that the
/// server is held to.
@Suite struct SpecTests {
    private func example<T: Decodable>(_ operation: String, _ name: String = "default", as: T.Type = T.self) throws -> T {
        let url = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../../../api/dist/examples.json")
        let bundle = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let all = try #require(bundle["examples"] as? [[String: Any]])
        let one = try #require(all.first {
            $0["operationId"] as? String == operation && $0["status"] as? String == "200" && $0["name"] as? String == name
        })
        return try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: try #require(one["value"])))
    }

    @Test func theShelf() throws {
        struct Works: Decodable { var works: [Work] }
        let work = try #require(try example("listWorks", as: Works.self).works.first)
        #expect(work.books.map(\.label) == ["第1巻", "第2巻"])
        // Chapters in folders are one volume.
        #expect(work.books[1].parts.count > 1)
        #expect(work.books[1].parts.map(\.pages).reduce(0, +) == work.books[1].pages)
    }

    @Test func aVolume() throws {
        let book: Book = try example("getBook")
        #expect(book.complete && book.pages.count == 3)
        #expect(book.pages[1].lean == 1.5 && book.pages[1].cuts.count == 2 && book.pages[1].trim.left == 0.05)
        // One still being looked at can be read already.
        let early: Book = try example("getBook", "measuring")
        #expect(!early.complete && early.pages[0].width == 0 && early.pages[0].aspect > 0)
    }
}
