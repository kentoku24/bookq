import BookqCore
import XCTest
@testable import Bookq

/// Counter formatting while a slider drag previews a destination page.
@MainActor
final class ReaderSliderTests: XCTestCase {
    private func work(chapters: [ReaderChapter]) -> ReaderWork {
        ReaderWork.assemble(clickedPath: chapters.first?.fullPath ?? "w",
                            chapters: chapters, pageMode: .single,
                            spreadOffset: 0)
    }

    func testCounterUsesPreviewPageWhileDragging() {
        let w = work(chapters: [
            ReaderChapter(name: "w", fullPath: "w",
                          images: (0..<5).map { PageRef(name: "\($0).jpg", folder: "w") }),
        ])
        XCTAssertEqual(ReaderView.counterText(work: w, displayIdx: 0), "1 / 5")
        let preview = ReaderView.sliderPreviewPageIndex(
            work: w, preview: 3, currentIdx: 0)
        XCTAssertEqual(preview, 3)
        XCTAssertEqual(ReaderView.counterText(work: w, displayIdx: preview), "4 / 5")
        XCTAssertEqual(ReaderView.sliderPreviewPageIndex(
            work: w, preview: nil, currentIdx: 0), 0)
    }

    func testCrossChapterCounterUsesPreviewPage() {
        let w = work(chapters: [
            ReaderChapter(name: "c1", fullPath: "w/ch1",
                          images: (0..<3).map { PageRef(name: "\($0).jpg", folder: "w/ch1") }),
            ReaderChapter(name: "c2", fullPath: "w/ch2",
                          images: (0..<4).map { PageRef(name: "\($0).jpg", folder: "w/ch2") }),
        ])
        XCTAssertEqual(ReaderView.counterText(work: w, displayIdx: 0), "1 / 3")
        let preview = ReaderView.sliderPreviewPageIndex(
            work: w, preview: 1, currentIdx: 0)
        XCTAssertEqual(preview, 1)
        XCTAssertEqual(ReaderView.counterText(work: w, displayIdx: preview), "2 / 3")
    }

    /// Slider values are chapter-local; the preview counter must map them
    /// through chapterSliderToIdx rather than treating them as global pages.
    func testCrossChapterCounterMapsPreviewFromSecondChapter() {
        let c1 = ReaderChapter(name: "c1", fullPath: "w/ch1",
                               images: (0..<3).map { PageRef(name: "\($0).jpg", folder: "w/ch1") })
        let c2 = ReaderChapter(name: "c2", fullPath: "w/ch2",
                               images: (0..<4).map { PageRef(name: "\($0).jpg", folder: "w/ch2") })
        let w = work(chapters: [c1, c2])
        let chapter2Start = w.boundaries[1]
        let preview = ReaderView.sliderPreviewPageIndex(
            work: w, preview: 2, currentIdx: chapter2Start)
        let expectedPage = w.chapterSliderToIdx(2, at: chapter2Start)
        XCTAssertEqual(preview, expectedPage)
        XCTAssertEqual(ReaderView.counterText(work: w, displayIdx: preview), "3 / 4")
    }

    /// Spread mode: slider value 1 selects spread 1 whose first page is
    /// global index 2, not global page 1.
    func testSpreadCounterMapsPreviewToSpreadFirstPage() {
        let w = ReaderWork.assemble(
            clickedPath: "w",
            chapters: [
                ReaderChapter(name: "w", fullPath: "w",
                              images: (0..<5).map { PageRef(name: "\($0).jpg", folder: "w") }),
            ],
            pageMode: .spread,
            spreadOffset: 0)
        let preview = ReaderView.sliderPreviewPageIndex(
            work: w, preview: 1, currentIdx: 0)
        XCTAssertEqual(preview, 2)
        XCTAssertEqual(ReaderView.counterText(work: w, displayIdx: preview), "3 / 5")
    }

    func testActiveSliderPreviewPrefersRailThenHorizontal() {
        XCTAssertEqual(ReaderView.activeSliderPreview(rail: 2, horizontal: 1), 2)
        XCTAssertEqual(ReaderView.activeSliderPreview(rail: nil, horizontal: 1), 1)
        XCTAssertNil(ReaderView.activeSliderPreview(rail: nil, horizontal: nil))
    }
}
