import XCTest
@testable import BookqCore

final class ReadingPlaceTests: XCTestCase {
    private func work(_ chapters: [(String, Int)]) -> ReaderWork {
        ReaderWork.assemble(
            clickedPath: chapters[0].0,
            chapters: chapters.map { path, pages in
                ReaderChapter(name: path, fullPath: path,
                              images: (0..<pages).map { PageRef(name: "\($0).jpg", folder: path) })
            },
            pageMode: .single, spreadOffset: 0)
    }

    /// Three pages, a spacer, then the second chapter: its page 1 is the
    /// global index 5, and that index leads back to it.
    func testAPlaceIsFoundPastASpacer() {
        let w = work([("S/ch1", 3), ("S/ch2", 2)])
        XCTAssertEqual(w.index(of: .init(path: "S/ch1", page: 2)), 2)
        XCTAssertEqual(w.index(of: .init(path: "S/ch2", page: 1)), 5)
        XCTAssertEqual(w.place(at: 5), ReadingPlace(path: "S/ch2", page: 1))
    }

    func testAPlaceTheWorkDoesNotHaveIsNotFound() {
        let w = work([("S/ch1", 3), ("S/ch2", 2)])
        XCTAssertNil(w.index(of: .init(path: "S/ch1", page: 3)), "not the next chapter's first page")
        XCTAssertNil(w.index(of: .init(path: "S/ch1", page: -1)))
        XCTAssertNil(w.index(of: .init(path: "S", page: 0)))
    }

    /// NFC and NFD spellings are two folders on the server.
    func testPlacesAreComparedByTheirBytes() {
        let nfc = "\u{30AC}", nfd = "\u{30AB}\u{3099}"
        let w = work([(nfd, 1), (nfc, 2)])
        XCTAssertEqual(w.chapterIndex(ofLeaf: nfc), 1)
        XCTAssertNotEqual(ReadingPlace(path: nfc, page: 0), ReadingPlace(path: nfd, page: 0))
    }
}
