import BookqCore
import XCTest
@testable import Bookq

/// External-display projection: presentation lifecycle, accessory
/// availability tracking, best-mode selection, and the shared
/// spread-fit/pageMode helpers.
@MainActor
final class ExternalDisplayTests: XCTestCase {
    private func makePresentation() -> ExternalDisplayStore.Presentation {
        let work = ReaderWork.assemble(
            clickedPath: "w",
            chapters: [ReaderChapter(name: "w", fullPath: "w",
                                     images: [PageRef(name: "1.jpg", folder: "w")])],
            pageMode: .single, spreadOffset: 0)
        return .init(work: work, currentIdx: 0, pageAR: [:], lastAR: 0.7,
                     spreadOffset: 0, landscapeSpread: true, urlFor: { _ in nil })
    }

    // MARK: - Neighbour pages

    /// A single landscape page shows its neighbours only while the
    /// reader's 「単ページで前後のページを見せる」 is on — the projection drew
    /// them regardless of the setting.
    func testNeighboursFollowTheReaderSetting() {
        let landscape = CGSize(width: 1920, height: 1080)
        XCTAssertTrue(ExternalReaderView.showsNeighbors(
            pageMode: .single, landscapePeek: true, in: landscape))
        XCTAssertFalse(ExternalReaderView.showsNeighbors(
            pageMode: .single, landscapePeek: false, in: landscape))
        XCTAssertFalse(ExternalReaderView.showsNeighbors(
            pageMode: .spread, landscapePeek: true, in: landscape))
        XCTAssertFalse(ExternalReaderView.showsNeighbors(
            pageMode: .single, landscapePeek: true, in: CGSize(width: 1080, height: 1920)))
    }

    // MARK: - Page seams

    /// The projection's seams (between the pages of a spread, around the
    /// side previews) are one pixel of the external screen, like the
    /// device reader's — not the fixed 5 pt / 10 pt they used to be.
    func testExternalGapIsOneDevicePixel() {
        XCTAssertEqual(ExternalReaderView.gap(scale: 1), 1)
        XCTAssertEqual(ExternalReaderView.gap(scale: 2), 0.5)
        XCTAssertEqual(ExternalReaderView.gap(scale: 3), 1.0 / 3, accuracy: 1e-9)
        XCTAssertEqual(ExternalReaderView.gap(scale: 2), ReaderSession.pageGap(scale: 2))
    }

    // MARK: - Presentation lifecycle

    func testPresentationPublishAndEnd() {
        let s = ExternalDisplayStore()
        XCTAssertNil(s.presentation)
        s.updatePresentation(makePresentation())
        XCTAssertNotNil(s.presentation)
        s.endPresentation()
        XCTAssertNil(s.presentation)
    }

    func testAccessoryAvailabilityTracking() {
        let s = ExternalDisplayStore()
        XCTAssertFalse(s.accessoryAvailable)
        s.accessoryAvailabilityChanged(true)
        XCTAssertTrue(s.accessoryAvailable)
        s.accessoryAvailabilityChanged(false)
        XCTAssertFalse(s.accessoryAvailable)
    }

    func testAccessoryPresentedAndLost() {
        let s = ExternalDisplayStore()
        s.markAccessoryPresented()
        XCTAssertTrue(s.connected)
        s.screenLost()
        XCTAssertFalse(s.connected)
        XCTAssertNil(s.externalScreen)
    }

    func testUserEnabledDefaultsTrue() {
        XCTAssertTrue(ExternalDisplayStore().userEnabled)
    }

    // MARK: - bestMode

    func testBestModePicksMostPixels() {
        let modes = [
            ExternalDisplayStore.ModeRef(size: CGSize(width: 1920, height: 1080),
                                         pixelAspectRatio: 1),
            ExternalDisplayStore.ModeRef(size: CGSize(width: 3840, height: 2160),
                                         pixelAspectRatio: 1),
            ExternalDisplayStore.ModeRef(size: CGSize(width: 2560, height: 1440),
                                         pixelAspectRatio: 1),
        ]
        XCTAssertEqual(ExternalDisplayStore.bestModeIndex(modes), 1)
    }

    func testBestModeAccountsForPixelAspectRatio() {
        // A 1920×1080pt @2x mode (3840×2160px) beats a 3000×2000pt @1x mode.
        let modes = [
            ExternalDisplayStore.ModeRef(size: CGSize(width: 1920, height: 1080),
                                         pixelAspectRatio: 2),
            ExternalDisplayStore.ModeRef(size: CGSize(width: 3000, height: 2000),
                                         pixelAspectRatio: 1),
        ]
        XCTAssertEqual(ExternalDisplayStore.bestModeIndex(modes), 0)
    }

    func testBestModeEmpty() {
        XCTAssertNil(ExternalDisplayStore.bestModeIndex([]))
    }

    // MARK: - Shared layout helpers

    func testPageModeRule() {
        XCTAssertEqual(ReaderWork.pageMode(for: CGSize(width: 3840, height: 2160),
                                           landscapeSpread: true), .spread)
        XCTAssertEqual(ReaderWork.pageMode(for: CGSize(width: 2160, height: 3840),
                                           landscapeSpread: true), .single)
        XCTAssertEqual(ReaderWork.pageMode(for: CGSize(width: 3840, height: 2160),
                                           landscapeSpread: false), .single)
    }

    func testSpreadFitHeightBound() {
        // Two AR-0.7 pages on a 4K canvas: height-bound at 2160.
        let fit = ReaderWork.spreadFit(ars: [0.7, 0.7], gap: 5,
                                       in: CGSize(width: 3840, height: 2160))
        XCTAssertEqual(fit.height, 2160, accuracy: 0.001)
        XCTAssertEqual(fit.width, 0.7 * 2160 * 2 + 5, accuracy: 0.001)
    }

    func testSpreadFitWidthClamp() {
        // Wide pages clamp to viewport width and shrink the height.
        let fit = ReaderWork.spreadFit(ars: [1.5, 1.5], gap: 5,
                                       in: CGSize(width: 1920, height: 1080))
        XCTAssertEqual(fit.width, 1920, accuracy: 0.001)
        XCTAssertEqual(fit.height, (1920 - 5) / 3.0, accuracy: 0.001)
    }
}
