import BookqCore
import XCTest
@testable import Bookq

/// Page counter formatting used by both portrait and landscape chrome,
/// including the slider-drag preview index.
@MainActor
final class ReaderCounterTests: XCTestCase {
    private func work(chapters: [ReaderChapter],
                      pageMode: ReaderPageMode = .single,
                      spreadOffset: Int = 0) -> ReaderWork {
        ReaderWork.assemble(clickedPath: chapters.first?.fullPath ?? "w",
                            chapters: chapters, pageMode: pageMode,
                            spreadOffset: spreadOffset)
    }

    private func chapter(_ path: String, pages: Int) -> ReaderChapter {
        ReaderChapter(name: path, fullPath: path,
                      images: (0..<pages).map {
                          PageRef(name: "\($0).jpg", folder: path)
                      })
    }

    func testCounterUsesPreviewIndexWhileDragging() {
        let w = work(chapters: [chapter("w", pages: 5)])
        XCTAssertEqual(ReaderView.counterText(work: w, displayIdx: 0), "1 / 5")
        let preview = ReaderView.sliderPreviewPageIndex(
            work: w, preview: 3, currentIdx: 0)
        XCTAssertEqual(preview, 3)
        XCTAssertEqual(ReaderView.counterText(work: w, displayIdx: preview), "4 / 5")
        XCTAssertEqual(ReaderView.sliderPreviewPageIndex(
            work: w, preview: nil, currentIdx: 0), 0)
    }

    func testCrossChapterCounterUsesPreviewIndex() {
        let w = work(chapters: [chapter("w/ch1", pages: 3), chapter("w/ch2", pages: 4)])
        XCTAssertEqual(ReaderView.counterText(work: w, displayIdx: 0), "1 / 3")
        let preview = ReaderView.sliderPreviewPageIndex(
            work: w, preview: Double(1), currentIdx: 0)
        XCTAssertEqual(preview, 1)
        XCTAssertEqual(ReaderView.counterText(work: w, displayIdx: preview), "2 / 3")
    }

    /// A slider value is chapter-local, so preview 2 in chapter 2 must
    /// convert through `chapterSliderToIdx` (its first page is global 4
    /// after the spacer) — `Int(preview.rounded())` would read `3 / 3`.
    func testPreviewIndexUsesTheChapterOffset() {
        let w = work(chapters: [chapter("w/ch1", pages: 3), chapter("w/ch2", pages: 4)])
        // c1: global 0...2, spacer at 3, c2: global 4...7 (first page 4).
        let preview = ReaderView.sliderPreviewPageIndex(
            work: w, preview: 2, currentIdx: 4)
        XCTAssertEqual(preview, 6, "preview 2 is the third page of chapter 2")
        XCTAssertEqual(ReaderView.counterText(work: w, displayIdx: preview), "3 / 4")
        XCTAssertEqual(ReaderView.counterText(
            work: w, railPreview: nil, preview: 2, currentIdx: 4), "3 / 4")
    }

    /// In spread mode a slider value lands on the spread's first page, so
    /// preview 1 on a 5-page single chapter is page 3 (spreads [0,1][2,3][4])
    /// — `Int(preview.rounded())` would read `2 / 5`.
    func testPreviewIndexUsesTheSpreadLanding() {
        let w = work(chapters: [chapter("w", pages: 5)], pageMode: .spread)
        let preview = ReaderView.sliderPreviewPageIndex(
            work: w, preview: 1, currentIdx: 0)
        XCTAssertEqual(preview, 2)
        XCTAssertEqual(ReaderView.counterText(work: w, displayIdx: preview), "3 / 5")
        XCTAssertEqual(ReaderView.counterText(
            work: w, railPreview: nil, preview: 1, currentIdx: 0), "3 / 5")
    }

    /// The rail's preview wins when both are set; with neither the counter
    /// names the current page.
    func testCounterWiringPrefersRailPreviewAndFallsBackToCurrent() {
        let w = work(chapters: [chapter("w/ch1", pages: 3), chapter("w/ch2", pages: 4)])
        XCTAssertEqual(ReaderView.counterText(
            work: w, railPreview: 2, preview: 0, currentIdx: 4), "3 / 4")
        XCTAssertEqual(ReaderView.counterText(
            work: w, railPreview: nil, preview: 2, currentIdx: 4), "3 / 4")
        XCTAssertEqual(ReaderView.counterText(
            work: w, railPreview: nil, preview: nil, currentIdx: 4), "1 / 4")
    }
}
