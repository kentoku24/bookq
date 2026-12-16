import SwiftUI
import XCTest
@testable import Bookq

/// Paired reader zoom: the page is magnified by transform, so detail only
/// holds up if the decode box grows with the settled zoom — and that
/// state must belong to the page it was made on.
@MainActor
final class PairedReaderZoomTests: XCTestCase {
    private let url = URL(string: "https://example.test/view/Series/vol1/p01.jpg")!

    // MARK: - RemoteImageView decode box

    func testDecodeBoxIsLayoutTimesDisplayScaleAtOneX() {
        let request = RemoteImageView.imageRequest(
            for: url, layoutSize: CGSize(width: 390, height: 844), displayScale: 3,
            contentMode: .fit, resolutionScale: 1, aspectRatio: nil)
        // 1170 × 2532 rounded up to the 32 px quantum.
        XCTAssertEqual(request?.target, .fit(width: 1184, height: 2560))
    }

    func testResolutionScaleGrowsTheDecodeBox() {
        let request = RemoteImageView.imageRequest(
            for: url, layoutSize: CGSize(width: 390, height: 844), displayScale: 3,
            contentMode: .fit, resolutionScale: 2.5, aspectRatio: nil)
        // 2925 × 6330 → quantized up.
        XCTAssertEqual(request?.target, .fit(width: 2944, height: 6336))
    }

    func testResolutionScaleNeverShrinksOrBreaksTheBox() {
        let base = RemoteImageView.imageRequest(
            for: url, layoutSize: CGSize(width: 200, height: 300), displayScale: 2,
            contentMode: .fit, resolutionScale: 1, aspectRatio: nil)
        for odd: CGFloat in [0, 0.5, -2, .nan, .infinity] {
            let request = RemoteImageView.imageRequest(
                for: url, layoutSize: CGSize(width: 200, height: 300), displayScale: 2,
                contentMode: .fit, resolutionScale: odd, aspectRatio: nil)
            XCTAssertEqual(request, base, "resolutionScale \(odd)")
        }
    }

    func testNoRequestBeforeLayout() {
        XCTAssertNil(RemoteImageView.imageRequest(
            for: url, layoutSize: .zero, displayScale: 3,
            contentMode: .fit, resolutionScale: 2, aspectRatio: nil))
    }

    // MARK: - PairedPageZoom

    func testSettledZoomRaisesResolutionForThatPageOnly() {
        var zoom = PairedPageZoom()
        zoom.zoomChanged(true, on: "A")
        zoom.settled(at: 2.5, on: "A")
        XCTAssertTrue(zoom.isZoomed(on: "A"))
        XCTAssertEqual(zoom.resolutionScale(for: "A"), 2.5)
        // A new page starts at 1× and decodes at the normal box.
        XCTAssertFalse(zoom.isZoomed(on: "B"))
        XCTAssertEqual(zoom.resolutionScale(for: "B"), 1)
    }

    func testSmallZoomKeepsNormalBoxAndLargeZoomIsCapped() {
        var zoom = PairedPageZoom()
        zoom.zoomChanged(true, on: "A")
        zoom.settled(at: 1.3, on: "A")
        XCTAssertEqual(zoom.resolutionScale(for: "A"), 1)
        zoom.settled(at: 5, on: "A")
        XCTAssertEqual(zoom.resolutionScale(for: "A"), 3)
    }

    func testBackToOneXDropsZoomAndResolution() {
        var zoom = PairedPageZoom()
        zoom.zoomChanged(true, on: "A")
        zoom.settled(at: 3, on: "A")
        zoom.zoomChanged(false, on: "A")
        XCTAssertFalse(zoom.isZoomed(on: "A"))
        XCTAssertEqual(zoom.resolutionScale(for: "A"), 1)
    }

    func testLateReportFromReplacedPageDoesNotUnzoomCurrentPage() {
        var zoom = PairedPageZoom()
        zoom.zoomChanged(true, on: "B")
        zoom.settled(at: 2, on: "B")
        zoom.zoomChanged(false, on: "A")
        XCTAssertTrue(zoom.isZoomed(on: "B"))
        XCTAssertEqual(zoom.resolutionScale(for: "B"), 2)
    }

    func testPageThatComesBackOpensUnzoomed() {
        var zoom = PairedPageZoom()
        // A zoomed, then turned away while still zoomed: its container goes
        // away without ever reporting a return to 1×.
        zoom.zoomChanged(true, on: "A")
        zoom.settled(at: 2.5, on: "A")
        zoom.containerRemoved(on: "A")
        // B in between, then back to A in a fresh 1× container.
        XCTAssertFalse(zoom.isZoomed(on: "B"))
        XCTAssertFalse(zoom.isZoomed(on: "A"))
        XCTAssertEqual(zoom.resolutionScale(for: "A"), 1)
    }

    func testRemovingAnOldContainerLeavesTheCurrentPageAlone() {
        var zoom = PairedPageZoom()
        zoom.zoomChanged(true, on: "B")
        zoom.settled(at: 2, on: "B")
        // A's onDisappear can arrive after B is already on screen.
        zoom.containerRemoved(on: "A")
        XCTAssertTrue(zoom.isZoomed(on: "B"))
        XCTAssertEqual(zoom.resolutionScale(for: "B"), 2)
    }

    func testBlankSideIsNeverZoomed() {
        var zoom = PairedPageZoom()
        XCTAssertFalse(zoom.isZoomed(on: nil))
        zoom.zoomChanged(true, on: "A")
        XCTAssertFalse(zoom.isZoomed(on: nil))
    }
}
