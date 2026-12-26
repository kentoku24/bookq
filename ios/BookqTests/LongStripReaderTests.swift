import BookqCore
import UIKit
import XCTest
@testable import Bookq

@MainActor
final class LongStripReaderTests: XCTestCase {
    private let portrait = CGSize(width: 402, height: 874)
    private let landscape = CGSize(width: 874, height: 402)
    private var suiteName = ""
    private var defaults: UserDefaults!
    private var scope = "long-strip.test|reader@example.com"
    private var progress: ReadingProgressStore!
    private var offline: OfflineStore!
    private var pipeline: ImagePipeline!
    private var root: URL!
    private var prefs: ReaderPreferences!
    private var opened: [(ReaderSession, ReaderPagerController)] = []

    override func setUp() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.handler = { _ in StubURLProtocol.json([:], status: 404) }
        suiteName = "LongStripReaderTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        prefs = ReaderPreferences(defaults: defaults)
        scope = "long-strip.test|reader@example.com"
        UserDefaults.standard.removeObject(forKey: ReadingProgressStore.storageKey(scope: scope))
        progress = ReadingProgressStore(scopeProvider: { self.scope })
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("LongStripReaderTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        offline = OfflineStore(apiProvider: { nil }, root: root.appendingPathComponent("offline"))
        pipeline = ImagePipeline(diskRoot: root.appendingPathComponent("images"),
                                 memoryLimitBytes: 64 * 1024 * 1024, aspectRatioFile: nil)
    }

    override func tearDown() async throws {
        for (session, controller) in opened {
            controller.teardown()
            session.close()
        }
        opened = []
        defaults.removePersistentDomain(forName: suiteName)
        UserDefaults.standard.removeObject(forKey: ReadingProgressStore.storageKey(scope: scope))
        try? FileManager.default.removeItem(at: root)
        StubURLProtocol.reset()
    }

    // MARK: - Helpers

    private func leaf(_ name: String, pages: Int) -> TreeNode {
        TreeNode(name: name, type: "folder", children: (0..<pages).map {
            TreeNode(name: String(format: "p%02d.jpg", $0), type: "image")
        })
    }

    private func makeSession(path: String, tree: [TreeNode], api: BookqAPI? = StubURLProtocol.api(),
                             fromStart: Bool = false,
                             external: ExternalDisplayStore? = nil,
                             engine: (any ReaderEngine)? = nil,
                             depthScope: String? = nil,
                             depthStore: StripDepthStore? = nil,
                             facts: BookFactsStore? = nil,
                             progressStore: ReadingProgressStore? = nil) -> ReaderSession {
        let session = ReaderSession(
            path: path,
            deps: .init(api: api, tree: tree, progress: progressStore ?? progress,
                        offline: offline, originalImages: false, external: external,
                        pipeline: pipeline,
                        facts: facts,
                        stripDepth: depthStore ?? StripDepthStore(
                            scopeProvider: { depthScope ?? "depth.test|\(self.scope)" },
                            defaults: defaults)),
            prefs: prefs, startFromBeginning: fromStart)
        session.engine = engine
        return session
    }

    private func waitUntil(timeout: TimeInterval = 10,
                           _ condition: () -> Bool,
                           file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        if condition() { return }
        XCTFail("condition not met within \(timeout)s", file: file, line: line)
    }

    private func factsStore(handler: @escaping (URLRequest) -> StubURLProtocol.Response)
        -> BookFactsStore {
        StubURLProtocol.handler = handler
        return BookFactsStore(apiProvider: { StubURLProtocol.api() },
                              scopeProvider: { self.scope },
                              defaults: defaults)
    }

    private func worksJSON(path: String, pages: Int) -> [String: Any] {
        ["works": [[
            "id": "w", "title": "W", "folder": "", "roots": [path],
            "books": [["path": path, "label": "1", "kind": "volume",
                       "pages": pages, "cover": "", "v": "1", "added": 0]],
        ]]]
    }

    private func factsJSON(path: String, pages: [[String: Any]]) -> [String: Any] {
        ["path": path, "complete": true,
         "parts": [["path": path, "title": "", "pages": pages.count]],
         "pages": pages]
    }

    private func pageJSON(_ name: String, w: Int, h: Int, cuts: [Double] = []) -> [String: Any] {
        var d: [String: Any] = ["n": name, "v": "1", "w": w, "h": h]
        if !cuts.isEmpty { d["cuts"] = cuts }
        return d
    }

    /// Install exact dimensions without a server (the decode callback's path).
    private func learn(_ session: ReaderSession, page: Int, w: Int, h: Int) {
        let ar = CGFloat(w) / CGFloat(h)
        session.pageDidLoad(page, aspectRatio: ar, pixelSize: CGSize(width: w, height: h))
    }

    // MARK: - C1

    func testAnUnknownPageBesideALongStripIsOrdinary() async {
        let tree = [leaf("book", pages: 2)]
        let session = makeSession(path: "book", tree: tree)
        await session.load(viewport: portrait)
        learn(session, page: 0, w: 400, h: 6000)
        XCTAssertTrue(session.isLongStripPage(0))
        XCTAssertFalse(session.isLongStripPage(1), "unknown dimensions are ordinary")
        XCTAssertEqual(session.lastAR, 0.7, accuracy: 1e-9,
                       "a long strip's ratio is never lastAR")
        XCTAssertEqual(session.aspectRatio(ofPage: 1), 0.7, accuracy: 1e-9)
        XCTAssertNil(session.knownAspectRatio(ofPage: 1))
        XCTAssertEqual(session.pageAR[0] ?? 0, 400.0 / 6000.0, accuracy: 1e-9)
    }

    // MARK: - C3, C4

    private func makeJPEG(width: Int, height: Int, at url: URL) throws {
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                            bytesPerRow: 0, space: cs,
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(red: 0.4, green: 0.6, blue: 0.6, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = ctx.makeImage()!
        let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, image,
                                   [kCGImageDestinationLossyCompressionQuality: 0.5] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
    }

    private func configureOfflinePipeline(pages: [Int: CGSize]) throws {
        let dir = root.appendingPathComponent("pages", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (i, size) in pages {
            let url = dir.appendingPathComponent(String(format: "p%02d.jpg", i))
            try makeJPEG(width: Int(size.width), height: Int(size.height), at: url)
        }
        pipeline.configure(ImagePipeline.Configuration(
            scope: scope,
            fetch: { _, _ in throw URLError(.notConnectedToInternet) },
            offlineFile: { dir.appendingPathComponent($0.lastPathComponent) }))
    }

    private func openedController(_ session: ReaderSession, size: CGSize) -> ReaderPagerController {
        let controller = ReaderPagerController(session: session, onClose: {})
        opened.append((session, controller))
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(origin: .zero, size: size)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        return controller
    }

    private func layOut(_ controller: ReaderPagerController, _ size: CGSize) {
        controller.view.frame = CGRect(origin: .zero, size: size)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
    }

    func testPicturesKeepTheirWidthAndOnlyNearbyOnesAreHeld() async throws {
        // 400 × 6000: visible horizontal pixels must be 400 (not 179).
        try configureOfflinePipeline(pages: [0: CGSize(width: 80, height: 120),
                                             1: CGSize(width: 400, height: 6000),
                                             2: CGSize(width: 80, height: 120)])
        let tree = [leaf("book", pages: 3)]
        let session = makeSession(path: "book", tree: tree)
        session.setDisplayScale(3)
        let controller = openedController(session, size: portrait)
        await session.load(viewport: portrait)
        layOut(controller, portrait)
        learn(session, page: 1, w: 400, h: 6000)
        session.goTo(page: 1, animated: false)
        layOut(controller, portrait)
        await waitUntil(timeout: 30) { controller.stripSlicesLoaded }
        let widths = controller.stripSliceViews.values.compactMap { view -> Int? in
            guard let image = view.displayedImage else { return nil }
            return Int((image.size.width * image.scale).rounded())
        }
        XCTAssertEqual(widths.max(), 400, "the visible strip keeps its 400 pixels")
        // C2: centred, display width 402 = screen width.
        let slice = try XCTUnwrap(controller.stripSliceViews.values.first)
        XCTAssertEqual(slice.frame.width, 402, accuracy: 0.01)
        XCTAssertEqual(slice.frame.midX, portrait.width / 2, accuracy: 0.01)
        controller.teardown()
        session.close()
        opened.removeAll { $0.1 === controller }

        // 1600 × 20000: at least 1206 px wide, and only a few screens held.
        try configureOfflinePipeline(pages: [0: CGSize(width: 1600, height: 20000)])
        let bigTree = [leaf("big", pages: 1)]
        let big = makeSession(path: "big", tree: bigTree)
        big.setDisplayScale(3)
        let bigController = openedController(big, size: portrait)
        await big.load(viewport: portrait)
        layOut(bigController, portrait)
        learn(big, page: 0, w: 1600, h: 20000)
        bigController.reloadLayout(scrollTo: 0)
        layOut(bigController, portrait)
        let stops = big.stripStops
        XCTAssertGreaterThan(stops.count, 1)
        var maxHeld = 0
        var sawWide = false
        for (i, stop) in stops.enumerated() {
            if i > 0 { big.turn(.next) }
            XCTAssertEqual(big.stripPosition, stop, accuracy: 1.0)
            await waitUntil(timeout: 40) { bigController.stripSlicesLoaded }
            let widths = bigController.stripSliceViews.values.compactMap { view -> Int? in
                guard let image = view.displayedImage else { return nil }
                return Int((image.size.width * image.scale).rounded())
            }
            if let w = widths.max(), w >= 1206 { sawWide = true }
            maxHeld = max(maxHeld, bigController.heldStripPixelCount)
        }
        XCTAssertTrue(sawWide, "1600×20000 keeps at least 1206 px across")
        XCTAssertGreaterThan(maxHeld, 0)
        XCTAssertLessThanOrEqual(maxHeld, 1206 * 2622 * 5,
                                 "held bitmaps must stay within 5 screens")
    }

    /// A user swipe can settle without the midpoint report that normally
    /// prepares the landing page (the custom release rule may commit well
    /// before half a slot). The settle itself must reconcile the pager's
    /// visible presentation with the page kind: a known long-strip page
    /// gets its vertical strip even when that transient report was missed.
    func testAHorizontalSwipeSettleInitializesTheStrip() async {
        let tree = [leaf("book", pages: 3)]
        let session = makeSession(path: "book", tree: tree)
        let controller = openedController(session, size: portrait)
        await session.load(viewport: portrait)
        layOut(controller, portrait)
        learn(session, page: 1, w: 400, h: 6000)
        session.goTo(page: 0, animated: false)
        layOut(controller, portrait)
        XCTAssertTrue(controller.stripScrollView.isHidden)

        let count = session.work?.spreads.count ?? 0
        let target = session.work?.spreadOf(1) ?? 1
        let slot = prefs.direction == .rightToLeft ? count - 1 - target : target
        let pitch = controller.pagerScrollView.bounds.width
        XCTAssertGreaterThan(pitch, 0)
        let pager = controller.pagerScrollView
        // Move the pager without the scroll callbacks a real missed report
        // would have produced, then deliver only the settle callback.
        pager.delegate = nil
        pager.contentOffset = CGPoint(x: CGFloat(slot) * pitch, y: 0)
        pager.delegate = controller
        controller.scrollViewDidEndDecelerating(pager)

        XCTAssertEqual(session.currentIdx, 1)
        XCTAssertFalse(controller.stripScrollView.isHidden,
                       "the settled long page is still the empty pager")
        XCTAssertGreaterThan(controller.stripScrollView.contentSize.height,
                             portrait.height)
    }

    // MARK: - C5, C6, C7

    func testStepsThenTurns() async {
        let tree = [leaf("book", pages: 3)]
        let session = makeSession(path: "book", tree: tree)
        await session.load(viewport: portrait)
        learn(session, page: 1, w: 400, h: 6000)
        session.goTo(page: 1, animated: false)
        XCTAssertEqual(session.counterText, "2 / 3")
        XCTAssertEqual(session.stripPosition, 0)
        let expected: [CGFloat] = [743, 1486, 2229, 2972, 3715, 4457, 5156]
        for p in expected {
            session.turn(.next)
            XCTAssertEqual(session.stripPosition, p, accuracy: 0.01)
            XCTAssertEqual(session.counterText, "2 / 3")
            XCTAssertEqual(session.currentIdx, 1)
            XCTAssertFalse(session.chromeVisible)
        }
        session.turn(.next)
        XCTAssertEqual(session.counterText, "3 / 3")
        session.turn(.previous)
        XCTAssertEqual(session.counterText, "2 / 3")
        XCTAssertEqual(session.stripPosition, 5156, accuracy: 0.01)
        for p in [4457, 3715, 2972, 2229, 1486, 743, 0] {
            session.turn(.previous)
            XCTAssertEqual(session.stripPosition, CGFloat(p), accuracy: 0.01)
            XCTAssertEqual(session.counterText, "2 / 3")
        }
        session.turn(.previous)
        XCTAssertEqual(session.counterText, "1 / 3")

        // The strip as the last page: the 8th next shows the end card.
        let lastSession = makeSession(path: "last", tree: [leaf("last", pages: 3)])
        await lastSession.load(viewport: portrait)
        learn(lastSession, page: 2, w: 400, h: 6000)
        lastSession.goTo(page: 2, animated: false)
        for _ in 0..<7 { lastSession.turn(.next) }
        XCTAssertEqual(lastSession.stripPosition, 5156, accuracy: 0.01)
        XCTAssertFalse(lastSession.endReached)
        lastSession.turn(.next)
        XCTAssertTrue(lastSession.endReached, "the end card after the last stage")
        XCTAssertEqual(lastSession.counterText, "3 / 3")
        XCTAssertEqual(lastSession.stripPosition, 5156, accuracy: 0.01)
    }

    /// Rotation clamps only what the smaller window can show, never the
    /// depth the reader chose. Landscape end is deeper than portrait can
    /// place at its top; rotating through portrait and back must land on
    /// the original stage again when the reader never scrolled there.
    func testRotationRoundTripKeepsTheChosenDepth() async {
        let session = makeSession(path: "one", tree: [leaf("one", pages: 1)])
        await session.load(viewport: landscape)
        learn(session, page: 0, w: 400, h: 6000)
        XCTAssertGreaterThan(session.stripStops.count, 1)
        for _ in 1..<session.stripStops.count { session.turn(.next) }
        let endPosition = session.stripPosition
        let endDepth = session.stripDepth
        XCTAssertEqual(endPosition, 6798, accuracy: 0.01)
        XCTAssertEqual(endDepth, 6798.0 / 7200.0, accuracy: 1e-6)

        session.viewportChanged(portrait)
        XCTAssertEqual(session.stripPosition, 5156, accuracy: 0.01,
                       "the portrait window itself is clamped")
        XCTAssertEqual(session.stripDepth, endDepth, accuracy: 1e-9,
                       "clamping the window rewrote the chosen depth")
        session.viewportChanged(landscape)
        XCTAssertEqual(session.stripPosition, endPosition, accuracy: 0.01)
        XCTAssertEqual(session.stripDepth, endDepth, accuracy: 1e-9)
        session.close()
    }

    // MARK: - C9

    func testATapOnAMovingStripOnlyStopsIt() async {
        let session = makeSession(path: "book", tree: [leaf("book", pages: 3)])
        let controller = openedController(session, size: portrait)
        await session.load(viewport: portrait)
        learn(session, page: 1, w: 400, h: 6000)
        session.goTo(page: 1, animated: false)
        layOut(controller, portrait)
        XCTAssertFalse(controller.stripScrollView.isHidden)
        controller.stripMovingOverride = true
        controller.performTapForTesting(normalizedX: 0.15)
        XCTAssertEqual(session.stripPosition, 0, accuracy: 0.01)
        XCTAssertEqual(session.currentIdx, 1)
        XCTAssertEqual(session.counterText, "2 / 3")
        controller.stripMovingOverride = false
        controller.performTapForTesting(normalizedX: 0.15)
        XCTAssertEqual(session.stripPosition, 743, accuracy: 0.01)
        XCTAssertEqual(session.currentIdx, 1)
        XCTAssertEqual(session.counterText, "2 / 3")
    }

    // MARK: - C10

    func testALongStripIsNotMagnified() async {
        let session = makeSession(path: "book", tree: [leaf("book", pages: 3)])
        let controller = openedController(session, size: portrait)
        await session.load(viewport: portrait)
        learn(session, page: 1, w: 400, h: 6000)
        learn(session, page: 2, w: 80, h: 120)
        session.goTo(page: 1, animated: false)
        layOut(controller, portrait)
        XCTAssertEqual(controller.zoomScrollView.maximumZoomScale, 1,
                       "a long strip is never magnified")
        let beforeChrome = session.chromeVisible
        let beforePosition = session.stripPosition
        controller.performTapForTesting(normalizedX: 0.5)
        XCTAssertNotEqual(session.chromeVisible, beforeChrome)
        XCTAssertEqual(session.stripPosition, beforePosition)
        controller.pinchForTesting(relativeScale: 0.5)
        XCTAssertTrue(session.overviewPresented, "pinch-in opens the page list")
        session.overviewPresented = false

        session.goTo(page: 2, animated: false)
        layOut(controller, portrait)
        XCTAssertEqual(controller.zoomScrollView.maximumZoomScale, 4,
                       "ordinary pages zoom again")
    }

    // MARK: - C11

    func testTheDepthIsKeptPerAccount() async throws {
        let store = StripDepthStore(scopeProvider: { "depth.test|\(self.scope)" },
                                    defaults: defaults)
        let tree = [leaf("book", pages: 3)]
        func longSession(path: String = "book", tree: [TreeNode]? = nil,
                         fromStart: Bool = false,
                         depth: StripDepthStore? = nil) -> ReaderSession {
            makeSession(path: path, tree: tree ?? self.leafTreeForPath(path),
                        fromStart: fromStart, depthScope: "depth.test|\(self.scope)",
                        depthStore: depth ?? store)
        }
        let first = longSession(tree: tree)
        await first.load(viewport: portrait)
        learn(first, page: 1, w: 400, h: 6000)
        first.goTo(page: 1, animated: false)
        first.turn(.next)
        first.turn(.next)
        XCTAssertEqual(first.stripPosition, 1486, accuracy: 0.01)
        first.close()

        let again = longSession(tree: tree)
        await again.load(viewport: portrait)
        learn(again, page: 1, w: 400, h: 6000)
        XCTAssertEqual(again.currentIdx, 1)
        XCTAssertEqual(again.stripPosition, 1486, accuracy: 0.01)

        // Another account on the same server sees none of it.
        let otherStore = StripDepthStore(scopeProvider: { "depth.test|other@example.com" },
                                         defaults: defaults)
        let other = makeSession(path: "book", tree: tree, depthStore: otherStore)
        await other.load(viewport: portrait)
        learn(other, page: 1, w: 400, h: 6000)
        XCTAssertEqual(other.currentIdx, 1)
        XCTAssertEqual(other.stripPosition, 0, accuracy: 0.01)

        // NFC and NFD chapter paths are different chapters (byte compare).
        let nfcPath = "w/ガ"
        let nfdPath = "w/カ\u{3099}"
        XCTAssertFalse(ServerPath.same(nfcPath, nfdPath))
        func chapterTree(_ path: String) -> [TreeNode] {
            let name = String(path.split(separator: "/").last!)
            let parent = "w"
            return [TreeNode(name: parent, type: "folder", children: [
                leaf(name, pages: 3),
            ])]
        }
        let nfc = makeSession(path: nfcPath, tree: chapterTree(nfcPath), depthStore: store)
        await nfc.load(viewport: portrait)
        learn(nfc, page: 1, w: 400, h: 6000)
        nfc.goTo(page: 1, animated: false)
        nfc.turn(.next); nfc.turn(.next)
        XCTAssertEqual(nfc.stripPosition, 1486, accuracy: 0.01)
        nfc.close()
        let nfd = makeSession(path: nfdPath, tree: chapterTree(nfdPath), depthStore: store)
        await nfd.load(viewport: portrait)
        learn(nfd, page: 1, w: 400, h: 6000)
        nfd.goTo(page: 1, animated: false)
        XCTAssertEqual(nfd.stripPosition, 0, accuracy: 0.01, "NFD chapter is another chapter")
        nfd.close()

        // 「最初から読む」 ignores the kept depth.
        let fromStart = makeSession(path: "book", tree: tree, fromStart: true,
                                    depthStore: store)
        await fromStart.load(viewport: portrait)
        learn(fromStart, page: 1, w: 400, h: 6000)
        // fromStart opens page 0; navigate onto the kept page must not inherit
        // the saved depth on a fresh open either: reopen the book with its
        // first page long for the strict case.
        XCTAssertEqual(fromStart.stripPosition, 0, accuracy: 0.01)
        fromStart.close()
        let firstLongTree = [leaf("first", pages: 2)]
        let firstLongStore = StripDepthStore(scopeProvider: { "depth.test|first" },
                                             defaults: defaults)
        let seed = makeSession(path: "first", tree: firstLongTree,
                               depthStore: firstLongStore)
        await seed.load(viewport: portrait)
        learn(seed, page: 0, w: 400, h: 6000)
        seed.turn(.next); seed.turn(.next)
        XCTAssertEqual(seed.stripPosition, 1486, accuracy: 0.01)
        seed.close()
        let normal = makeSession(path: "first", tree: firstLongTree,
                                 depthStore: firstLongStore)
        await normal.load(viewport: portrait)
        learn(normal, page: 0, w: 400, h: 6000)
        XCTAssertEqual(normal.stripPosition, 1486, accuracy: 0.01)
        normal.close()
        let beginning = makeSession(path: "first", tree: firstLongTree,
                                    fromStart: true, depthStore: firstLongStore)
        await beginning.load(viewport: portrait)
        learn(beginning, page: 0, w: 400, h: 6000)
        XCTAssertEqual(beginning.stripPosition, 0, accuracy: 0.01)
        beginning.close()

        // Turning to another page clears the kept depth; coming back follows
        // the stage rule (backwards into the strip starts at its last stage).
        let backTree = [leaf("book", pages: 3)]
        let backStore = StripDepthStore(scopeProvider: { "depth.test|back" },
                                        defaults: defaults)
        let back = makeSession(path: "book", tree: backTree, depthStore: backStore)
        await back.load(viewport: portrait)
        learn(back, page: 1, w: 400, h: 6000)
        back.goTo(page: 1, animated: false)
        back.turn(.next); back.turn(.next)
        XCTAssertEqual(back.stripPosition, 1486, accuracy: 0.01)
        for _ in 0..<5 { back.turn(.next) }
        XCTAssertEqual(back.stripPosition, 5156, accuracy: 0.01)
        back.turn(.next) // leave the strip to page 3
        XCTAssertEqual(back.currentIdx, 2)
        XCTAssertNil(backStore.depth(path: "book", page: "p01.jpg"))
        back.turn(.previous) // back to page 2 from the right: last stage
        XCTAssertEqual(back.counterText, "2 / 3")
        XCTAssertEqual(back.stripPosition, 5156, accuracy: 0.01)
        let finalDepth = try XCTUnwrap(backStore.depth(path: "book", page: "p01.jpg"),
                                       "entering the last stage did not keep its depth")
        XCTAssertGreaterThan(finalDepth, 0.8)
        back.close()

        // Closing there and opening the book again resumes at that stage,
        // not at the strip's top.
        let returned = makeSession(path: "book", tree: backTree, depthStore: backStore)
        await returned.load(viewport: portrait)
        learn(returned, page: 1, w: 400, h: 6000)
        XCTAssertEqual(returned.currentIdx, 1)
        XCTAssertEqual(returned.stripPosition, 5156, accuracy: 0.01)
        returned.close()

        // 31 chapters: only the oldest is dropped, and -uitestReset wipes all.
        let capSuite = "LongStripReaderTests-cap-\(UUID().uuidString)"
        let capDefaults = try! XCTUnwrap(UserDefaults(suiteName: capSuite))
        defer { capDefaults.removePersistentDomain(forName: capSuite) }
        let capStore = StripDepthStore(scopeProvider: { "depth.test|cap" },
                                       defaults: capDefaults)
        for i in 1...31 {
            capStore.record(path: "chapter\(i)", page: "p.jpg", depth: Double(i) / 100)
        }
        XCTAssertEqual(capStore.count, 30)
        XCTAssertNil(capStore.depth(path: "chapter1", page: "p.jpg"),
                     "only the oldest chapter was dropped")
        XCTAssertNotNil(capStore.depth(path: "chapter2", page: "p.jpg"))
        XCTAssertNotNil(capStore.depth(path: "chapter31", page: "p.jpg"))
        AppModel.wipeUITestState(in: capDefaults)
        let afterWipe = StripDepthStore(scopeProvider: { "depth.test|cap" },
                                        defaults: capDefaults)
        XCTAssertEqual(afterWipe.count, 0)
    }

    private func leafTreeForPath(_ path: String) -> [TreeNode] {
        let comps = ServerPath.components(path)
        if comps.count == 1 { return [leaf(comps[0], pages: 3)] }
        var inner = leaf(comps[1], pages: 3)
        for c in comps.dropFirst(2).reversed() {
            inner = TreeNode(name: c, type: "folder", children: [inner])
        }
        let outer = TreeNode(name: comps[0], type: "folder", children: [inner])
        return [outer]
    }

    /// 「最初から読む」 is an explicit restart, not an ordinary landing on
    /// the page already current: a one-page strip returns to its top and
    /// the device-local depth is overwritten there.
    func testRestartingAOnePageStripReturnsToTheTop() async {
        let depthStore = StripDepthStore(scopeProvider: { "depth.test|restart" },
                                         defaults: defaults)
        let tree = [leaf("one", pages: 1)]
        let session = makeSession(path: "one", tree: tree, depthStore: depthStore)
        await session.load(viewport: portrait)
        learn(session, page: 0, w: 400, h: 6000)
        XCTAssertGreaterThan(session.stripStops.count, 1)
        for _ in 1..<session.stripStops.count { session.turn(.next) }
        XCTAssertEqual(session.stripPosition, session.stripStops.last ?? -1,
                       accuracy: 0.01)
        session.turn(.next)
        XCTAssertTrue(session.endReached)

        session.restartFromBeginning()
        XCTAssertFalse(session.endReached)
        XCTAssertEqual(session.currentIdx, 0)
        XCTAssertEqual(session.stripPosition, 0, accuracy: 0.01)
        XCTAssertEqual(depthStore.depth(path: "one", page: "p00.jpg") ?? -1, 0,
                       accuracy: 1e-9)
        session.close()
    }

    // MARK: - C13

    func testTheDepthIsNotSent() async {
        let put = StubURLProtocol.json(["status": "ok"])
        StubURLProtocol.handler = { req in
            if req.url?.path == "/api/v1/reading-positions", req.httpMethod == "PUT" {
                return put
            }
            return StubURLProtocol.json([:], status: 404)
        }
        let sync = ProgressSync(api: StubURLProtocol.api())
        sync.sleep = { _ in }
        progress.attach(sync)
        let session = makeSession(path: "book", tree: [leaf("book", pages: 3)])
        await session.load(viewport: portrait)
        learn(session, page: 1, w: 400, h: 6000)
        session.turn(.next) // page 2 (the long strip)
        XCTAssertEqual(session.currentIdx, 1)
        session.turn(.next)
        session.turn(.next)
        session.turn(.next)
        XCTAssertEqual(session.stripPosition, 2229, accuracy: 0.01)
        session.close()
        await waitUntil(timeout: 3) {
            StubURLProtocol.requests.contains {
                $0.request.url?.path == "/api/v1/reading-positions"
                    && $0.request.httpMethod == "PUT"
            }
        }
        try? await Task.sleep(nanoseconds: 200_000_000)
        let puts = StubURLProtocol.requests.filter {
            $0.request.url?.path == "/api/v1/reading-positions"
                && $0.request.httpMethod == "PUT"
        }
        XCTAssertEqual(puts.count, 1, "only opening that page saved a position")
        let body = try? XCTUnwrap(StubURLProtocol.decodedBody(puts.first))
        XCTAssertEqual(Set(body?.keys.map { $0 } ?? []), ["page", "total", "ts"])
        XCTAssertEqual(body?["page"] as? Int, 1)
        XCTAssertEqual(body?["total"] as? Int, 3)
    }

    // MARK: - C15

    func testNoNeighboursBesideALongStrip() async {
        prefs.landscapeSpread = false
        prefs.landscapePeek = true
        let session = makeSession(path: "book", tree: [leaf("book", pages: 3)])
        let controller = openedController(session, size: landscape)
        await session.load(viewport: landscape)
        learn(session, page: 0, w: 80, h: 120)
        learn(session, page: 1, w: 400, h: 6000)
        learn(session, page: 2, w: 80, h: 120)
        session.goTo(page: 1, animated: false)
        layOut(controller, landscape)
        XCTAssertFalse(controller.stripScrollView.isHidden)
        func spreadFrame(_ index: Int) -> CGRect? {
            guard let view = controller.pagerScrollView.subviews.compactMap({ $0 as? SpreadView })
                .first(where: { $0.spreadIndex == index }) else { return nil }
            return view.convert(view.bounds, to: controller.rootViewForTesting)
        }
        let screen = CGRect(origin: .zero, size: landscape)
        let current = controller.pagerScrollView.subviews.compactMap { $0 as? SpreadView }
            .first { $0.spreadIndex == 1 }
        XCTAssertNotNil(current)
        let neighbors = controller.pagerScrollView.subviews.compactMap { $0 as? SpreadView }
            .filter { $0.spreadIndex != 1 }
        for view in neighbors {
            let f = view.convert(view.bounds, to: controller.rootViewForTesting)
            XCTAssertTrue(f.intersection(screen).isNull || f.intersection(screen).isEmpty,
                          "neighbour \(view.spreadIndex) is off screen: \(f)")
        }

        session.goTo(page: 0, animated: false)
        layOut(controller, landscape)
        XCTAssertTrue(controller.stripScrollView.isHidden)
        let before = controller.pagerScrollView.subviews.compactMap { $0 as? SpreadView }
            .first { $0.spreadIndex == 0 }
        XCTAssertNotNil(before)
        let beforeFrame = before!.convert(before!.bounds, to: controller.rootViewForTesting)
        XCTAssertTrue(beforeFrame.intersects(screen), "the 80×120 page is on screen")
        if let longNeighbour = spreadFrame(1) {
            XCTAssertTrue(longNeighbour.intersection(screen).isNull
                          || longNeighbour.intersection(screen).isEmpty,
                          "the long strip shows nothing beside its predecessor: \(longNeighbour)")
        }
        XCTAssertTrue(controller.stripSliceViews.isEmpty)
    }

    // MARK: - C17

    func testLateFactsKeepThePlace() async {
        // (a) page 2 becomes a long strip after opening; saved depth 0.5 is used
        let depthStore = StripDepthStore(scopeProvider: { "late.test|a" },
                                         defaults: defaults)
        depthStore.record(path: "book", page: "p01.jpg", depth: 0.5)
        let a = makeSession(path: "book", tree: [leaf("book", pages: 3)],
                            depthStore: depthStore)
        await a.load(viewport: portrait)
        a.goTo(page: 1, animated: false)
        XCTAssertEqual(a.counterText, "2 / 3")
        XCTAssertFalse(a.isLongStripPage(1))
        learn(a, page: 1, w: 400, h: 6000)
        XCTAssertEqual(a.currentIdx, 1)
        XCTAssertEqual(a.counterText, "2 / 3")
        XCTAssertTrue(a.isLongStripPage(1))
        XCTAssertEqual(a.stripPosition, 3015, accuracy: 0.01)
        a.close()

        // (b) a landscape spread [0,1] splits when page 1 becomes a strip,
        // keeping page 0
        prefs.landscapeSpread = true
        let b = makeSession(path: "spread", tree: [leaf("spread", pages: 2)])
        await b.load(viewport: landscape)
        XCTAssertEqual(b.work?.spreads, [[0, 1]])
        XCTAssertEqual(b.currentIdx, 0)
        learn(b, page: 1, w: 400, h: 6000)
        XCTAssertEqual(b.currentIdx, 0)
        XCTAssertEqual(b.work?.spreads, [[0], [1]])
        b.close()
        prefs.landscapeSpread = true

        // (c) cuts arriving late keep position 743; next is 1050
        let spaced = stride(from: 580.0, through: 5980.0, by: 600.0).map { $0 / 6000.0 }
        let pagesNoCuts = [pageJSON("p00.jpg", w: 80, h: 120),
                           pageJSON("p01.jpg", w: 400, h: 6000),
                           pageJSON("p02.jpg", w: 80, h: 120)]
        let pagesCuts = [pageJSON("p00.jpg", w: 80, h: 120),
                         pageJSON("p01.jpg", w: 400, h: 6000, cuts: spaced),
                         pageJSON("p02.jpg", w: 80, h: 120)]
        let worksBody = worksJSON(path: "book", pages: 3)
        let noCutsBody = factsJSON(path: "book", pages: pagesNoCuts)
        let store = factsStore { req in
            if req.url?.path == "/api/v1/works" {
                return StubURLProtocol.json(worksBody)
            }
            if req.url?.path == "/api/v1/book" {
                return StubURLProtocol.json(noCutsBody)
            }
            return StubURLProtocol.json([:], status: 404)
        }
        let c = makeSession(path: "book", tree: [leaf("book", pages: 3)], facts: store)
        await c.load(viewport: portrait)
        await waitUntil { c.isLongStripPage(1) }
        c.goTo(page: 1, animated: false)
        c.turn(.next)
        XCTAssertEqual(c.stripPosition, 743, accuracy: 0.01)
        store.putBook("book", facts: {
            let data = try! JSONSerialization.data(
                withJSONObject: self.factsJSON(path: "book", pages: pagesCuts))
            return try! JSONDecoder().decode(BookFacts.self, from: data)
        }(), etag: nil)
        store.onFactsChanged?("book")
        XCTAssertEqual(c.stripPosition, 743, accuracy: 0.01,
                       "late cuts keep the reader's place")
        c.turn(.next)
        XCTAssertEqual(c.stripPosition, 1050, accuracy: 0.01)
        c.close()
    }
}
