import XCTest
@testable import BookqCore

final class LongStripSpreadTests: XCTestCase {
    private func chapter(_ path: String, _ n: Int) -> ReaderChapter {
        ReaderChapter(name: path, fullPath: path,
                      images: (0..<n).map { PageRef(name: "p\($0).jpg", folder: path) })
    }

    private func pages(of chapter: ReaderChapter) -> [PageRef] { chapter.images }

    func testALongStripStandsAlone() {
        let ch = chapter("w", 8)
        let long2 = [ch.images[2]]
        let w = ReaderWork.assemble(clickedPath: "w", chapters: [ch], pageMode: .spread,
                                    spreadOffset: 0, longPages: long2)
        XCTAssertEqual(w.spreads, [[0, 1], [2], [3, 4], [5, 6], [7]])

        let cover = ReaderWork.assemble(clickedPath: "w", chapters: [ch], pageMode: .spread,
                                        spreadOffset: 1, longPages: long2)
        XCTAssertEqual(cover.spreads, [[0], [1], [2], [3, 4], [5, 6], [7]])

        let long12 = [ch.images[1], ch.images[2]]
        let pair = ReaderWork.assemble(clickedPath: "w", chapters: [ch], pageMode: .spread,
                                       spreadOffset: 0, longPages: long12)
        XCTAssertEqual(pair.spreads, [[0], [1], [2], [3, 4], [5, 6], [7]])

        let c1 = chapter("w/1", 3)
        let c2 = chapter("w/2", 4)
        let two = ReaderWork.assemble(clickedPath: "w/1", chapters: [c1, c2],
                                      pageMode: .spread, spreadOffset: 0,
                                      longPages: [c1.images[0]])
        XCTAssertEqual(two.spreads, [[0], [1, 2], [4, 5], [6, 7]])
        XCTAssertFalse(two.spreads.contains { s in
            s.contains(2) && s.contains(4)
        }, "last of chapter 1 must not pair with first of chapter 2")
    }
}
