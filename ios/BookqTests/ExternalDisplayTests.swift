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
        s.viewportChanged(CGSize(width: 1920, height: 1080))
        XCTAssertTrue(s.connected)
        XCTAssertEqual(s.viewportSize, CGSize(width: 1920, height: 1080))
        s.screenLost()
        XCTAssertFalse(s.connected)
        XCTAssertNil(s.externalScreen)
        XCTAssertNil(s.viewportSize)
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

    // MARK: - Long strip depth (C16)

    /// The external screen shows the same strip at the same depth. This
    /// projection shows the same fraction of the strip as the 446.7 pt
    /// device window, so the stage positions are unchanged.
    func testTheExternalScreenFollowsTheDepth() async {
        let screen = CGSize(width: 1920, height: 1080)
        // 1920×1080: width 972, full height 972 × 15 = 14580.
        let layout = ExternalReaderView.stripLayout(aspect: 400.0 / 6000.0,
                                                    depth: 0.5, in: screen)
        XCTAssertEqual(layout.width, 972, accuracy: 0.001)
        XCTAssertEqual(layout.height, 14580, accuracy: 0.01)
        XCTAssertEqual(layout.offset, 7290, accuracy: 0.01)
        let low = ExternalReaderView.stripLayout(aspect: 400.0 / 6000.0,
                                                 depth: 0.99, in: screen)
        XCTAssertEqual(low.offset, 13500, accuracy: 0.01, "clamped to height − screen")

        let external = ExternalDisplayStore()
        external.markAccessoryPresented()
        external.viewportChanged(screen)
        let deviceSize = CGSize(width: 402, height: 446.7)
        let tree = [TreeNode(name: "book", type: "folder", children: (0..<3).map {
            TreeNode(name: String(format: "p%02d.jpg", $0), type: "image")
        })]
        let suite = "ExternalDisplayTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let prefs = ReaderPreferences(defaults: defaults)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ExternalDisplayTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let progress = ReadingProgressStore(scopeProvider: { "ext.test|anon" })
        let offline = OfflineStore(apiProvider: { nil }, root: root.appendingPathComponent("o"))
        let pipeline = ImagePipeline(diskRoot: root.appendingPathComponent("i"),
                                     memoryLimitBytes: 8 * 1024 * 1024, aspectRatioFile: nil)
        StubURLProtocol.reset()
        defer { StubURLProtocol.reset() }
        let session = ReaderSession(
            path: "book",
            deps: .init(api: StubURLProtocol.api(), tree: tree, progress: progress,
                        offline: offline, originalImages: false, external: external,
                        pipeline: pipeline),
            prefs: prefs)
        await session.load(viewport: deviceSize)
        session.setDisplayScale(3)
        session.pageDidLoad(1, aspectRatio: 400.0 / 6000.0,
                            pixelSize: CGSize(width: 400, height: 6000))
        session.goTo(page: 1, animated: false)

        // Device stages: window 446.7, full 6030 -> 0, 380, 759.
        XCTAssertEqual(Array(session.stripStops.prefix(3)), [0, 380, 759])
        XCTAssertEqual(external.presentation?.stripDepth ?? -1, 0, accuracy: 1e-9)
        session.turn(.next)
        XCTAssertEqual(session.stripPosition, 380, accuracy: 0.01)
        // The presentation's depth moves immediately on the stage step,
        // before any motion finishes.
        let height = session.currentStripGeometry?.displayHeight ?? 0
        XCTAssertGreaterThan(height, 0)
        XCTAssertEqual(external.presentation?.stripDepth ?? -1,
                       Double(session.stripPosition) / Double(height), accuracy: 1e-6)
        session.turn(.next)
        XCTAssertEqual(session.stripPosition, 759, accuracy: 0.01)
        session.close()
    }

    /// A 1920×1080 projection of a 400×6000 strip sees only about 7.4% of
    /// it at once, while a 402×874 device sees about 14.5%. Steps follow
    /// the narrower fraction; without the projection they use the device's
    /// own taller window.
    func testANarrowExternalWindowNarrowsStripStages() async {
        let deviceSize = CGSize(width: 402, height: 874)
        let screen = CGSize(width: 1920, height: 1080)
        let tree = [TreeNode(name: "book", type: "folder", children: (0..<3).map {
            TreeNode(name: String(format: "p%02d.jpg", $0), type: "image")
        })]
        var roots: [URL] = []
        var defaultStores: [(UserDefaults, String)] = []
        defer {
            for root in roots { try? FileManager.default.removeItem(at: root) }
            for (defaults, suite) in defaultStores {
                defaults.removePersistentDomain(forName: suite)
            }
        }
        func makeSession(external: ExternalDisplayStore) -> ReaderSession {
            let suite = "ExternalDisplayTests-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defaultStores.append((defaults, suite))
            let prefs = ReaderPreferences(defaults: defaults)
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("ExternalDisplayTests-\(UUID().uuidString)", isDirectory: true)
            roots.append(root)
            let progressScope = "ext.test|\(UUID().uuidString)"
            let progress = ReadingProgressStore(scopeProvider: { progressScope })
            let offline = OfflineStore(apiProvider: { nil }, root: root.appendingPathComponent("o"))
            let pipeline = ImagePipeline(diskRoot: root.appendingPathComponent("i"),
                                         memoryLimitBytes: 8 * 1024 * 1024,
                                         aspectRatioFile: nil)
            return ReaderSession(
                path: "book",
                deps: .init(api: StubURLProtocol.api(), tree: tree, progress: progress,
                            offline: offline, originalImages: false, external: external,
                            pipeline: pipeline),
                prefs: prefs)
        }
        func openStrip(_ session: ReaderSession) async {
            await session.load(viewport: deviceSize)
            session.setDisplayScale(3)
            session.pageDidLoad(1, aspectRatio: 400.0 / 6000.0,
                                pixelSize: CGSize(width: 400, height: 6000))
            session.goTo(page: 1, animated: false)
        }
        StubURLProtocol.reset()
        defer { StubURLProtocol.reset() }

        // No projection: the device window is 874 pt, so the first stage
        // step is 85% of it.
        let solo = makeSession(external: ExternalDisplayStore())
        await openStrip(solo)
        XCTAssertEqual(Array(solo.stripStops.prefix(2)), [0, 743])
        solo.turn(.next)
        XCTAssertEqual(solo.stripPosition, 743, accuracy: 0.01)
        solo.close()

        // The projection's narrower visible fraction converts to about
        // 446.7 device-strip points, halving the first step.
        let external = ExternalDisplayStore()
        external.markAccessoryPresented()
        external.viewportChanged(screen)
        let projected = makeSession(external: external)
        await openStrip(projected)
        XCTAssertEqual(Array(projected.stripStops.prefix(3)), [0, 380, 759])
        projected.turn(.next)
        XCTAssertEqual(projected.stripPosition, 380, accuracy: 0.01)

        // The final logical stage is deeper than the device can place its
        // own window. The device view clamps at its bottom, while the depth
        // still puts the projection exactly at its bottom rather than
        // skipping the intervening band.
        let stops = projected.stripStops
        if stops.count > 2 {
            for _ in 2..<stops.count { projected.turn(.next) }
        }
        let deviceHeight = projected.currentStripGeometry?.displayHeight ?? 0
        XCTAssertEqual(deviceHeight, 6030, accuracy: 0.01)
        XCTAssertEqual(projected.stripPosition, 5156, accuracy: 0.01,
                       "the device window itself remains clamped")
        let logical = projected.stripDepth * Double(deviceHeight)
        XCTAssertEqual(logical, Double(stops.last ?? -1), accuracy: 1.0)
        let layout = ExternalReaderView.stripLayout(aspect: 400.0 / 6000.0,
                                                    depth: projected.stripDepth,
                                                    in: screen)
        XCTAssertEqual(layout.offset, 13500, accuracy: 2.0)
        projected.close()
    }
}
