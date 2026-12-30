import BookqCore
import SwiftUI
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
            pageMode: .single)
        return .init(work: work, currentIdx: 0, pageAR: [:], lastAR: 0.7,
                     landscapeSpread: true, urlFor: { _ in nil })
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

    // MARK: - Long strips

    /// Takes the reader's commands and never comes to rest.
    private final class SlidingEngine: ReaderEngine {
        var steps: [(offset: CGFloat, animated: Bool)] = []
        func reloadLayout(scrollTo spread: Int) {}
        func scroll(to spread: Int, animated: Bool) {}
        func resetZoom(animated: Bool) {}
        func pageGeometryChanged() {}
        func scrollStrip(to offset: CGFloat, animated: Bool) { steps.append((offset, animated)) }
    }

    private func stripView(in view: UIView) -> LongStripView? {
        view as? LongStripView ?? view.subviews.lazy.compactMap { self.stripView(in: $0) }.first
    }

    func testTheExternalScreenFollowsTheDepth() async throws {
        let monitor = CGSize(width: 1920, height: 1080)
        let ratio: CGFloat = 400 / 6000

        // What the monitor draws at a depth.
        var presentation = makePresentation()
        presentation.work = presentation.work.regrouped(longStrips: [0])
        presentation.pageAR = [0: ratio]
        presentation.urlFor = { _ in URL(string: "http://unit.test/view/w/1.jpg") }
        presentation.stripDepth = 0.5
        let host = UIHostingController(rootView: ExternalReaderView(p: presentation))
        let window = UIWindow(frame: CGRect(origin: .zero, size: monitor))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        func draw(_ new: ExternalDisplayStore.Presentation) async throws -> LongStripView {
            host.rootView = ExternalReaderView(p: new)
            await settle(0.1)
            window.layoutIfNeeded()
            return try XCTUnwrap(stripView(in: host.view))
        }
        let half = try await draw(presentation)
        XCTAssertEqual(half.bounds.size, monitor)
        XCTAssertEqual(try XCTUnwrap(half.content).layout.width, 972, accuracy: 0.001)
        XCTAssertEqual(half.scrollView.contentSize.height, 14580, accuracy: 0.001)
        XCTAssertEqual(half.offset, 7290, accuracy: 0.001)
        let piece = try XCTUnwrap(half.pieces.values.first)
        XCTAssertEqual(piece.convert(piece.bounds, to: half).midX, 960, accuracy: 0.5,
                       "the strip is not in the middle")
        presentation.stripDepth = 0.99
        let end = try await draw(presentation)
        XCTAssertEqual(end.offset, 13500, accuracy: 0.001)

        // What the reader tells it, and how far a step goes meanwhile.
        StubURLProtocol.reset()
        defer { StubURLProtocol.reset() }
        let suite = "ExternalDisplayTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: root) }
        let pipeline = ImagePipeline(diskRoot: root, memoryLimitBytes: 1 << 20, aspectRatioFile: nil)
        let api = StubURLProtocol.api()
        pipeline.recordPixelSize(CGSize(width: 400, height: 6000),
                                 for: api.pageURL(folder: "Book", name: "1.jpg", original: false),
                                 generation: pipeline.aspectRatioGeneration)
        let store = ExternalDisplayStore()
        store.markAccessoryPresented()
        store.contentResized(to: monitor, scale: 1)
        let tree = [TreeNode(name: "Book", type: "folder",
                             children: [TreeNode(name: "1.jpg", type: "image")])]
        let progress = ReadingProgressStore(scopeProvider: { suite })
        defer {
            UserDefaults.standard.removeObject(
                forKey: ReadingProgressStore.storageKey(scope: suite))
        }
        let session = ReaderSession(
            path: "Book",
            deps: .init(api: api, tree: tree, progress: progress,
                        offline: OfflineStore(apiProvider: { nil }, root: root),
                        originalImages: false, external: store, pipeline: pipeline),
            prefs: ReaderPreferences(defaults: defaults))
        let engine = SlidingEngine()
        session.engine = engine
        await session.load(viewport: CGSize(width: 402, height: 874))
        defer { session.close() }
        XCTAssertEqual(try XCTUnwrap(session.strips.layout(ofPage: 0)).window, 446.7, accuracy: 0.05)
        XCTAssertEqual(store.presentation?.stripDepth, 0)
        for (step, offset) in [380, 759].enumerated() {
            session.turn(.next)
            XCTAssertEqual(engine.steps.count, step + 1)
            XCTAssertEqual(engine.steps.last?.offset, CGFloat(offset))
            XCTAssertEqual(engine.steps.last?.animated, true)
            let depth = try XCTUnwrap(store.presentation?.stripDepth)
            XCTAssertEqual(depth, Double(offset) / 6030, accuracy: 1e-9)
        }

        // Under a finger it follows all the way.
        session.stripMoved(to: 1000)
        XCTAssertEqual(try XCTUnwrap(store.presentation?.stripDepth), 1000.0 / 6030, accuracy: 1e-9)

        // Without the monitor a step is a screen of the phone again.
        store.screenLost()
        XCTAssertEqual(try XCTUnwrap(session.strips.layout(ofPage: 0)).window, 874)
        session.turn(.next)
        XCTAssertEqual(engine.steps.last?.offset, 1486)

        // The device cuts the margins off (8% and 6%), the monitor does not.
        StubURLProtocol.handler = { request in
            switch request.url?.path {
            case "/api/v1/works":
                return StubURLProtocol.json(["works": [["id": "Book", "title": "Book", "books": [
                    ["path": "Book", "label": "Book", "kind": "volume", "pages": 1]
                        as [String: Any]]] as [String: Any]]])
            case "/api/v1/book":
                return StubURLProtocol.json([
                    "path": "Book", "complete": true,
                    "parts": [["path": "Book", "title": "Book", "pages": 1] as [String: Any]],
                    "pages": [["n": "1.jpg", "v": "1", "w": 400, "h": 6000,
                               "trim": [0.08, 0.06, 0.08, 0.06]] as [String: Any]]])
            default: return StubURLProtocol.json([:], status: 404)
            }
        }
        let facts = BookFactsStore(apiProvider: { api }, scopeProvider: { suite },
                                   root: root.appendingPathComponent("facts"))
        facts.open("Book", onScreen: true)
        let isMeasured = await eventually { facts.facts(for: "Book") != nil }
        XCTAssertTrue(isMeasured)
        let second = ExternalDisplayStore()
        second.markAccessoryPresented()
        second.contentResized(to: monitor, scale: 1)
        let cut = ReaderSession(
            path: "Book",
            deps: .init(api: api, tree: tree, progress: progress,
                        offline: OfflineStore(apiProvider: { nil }, root: root),
                        originalImages: false, external: second, pipeline: pipeline,
                        bookFacts: facts),
            prefs: ReaderPreferences(defaults: defaults))
        await cut.load(viewport: CGSize(width: 402, height: 874))
        defer { cut.close() }
        let layout = try XCTUnwrap(cut.strips.layout(ofPage: 0))
        XCTAssertEqual(layout.window, 517.0, accuracy: 0.05)
        XCTAssertEqual(Array(layout.stops.prefix(3)), [0, 439, 879])
        cut.stripMoved(to: layout.offset(atDepth: 0.25))
        XCTAssertEqual(try XCTUnwrap(cut.strips.depth), 0.25, accuracy: 1e-9)
        presentation.stripDepth = try XCTUnwrap(second.presentation?.stripDepth)
        XCTAssertEqual(presentation.stripDepth, 0.274, accuracy: 1e-9)
        let beside = try await draw(presentation)
        // On a whole pixel of the monitor, which has one to a point.
        XCTAssertEqual(beside.offset, 3994.9, accuracy: 0.5)
        // Told anew, not only when it is moved.
        cut.stripRested()
        cut.publishExternal()
        XCTAssertEqual(try XCTUnwrap(second.presentation?.stripDepth), 0.274, accuracy: 1e-9)

        // What the monitor will draw is fetched ahead for it: at 0.05 of what
        // is left it begins at 1359 of 14580, in the second of 14 pieces.
        cut.stripMoved(to: layout.offset(atDepth: 0.05))
        let ahead = cut.projectedRequests(ofPage: 0).compactMap(\.target.piece)
        XCTAssertEqual(ahead, [1, 2].map { .init(index: $0, count: 14) })
    }

    // MARK: - Pairs

    /// The device is held upright; the monitor pairs the pages as the device
    /// would on its side: by the volume's facts and the reader's correction.
    func testProjectionUsesTheSamePairs() async throws {
        let server = PreviewServer([.init("Book", pages: 9)])
        server.start()
        let device = PreviewHarness.makeDevice()
        let app = PreviewHarness(server, device: device)
        let notes = ReaderNotesStore(scopeProvider: { app.scope })
        let suite = "ExternalDisplayTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            UserDefaults.standard.removeObject(
                forKey: ReaderNotesStore.storageKey(scope: app.scope))
            app.end()
            try? FileManager.default.removeItem(at: device)
            StubURLProtocol.reset()
        }
        await app.keepFacts("Book")
        let store = ExternalDisplayStore()
        let session = ReaderSession(
            path: "Book",
            deps: .init(api: app.api, tree: app.tree(), progress: app.progress,
                        offline: app.offline, originalImages: false, external: store,
                        pipeline: app.pipeline, bookFacts: app.facts, notes: notes),
            prefs: ReaderPreferences(defaults: defaults))
        await session.load(viewport: CGSize(width: 402, height: 874))
        defer { session.close() }
        func projected() throws -> [[Int]] {
            try XCTUnwrap(store.presentation).work(in: CGSize(width: 1920, height: 1080)).spreads
        }
        XCTAssertEqual(try projected(), [[0], [1, 2], [3, 4], [5, 6], [7, 8]])
        notes.set([("pin/Book/p04.jpg", .string("together"))])
        let onMonitor = try projected()
        XCTAssertEqual(onMonitor, [[0], [1], [2, 3], [4, 5], [6, 7], [8]])
        XCTAssertEqual(session.work?.spreads.count, 9)
        session.viewportChanged(CGSize(width: 874, height: 402))
        XCTAssertEqual(session.work?.spreads, onMonitor)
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
