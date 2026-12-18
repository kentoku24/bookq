import BookqCore
import XCTest
@testable import Bookq

/// Page counter formatting used by both portrait and landscape chrome,
/// including the slider-drag preview index.
@MainActor
final class ReaderCounterTests: XCTestCase {
    private func work(chapters: [ReaderChapter]) -> ReaderWork {
        ReaderWork.assemble(clickedPath: chapters.first?.fullPath ?? "w",
                            chapters: chapters, pageMode: .single,
                            spreadOffset: 0)
    }

    func testCounterUsesPreviewIndexWhileDragging() {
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

    func testCrossChapterCounterUsesPreviewIndex() {
        let w = work(chapters: [
            ReaderChapter(name: "c1", fullPath: "w/ch1",
                          images: (0..<3).map { PageRef(name: "\($0).jpg", folder: "w/ch1") }),
            ReaderChapter(name: "c2", fullPath: "w/ch2",
                          images: (0..<4).map { PageRef(name: "\($0).jpg", folder: "w/ch2") }),
        ])
        XCTAssertEqual(ReaderView.counterText(work: w, displayIdx: 0), "1 / 3")
        let preview = ReaderView.sliderPreviewPageIndex(
            work: w, preview: Double(1), currentIdx: 0)
        XCTAssertEqual(preview, 1)
        XCTAssertEqual(ReaderView.counterText(work: w, displayIdx: preview), "2 / 3")
    }
}
