import XCTest
@testable import BookqCore

/// The page overview reduced to the bookmarked pages.
final class BookmarkFilterTests: XCTestCase {

    /// Chapters `ch1`, `ch2`, … with `p00.jpg`, `p01.jpg`, … each.
    private func series(_ pages: [Int], mode: ReaderPageMode = .single) -> ReaderWork {
        let chapters = pages.enumerated().map { i, count in
            let folder = "Lib/Series/ch\(i + 1)"
            return ReaderChapter(name: "ch\(i + 1)", fullPath: folder, images: (0..<count).map {
                PageRef(name: String(format: "p%02d.jpg", $0), folder: folder)
            })
        }
        return ReaderWork.assemble(clickedPath: chapters[0].fullPath, chapters: chapters,
                                   pageMode: mode, spreadOffset: 0)
    }

    /// Chapter and page paths, to read the global indices by.
    private func found(_ work: ReaderWork, _ marked: ServerPathSet) -> [[String]] {
        BookmarkFilter.groups(in: work, marked: marked).map { group in
            [work.chapters[group.chapter].name] + group.pages.map { work.images[$0].path }
        }
    }

    func testSameNameInAnotherFolderIsAnotherPage() {
        XCTAssertEqual(found(series([2, 2]), ["Lib/Series/ch1/p00.jpg"]),
                       [["ch1", "Lib/Series/ch1/p00.jpg"]])
    }

    func testKeepsReadingOrderAndDropsEmptyChapters() {
        // Three pages in ch1: a blank page follows them in the strip, so the
        // indices of the later chapters are not their page numbers.
        for mode in [ReaderPageMode.single, .spread] {
            let work = series([3, 2, 2], mode: mode)
            XCTAssertTrue(work.images.contains { $0.isSpacer })
            XCTAssertEqual(found(work, ["Lib/Series/ch3/p00.jpg", "Lib/Series/ch1/p02.jpg"]),
                           [["ch1", "Lib/Series/ch1/p02.jpg"], ["ch3", "Lib/Series/ch3/p00.jpg"]])
            XCTAssertEqual(found(work, ["Lib/Series/ch1/p02.jpg", "Lib/Series/ch1/p00.jpg"]),
                           [["ch1", "Lib/Series/ch1/p00.jpg", "Lib/Series/ch1/p02.jpg"]])
        }
    }

    func testMarksOfOtherWorksDoNotCount() {
        let other = ReaderWork.assemble(
            clickedPath: "Other",
            chapters: [ReaderChapter(name: "Other", fullPath: "Other",
                                     images: [PageRef(name: "p00.jpg", folder: "Other")])],
            pageMode: .single, spreadOffset: 0)
        XCTAssertEqual(BookmarkFilter.groups(in: other, marked: ["Hidden/x/p00.jpg"]), [])
        XCTAssertEqual(BookmarkFilter.groups(in: other, marked: ["Other/p00.jpg"]).map(\.pages), [[0]])
    }

    /// The keys the server and the other clients know.
    func testNoteKeys() {
        let page = PageRef(name: "p02.jpg", folder: "Series/が")
        XCTAssertEqual(PageNote.bookmark.key(for: page), "mark/Series/が/p02.jpg")
        XCTAssertEqual(PageNote.bookmark.page(ofKey: "mark/Series/が/p02.jpg"), page.path)
        for key in ["pin/Series/が/p02.jpg", "marker/p02.jpg", "mark"] {
            XCTAssertNil(PageNote.bookmark.page(ofKey: key), key)
        }
    }

    /// Values nobody here understands go back as they came.
    func testJSONValuesSurviveARoundTrip() throws {
        let json = #"[null,true,0,-12,1.5,"together",{},[],{"a":[1,{"b":null}]}]"#
        let value = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
        XCTAssertEqual(value, .array([
            .null, .bool(true), .int(0), .int(-12), .number(1.5), .string("together"),
            .object([:]), .array([]), .object(["a": .array([.int(1), .object(["b": .null])])]),
        ]))
        XCTAssertEqual(String(decoding: try JSONEncoder().encode(value), as: UTF8.self), json)
    }
}
