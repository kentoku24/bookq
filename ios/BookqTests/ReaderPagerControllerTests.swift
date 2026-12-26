import BookqCore
import UIKit
import XCTest
@testable import Bookq

/// ReaderPagerController across size changes. A rotation hands the engine
/// sizes on the way to the final one — a zero width or height while the
/// scene resizes, a transient size that is neither orientation's — and
/// SwiftUI's viewport report may land before or after UIKit's bounds.
/// Whatever it saw on the way, the settled zoom and paging scroll views
/// must carry no insets, sit at 1× and show the page being read.
@MainActor
final class ReaderPagerControllerTests: XCTestCase {
    nonisolated private static let scope = "reader-pager.test|anon"
    private static let portrait = CGSize(width: 390, height: 844)
    private static let landscape = CGSize(width: 844, height: 390)
    /// Portrait → landscape the way a rotation can deliver it.
    private static let toLandscape = [
        CGSize(width: 0, height: 844), CGSize(width: 390, height: 0), .zero,
        CGSize(width: 475, height: 317), landscape,
    ]
    /// And back.
    private static let toPortrait = [
        CGSize(width: 844, height: 0), .zero, CGSize(width: 0, height: 390),
        CGSize(width: 317, height: 475), portrait,
    ]

    private var suiteName = ""
    private var defaults: UserDefaults!
    private var prefs: ReaderPreferences!
    private var progress: ReadingProgressStore!
    private var offline: OfflineStore!
    private var pipeline: ImagePipeline!
    private var root: URL!
    private var opened: [(ReaderSession, ReaderPagerController)] = []
    private var windows: [UIWindow] = []

    override func setUp() async throws {
        StubURLProtocol.reset()
        suiteName = "ReaderPagerControllerTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        prefs = ReaderPreferences(defaults: defaults)
        UserDefaults.standard.removeObject(forKey: "bookq_progress_v1:\(Self.scope)")
        UserDefaults.standard.removeObject(forKey: ReadingProgressStore.storageKey(scope: Self.scope))
        progress = ReadingProgressStore(scopeProvider: { Self.scope })
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReaderPagerControllerTests-\(UUID().uuidString)",
                                    isDirectory: true)
        offline = OfflineStore(apiProvider: { nil }, root: root.appendingPathComponent("offline"))
        // Unconfigured: pages stay empty frames, which is all layout needs.
        pipeline = ImagePipeline(diskRoot: root.appendingPathComponent("images"),
                                 memoryLimitBytes: 8 * 1024 * 1024, aspectRatioFile: nil)
    }

    override func tearDown() async throws {
        for window in windows {
            window.isHidden = true
            window.rootViewController = nil
        }
        windows = []
        for (session, controller) in opened {
            controller.teardown()
            session.close()
        }
        opened = []
        defaults.removePersistentDomain(forName: suiteName)
        UserDefaults.standard.removeObject(forKey: "bookq_progress_v1:\(Self.scope)")
        UserDefaults.standard.removeObject(forKey: ReadingProgressStore.storageKey(scope: Self.scope))
        try? FileManager.default.removeItem(at: root)
        StubURLProtocol.reset()
    }

    // MARK: - Helpers

    /// A 9-page single-chapter book in an engine laid out at `size`,
    /// opened on `page`.
    private func openReader(page: Int, size: CGSize) async throws
        -> (ReaderSession, ReaderPagerController) {
        let tree = [TreeNode(name: "Book", type: "folder", children: (0..<9).map {
            TreeNode(name: String(format: "p%02d.jpg", $0), type: "image")
        })]
        let session = ReaderSession(
            path: "Book",
            deps: .init(api: StubURLProtocol.api(), tree: tree, progress: progress,
                        offline: offline, originalImages: false, external: nil,
                        pipeline: pipeline),
            prefs: prefs)
        let controller = ReaderPagerController(session: session, onClose: {})
        opened.append((session, controller))
        controller.loadViewIfNeeded()
        await session.load(viewport: size)
        XCTAssertEqual(session.loadState, .ready)
        layOut(controller, size)
        session.goTo(page: page, animated: false)
        return (session, controller)
    }

    private func layOut(_ controller: ReaderPagerController, _ size: CGSize) {
        controller.view.frame = CGRect(origin: .zero, size: size)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
    }

    /// Pages with bytes: solid PNGs of these pixel sizes, served as
    /// downloaded files. Every other page fails to load.
    private func usePages(_ sizes: [Int: CGSize]) throws {
        let dir = root.appendingPathComponent("pages", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (page, size) in sizes {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            try UIGraphicsImageRenderer(size: size, format: format).pngData { ctx in
                UIColor.systemTeal.setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
            }.write(to: dir.appendingPathComponent(String(format: "p%02d.jpg", page)))
        }
        pipeline.configure(ImagePipeline.Configuration(
            scope: Self.scope,
            fetch: { _, _ in throw URLError(.notConnectedToInternet) },
            offlineFile: { dir.appendingPathComponent($0.lastPathComponent) }))
    }

    private func waitUntil(timeout: TimeInterval = 20, _ condition: () -> Bool,
                           file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("condition not met within \(timeout)s", file: file, line: line)
    }

    /// One frame of a rotation: the engine's new bounds and ReaderScreen's
    /// geometry report (which ignores a zero size), in either order.
    private func resize(_ session: ReaderSession, _ controller: ReaderPagerController,
                        through sizes: [CGSize], viewportFirst: Bool) {
        for size in sizes {
            if viewportFirst { session.viewportChanged(size) }
            layOut(controller, size)
            if !viewportFirst {
                session.viewportChanged(size)
                controller.view.layoutIfNeeded()
            }
        }
    }

    /// Hosts `controller` in a real window so animated turns run their
    /// additive render-server spring instead of settling instantly.
    @discardableResult
    private func host(_ controller: ReaderPagerController, size: CGSize) -> UIWindow {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) }
            ?? UIWindow(frame: CGRect(origin: .zero, size: size))
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        windows.append(window)
        layOut(controller, size)
        return window
    }

    private func pump(_ seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            RunLoop.current.run(until: min(Date().addingTimeInterval(0.005), deadline))
        }
    }

    private func pixelTolerance(of controller: ReaderPagerController) -> CGFloat {
        1 / max(controller.view.traitCollection.displayScale, 1)
    }

    private func assertVisible(_ controller: ReaderPagerController, at spread: CGFloat,
                               file: StaticString = #filePath, line: UInt = #line) {
        let pitch = controller.pagerScrollView.bounds.width
        let px = pixelTolerance(of: controller)
        let error = abs(controller.visibleSpreadPosition - spread) * pitch
        XCTAssertLessThanOrEqual(error, px + 1e-4,
                                 "strip at \(controller.visibleSpreadPosition) instead of \(spread)",
                                 file: file, line: line)
    }

    private func waitForVisible(_ controller: ReaderPagerController, at spread: CGFloat,
                                timeout: TimeInterval = 8,
                                file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(timeout)
        let pitch = controller.pagerScrollView.bounds.width
        let px = pixelTolerance(of: controller)
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            if abs(controller.visibleSpreadPosition - spread) * pitch <= px + 1e-4 {
                let settle = Date().addingTimeInterval(0.15)
                var stayed = true
                while Date() < settle {
                    RunLoop.current.run(until: Date().addingTimeInterval(0.01))
                    if abs(controller.visibleSpreadPosition - spread) * pitch > px + 1e-4 {
                        stayed = false
                        break
                    }
                }
                if stayed { return }
            }
        }
        XCTFail("strip never settled near \(spread) (at \(controller.visibleSpreadPosition))",
                file: file, line: line)
    }

    /// The settled state every rotation must end in.
    private func assertSettled(_ session: ReaderSession, _ controller: ReaderPagerController,
                               at size: CGSize, _ label: String,
                               file: StaticString = #filePath, line: UInt = #line) throws {
        let zoom = controller.zoomScrollView
        XCTAssertEqual(zoom.frame, CGRect(origin: .zero, size: size), "\(label): zoom frame",
                       file: file, line: line)
        XCTAssertEqual(zoom.contentInset, .zero, "\(label): zoom inset", file: file, line: line)
        XCTAssertEqual(zoom.adjustedContentInset, .zero, "\(label): zoom adjusted inset",
                       file: file, line: line)
        XCTAssertEqual(zoom.contentOffset, .zero, "\(label): zoom offset", file: file, line: line)
        XCTAssertEqual(zoom.contentSize, size, "\(label): zoom content", file: file, line: line)
        XCTAssertEqual(zoom.zoomScale, 1, accuracy: 0.001, "\(label): zoom scale",
                       file: file, line: line)
        XCTAssertFalse(session.isZoomed, "\(label): session zoom", file: file, line: line)

        let pager = controller.pagerScrollView
        let count = try XCTUnwrap(session.work?.spreads.count, file: file, line: line)
        let pitch = pager.bounds.width
        XCTAssertGreaterThan(pitch, 0, "\(label): pitch", file: file, line: line)
        XCTAssertEqual(pager.contentInset, .zero, "\(label): pager inset", file: file, line: line)
        XCTAssertEqual(pager.adjustedContentInset, .zero, "\(label): pager adjusted inset",
                       file: file, line: line)
        XCTAssertEqual(pager.frame.minY, 0, "\(label): pager y", file: file, line: line)
        XCTAssertEqual(pager.frame.height, size.height, "\(label): pager height",
                       file: file, line: line)
        // Normal slots overhang the screen by half a gutter each side; the
        // peek strip sits centred. Either way the pager is centred.
        XCTAssertEqual(pager.frame.midX, size.width / 2, accuracy: 0.001,
                       "\(label): pager centre", file: file, line: line)
        XCTAssertEqual(pager.contentSize,
                       CGSize(width: CGFloat(count) * pitch, height: size.height),
                       "\(label): pager content", file: file, line: line)
        let s = session.currentSpread
        let slot = prefs.direction == .rightToLeft ? count - 1 - s : s
        XCTAssertEqual(pager.contentOffset.x, CGFloat(slot) * pitch, accuracy: 0.001,
                       "\(label): pager offset", file: file, line: line)
        XCTAssertEqual(pager.contentOffset.y, 0, "\(label): pager offset y",
                       file: file, line: line)
        // The spread being read is in the slot on screen, at full size.
        let shown = pager.subviews.compactMap { $0 as? SpreadView }
            .filter { $0.spreadIndex == s }
        XCTAssertEqual(shown.count, 1, "\(label): current spread views", file: file, line: line)
        // The slot pitch carries a one-pixel gutter (1/3 pt at 3×), so slot
        // origins are sums of fractions: compare within rounding, not bits.
        let frame = shown.first?.frame ?? .null
        let expected = CGRect(x: pager.contentOffset.x, y: 0, width: pitch, height: size.height)
        for (got, want, part) in [(frame.minX, expected.minX, "x"), (frame.minY, expected.minY, "y"),
                                  (frame.width, expected.width, "width"),
                                  (frame.height, expected.height, "height")] {
            XCTAssertEqual(got, want, accuracy: 1e-6,
                           "\(label): current spread frame \(part)", file: file, line: line)
        }
    }

    // MARK: - Tests

    func testRotationThroughDegenerateSizesSettlesClean() async throws {
        for direction in ReadingDirection.allCases {
            for viewportFirst in [true, false] {
                let label = "\(direction) viewportFirst=\(viewportFirst)"
                prefs.applyDirection(direction)
                let (session, controller) = try await openReader(page: 3, size: Self.portrait)
                try assertSettled(session, controller, at: Self.portrait, "\(label) start")

                resize(session, controller, through: Self.toLandscape,
                       viewportFirst: viewportFirst)
                XCTAssertEqual(session.work?.pageMode, .spread, label)
                XCTAssertEqual(session.currentIdx, 2, "\(label): page 3 → its pair's start")
                try assertSettled(session, controller, at: Self.landscape, "\(label) landscape")

                resize(session, controller, through: Self.toPortrait,
                       viewportFirst: viewportFirst)
                XCTAssertEqual(session.work?.pageMode, .single, label)
                XCTAssertEqual(session.currentIdx, 2, "\(label): the page survives the round trip")
                try assertSettled(session, controller, at: Self.portrait, "\(label) portrait")
            }
        }
    }

    func testRotationWhileZoomedSettlesAtOneX() async throws {
        let (session, controller) = try await openReader(page: 4, size: Self.portrait)
        let zoom = controller.zoomScrollView
        zoom.setZoomScale(2.5, animated: false)
        zoom.contentOffset = CGPoint(x: 300, y: 700)
        XCTAssertTrue(session.isZoomed)
        XCTAssertFalse(controller.pagerScrollView.isScrollEnabled, "zoomed: swipes pan")

        resize(session, controller, through: Self.toLandscape, viewportFirst: true)
        try assertSettled(session, controller, at: Self.landscape, "landscape")
        XCTAssertTrue(controller.pagerScrollView.isScrollEnabled, "1×: swipes page again")
        XCTAssertFalse(zoom.isScrollEnabled)
    }

    func testLandscapePeekStripStaysCentredAcrossRotation() async throws {
        prefs.landscapeSpread = false
        prefs.landscapePeek = true
        let (session, controller) = try await openReader(page: 4, size: Self.portrait)
        for viewportFirst in [false, true] {
            resize(session, controller, through: Self.toLandscape, viewportFirst: viewportFirst)
            XCTAssertEqual(session.work?.pageMode, .single)
            XCTAssertLessThan(controller.pagerScrollView.bounds.width, Self.landscape.width,
                              "peek: the slot is one page wide")
            try assertSettled(session, controller, at: Self.landscape, "peek landscape")
            XCTAssertEqual(session.currentIdx, 4)

            resize(session, controller, through: Self.toPortrait, viewportFirst: viewportFirst)
            XCTAssertEqual(controller.pagerScrollView.bounds.width,
                           Self.portrait.width + ReaderPagerController.gutter(
                               scale: controller.view.traitCollection.displayScale))
            try assertSettled(session, controller, at: Self.portrait, "peek portrait")
            XCTAssertEqual(session.currentIdx, 4)
        }
    }

    /// The peek strip keeps ±2 built for the next swipe and covers the
    /// screen beyond its neighbours with background bands, so the pages two
    /// away never show a sliver at the edges (~12 pt here) nor pop in when
    /// a turn begins. Portrait (no peek) has no bands.
    func testPeekStripCoversThePagesBeyondTheNeighbours() async throws {
        prefs.landscapeSpread = false
        prefs.landscapePeek = true
        let (session, controller) = try await openReader(page: 4, size: Self.portrait)
        func built() -> Set<Int> {
            Set(controller.pagerScrollView.subviews.compactMap { ($0 as? SpreadView)?.spreadIndex })
        }
        XCTAssertEqual(built(), [2, 3, 4, 5, 6])
        XCTAssertTrue(controller.leftCurtain.isHidden && controller.rightCurtain.isHidden)
        resize(session, controller, through: Self.toLandscape, viewportFirst: false)
        try assertSettled(session, controller, at: Self.landscape, "peek landscape")
        XCTAssertEqual(built(), [2, 3, 4, 5, 6], "built for the next swipe")
        let pitch = controller.pagerScrollView.bounds.width
        let side = Self.landscape.width / 2 - pitch * 1.5
        XCTAssertGreaterThan(side, 0, "this size leaves room for the pages two away")
        XCTAssertFalse(controller.leftCurtain.isHidden)
        XCTAssertEqual(controller.leftCurtain.frame.maxX, side, accuracy: 1e-6)
        XCTAssertEqual(controller.rightCurtain.frame.minX, Self.landscape.width - side,
                       accuracy: 1e-6)
    }

    /// A page that has not loaded — or cannot — has no shape of its own and
    /// is laid out with the last ratio measured. Between two neighbours of
    /// different widths that guess changes each time one of them is drawn,
    /// and the strip was rebuilt for it, which draws both again: an endless
    /// layout loop (the app froze at 100% CPU).
    func testPeekStripRestsWhileTheCurrentPagesShapeIsUnknown() async throws {
        prefs.landscapeSpread = false
        prefs.landscapePeek = true
        try usePages([3: CGSize(width: 100, height: 200), 5: CGSize(width: 200, height: 200)])
        let (session, controller) = try await openReader(page: 4, size: Self.portrait)
        await waitUntil { session.pageAR[3] != nil && session.pageAR[5] != nil }
        XCTAssertNil(session.pageAR[4])

        // Every rebuild sets the pager's content size. A loop is broken by
        // leaving the peek layout, so it fails here instead of hanging.
        var rebuilds = 0
        let limit = 40
        let observation = controller.pagerScrollView.observe(\.contentSize) { [prefs] _, _ in
            MainActor.assumeIsolated {
                rebuilds += 1
                if rebuilds == limit { prefs?.landscapePeek = false }
            }
        }
        defer { observation.invalidate() }
        session.viewportChanged(Self.landscape)
        layOut(controller, Self.landscape)
        for _ in 0..<100 where rebuilds < limit {
            try await Task.sleep(nanoseconds: 10_000_000)
            controller.view.layoutIfNeeded()
        }
        XCTAssertLessThan(rebuilds, limit, "the strip never came to rest")
        XCTAssertEqual(session.currentIdx, 4)
    }

    /// The strip is fitted to the current page once that page loads, also
    /// when the guess it was drawn with (a neighbour's shape) was right:
    /// the slot stayed as narrow as the first guess, so the page moved
    /// faster than the finger and its outer parts took margin taps.
    func testPeekStripFitsTheCurrentPageOnceItLoads() async throws {
        prefs.landscapeSpread = false
        prefs.landscapePeek = true
        try usePages([5: CGSize(width: 300, height: 200)])
        let (session, controller) = try await openReader(page: 4, size: Self.landscape)
        await waitUntil { session.pageAR[5] != nil }
        controller.view.layoutIfNeeded()
        XCTAssertNil(session.pageAR[4])

        try usePages([4: CGSize(width: 300, height: 200), 5: CGSize(width: 300, height: 200)])
        ImageRetry.shared.networkReturned()
        await waitUntil { session.pageAR[4] != nil }
        controller.view.layoutIfNeeded()
        XCTAssertEqual(controller.pagerScrollView.bounds.width, 585, accuracy: 2)
    }

    /// Every page of the peek strip has its own fitted size, beside the
    /// current page as when it is the current one. With one width for all,
    /// a double page beside a portrait page showed at half its size and
    /// jumped to full size once the turn had settled.
    func testPeekNeighboursKeepTheirOwnSizeThroughATurn() async throws {
        prefs.landscapeSpread = false
        prefs.landscapePeek = true
        try usePages([3: CGSize(width: 100, height: 200), 4: CGSize(width: 100, height: 200),
                      5: CGSize(width: 300, height: 200)])
        let (session, controller) = try await openReader(page: 4, size: Self.portrait)
        await waitUntil { [3, 4, 5].allSatisfy { session.pageAR[$0] != nil } }
        session.viewportChanged(Self.landscape)
        layOut(controller, Self.landscape)

        func frame(_ page: Int, line: UInt = #line) throws -> CGRect {
            let spread = try XCTUnwrap(controller.pagerScrollView.subviews
                .compactMap { $0 as? SpreadView }.first { $0.pages == [page] }, line: line)
            spread.layoutIfNeeded()
            let view = try XCTUnwrap(spread.subviews.compactMap { $0 as? PageImageView }.first,
                                     line: line)
            return view.convert(view.bounds, to: controller.view)
        }
        let gutter = ReaderPagerController.gutter(
            scale: controller.view.traitCollection.displayScale)
        // Right to left: the next page (5) is on the left.
        func assertStrip(_ label: String, line: UInt = #line) throws {
            XCTAssertEqual(try frame(5).width, 585, accuracy: 1, label, line: line)
            XCTAssertEqual(try frame(5).height, 390, accuracy: 1, label, line: line)
            XCTAssertEqual(try frame(4).width, 195, accuracy: 1, label, line: line)
            XCTAssertEqual(try frame(4).minX - frame(5).maxX, gutter, accuracy: 1, label, line: line)
            XCTAssertEqual(try frame(3).minX - frame(4).maxX, gutter, accuracy: 1, label, line: line)
        }
        try assertStrip("at rest")
        XCTAssertEqual(try frame(4).midX, Self.landscape.width / 2, accuracy: 1)
        XCTAssertEqual(controller.leftCurtain.isHidden, true, "the wide page reaches the edge")

        let pager = controller.pagerScrollView
        pager.contentOffset.x -= pager.bounds.width * 0.4
        try assertStrip("mid-turn")
        XCTAssertGreaterThan(try frame(4).midX, Self.landscape.width / 2 + 100)

        session.goTo(page: 5, animated: false)
        controller.view.layoutIfNeeded()
        XCTAssertEqual(try frame(5).midX, Self.landscape.width / 2, accuracy: 1)
        XCTAssertEqual(try frame(5).width, 585, accuracy: 1, "no jump on landing")
        XCTAssertEqual(try frame(4).minX - frame(5).maxX, gutter, accuracy: 1)
    }

    /// A programmatic narrow→wide peek turn must begin where the pages
    /// already are. The scroll view's slots are one narrow-page pitch apart,
    /// while the page centres are much farther apart; the additive spring
    /// has to cancel the real centre distance, or the first frame jumps.
    func testAnimatedPeekTurnBetweenUnevenWidthsStartsWithoutAJump() async throws {
        prefs.landscapeSpread = false
        prefs.landscapePeek = true
        try usePages([3: CGSize(width: 80, height: 200),
                      4: CGSize(width: 80, height: 200),
                      5: CGSize(width: 180, height: 200),
                      6: CGSize(width: 80, height: 200)])
        let (session, controller) = try await openReader(page: 4, size: Self.landscape)
        await waitUntil { [3, 4, 5, 6].allSatisfy { session.pageAR[$0] != nil } }
        host(controller, size: Self.landscape)
        pump(0.1)

        func visualFrame(_ page: Int, line: UInt = #line) throws -> CGRect {
            let spread = try XCTUnwrap(controller.pagerScrollView.subviews
                .compactMap { $0 as? SpreadView }.first { $0.pages == [page] }, line: line)
            spread.layoutIfNeeded()
            let image = try XCTUnwrap(spread.subviews.compactMap { $0 as? PageImageView }.first,
                                      line: line)
            let frame = image.convert(image.bounds, to: controller.view)
            let layer = controller.pagerScrollView.layer
            let shift = (layer.presentation()?.position.x ?? layer.position.x) - layer.position.x
            return frame.offsetBy(dx: shift, dy: 0)
        }
        func layerShift() -> CGFloat {
            let layer = controller.pagerScrollView.layer
            return (layer.presentation()?.position.x ?? layer.position.x) - layer.position.x
        }

        let beforeCurrent = try visualFrame(4)
        let beforeNext = try visualFrame(5)
        let beforeCurtainEdge = controller.leftCurtain.frame.maxX
        XCTAssertEqual(beforeCurrent.midX, Self.landscape.width / 2, accuracy: 1)
        XCTAssertLessThan(beforeNext.midX, beforeCurrent.midX,
                          "RTL: the next wide page starts on the left")
        XCTAssertEqual(beforeCurtainEdge, 0, accuracy: 1,
                       "the wide neighbour still covers the left edge before the turn")

        session.turn(.next)
        XCTAssertEqual(session.currentSpread, 5)

        // RunLoop pumping is unavailable directly in an async test; keep
        // the frame sampler synchronous like `waitForVisible`/`pump`.
        func sampleFirstPresentedFrame() throws -> (current: CGRect, next: CGRect)? {
            var firstCurrent: CGRect?
            var firstNext: CGRect?
            let deadline = Date().addingTimeInterval(1)
            while Date() < deadline {
                pump(0.005)
                guard abs(layerShift()) > 0.5 else { continue }
                firstCurrent = try visualFrame(4)
                firstNext = try visualFrame(5)
                break
            }
            guard let firstCurrent, let firstNext else { return nil }
            return (firstCurrent, firstNext)
        }

        // The exact first sampled frame depends on the host's refresh. At
        // 60 Hz a spring starting from rest can legitimately have moved
        // about 21 pt of this 254.5 pt centre distance by the first
        // nonzero presentation the test can observe. The regression jumped
        // by roughly the narrow-to-wide width difference (~97 pt here),
        // far outside that frame-time allowance.
        let frameAllowance: CGFloat = 30
        let first = try XCTUnwrap(sampleFirstPresentedFrame(),
                                  "the additive spring never appeared")
        let current = first.current
        let next = first.next
        XCTAssertEqual(current.midX, beforeCurrent.midX, accuracy: frameAllowance,
                       "current page jumped at turn start")
        XCTAssertEqual(next.midX, beforeNext.midX, accuracy: frameAllowance,
                       "next page jumped at turn start")
        XCTAssertEqual(controller.leftCurtain.frame.maxX, beforeCurtainEdge,
                       accuracy: frameAllowance,
                       "the left edge mask jumped at turn start")

        waitForVisible(controller, at: 5)
        XCTAssertGreaterThan(controller.leftCurtain.frame.maxX, 40,
                             "after landing on the wide page the narrow neighbour leaves a mask")
    }

    /// The background set before the view loads (the host's make calls
    /// `apply(background:)` first) colours the bands; loading painted them
    /// black over it.
    func testBandsKeepTheBackgroundSetBeforeTheViewLoads() {
        let session = ReaderSession(
            path: "Book",
            deps: .init(api: nil, tree: [], progress: progress, offline: offline,
                        originalImages: false, external: nil, pipeline: pipeline),
            prefs: prefs)
        let controller = ReaderPagerController(session: session, onClose: {})
        controller.apply(background: .white)
        controller.loadViewIfNeeded()
        XCTAssertEqual(controller.leftCurtain.backgroundColor, ReaderBackground.white.uiColor)
        XCTAssertEqual(controller.rightCurtain.backgroundColor, ReaderBackground.white.uiColor)
        controller.teardown()
        session.close()
    }

    // MARK: - Turns, swipes and animation

    /// A swipe release tells the session its destination spread before the
    /// strip gets there; a turn tapped before the midpoint counts from
    /// that destination.
    func testATurnBeforeTheSwipeLandsCountsFromItsTarget() async throws {
        let (session, controller) = try await openReader(page: 0, size: Self.portrait)
        let pager = controller.pagerScrollView
        let pitch = pager.bounds.width
        let start = pager.contentOffset.x
        XCTAssertEqual(session.currentSpread, 0)

        controller.scrollViewWillBeginDragging(pager)
        pager.contentOffset.x = start - 0.2 * pitch   // next side (RTL)
        var target = CGPoint(x: start - 0.2 * pitch, y: 0)
        // UIKit passes points per millisecond; RTL forward is -x.
        controller.scrollViewWillEndDragging(pager, withVelocity: CGPoint(x: -1, y: 0),
                                             targetContentOffset: &target)
        XCTAssertEqual(session.currentSpread, 1, "the released swipe's target is the first spread")

        // The strip is still before the midpoint; the next turn counts
        // from the target the swipe already committed.
        pager.contentOffset.x = start - 0.3 * pitch
        controller.scrollViewDidScroll(pager)
        session.turn(.next)
        XCTAssertEqual(session.currentSpread, 2)
    }

    /// A burst of five turns 0.12 s apart never crosses its destination and
    /// lands within a pixel of it; five turns back never crosses 0.
    func testABurstLandsOnItsTargetWithoutCrossingIt() async throws {
        let (session, controller) = try await openReader(page: 0, size: Self.portrait)
        host(controller, size: Self.portrait)
        let pitch = controller.pagerScrollView.bounds.width
        let px = pixelTolerance(of: controller)
        let sampler = FrameSampler(controller: controller)
        defer { sampler.stop() }
        sampler.start()

        func burst(_ intent: BookqCore.TapIntent) {
            let start = Date()
            for i in 0..<5 {
                let due = start.addingTimeInterval(Double(i) * 0.12)
                if due > Date() { RunLoop.current.run(until: due) }
                session.turn(intent)
            }
        }

        burst(.next)
        waitForVisible(controller, at: 5)
        assertVisible(controller, at: 5)
        let forward = sampler.positions
        XCTAssertFalse(forward.isEmpty)
        XCTAssertLessThanOrEqual(forward.max() ?? 0, 5 + px / pitch + 1e-4,
                                 "forward burst crossed its target: \(forward.max() ?? 0)")

        sampler.clear()
        burst(.previous)
        waitForVisible(controller, at: 0)
        assertVisible(controller, at: 0)
        let backward = sampler.positions
        XCTAssertFalse(backward.isEmpty)
        XCTAssertGreaterThanOrEqual(backward.min() ?? 0, -px / pitch - 1e-4,
                                    "returning burst crossed 0: \(backward.min() ?? 0)")
    }

    /// A jump more than two spreads away is made instant to one spread
    /// short of the target and slides only the last spread; a jump of two
    /// spreads slides from the start.
    func testAFarJumpSlidesOnlyTheLastSpread() async throws {
        let (session, controller) = try await openReader(page: 0, size: Self.portrait)
        host(controller, size: Self.portrait)
        let pitch = controller.pagerScrollView.bounds.width
        let px = pixelTolerance(of: controller)
        let tolerance = px / pitch + 1e-4
        let sampler = FrameSampler(controller: controller)
        defer { sampler.stop() }

        session.goTo(page: 6, animated: true)
        sampler.start()
        waitForVisible(controller, at: 6)
        assertVisible(controller, at: 6)
        let far = sampler.positions
        XCTAssertFalse(far.isEmpty)
        for position in far {
            XCTAssertGreaterThanOrEqual(position, 5 - tolerance, "far jump was at \(position)")
            XCTAssertLessThanOrEqual(position, 6 + tolerance, "far jump was at \(position)")
        }
        sampler.stop()
        sampler.clear()

        session.goTo(page: 0, animated: false)
        XCTAssertEqual(session.currentSpread, 0)
        let near = FrameSampler(controller: controller)
        defer { near.stop() }
        session.goTo(page: 2, animated: true)
        near.start()
        waitForVisible(controller, at: 2)
        assertVisible(controller, at: 2)
        let positions = near.positions
        XCTAssertTrue(positions.contains { $0 > tolerance && $0 < 1 - tolerance },
                      "two-spread jump did not slide through 0...1: \(positions)")
        for position in positions {
            XCTAssertGreaterThanOrEqual(position, -tolerance)
            XCTAssertLessThanOrEqual(position, 2 + tolerance)
        }
    }

    /// Reduce Motion turns at once; with motion enabled the strip is not
    /// yet at the next spread immediately after the input.
    func testReduceMotionTurnsAtOnce() async throws {
        let (session, controller) = try await openReader(page: 0, size: Self.portrait)
        host(controller, size: Self.portrait)

        controller.isReduceMotionEnabled = { true }
        session.turn(.next)
        XCTAssertEqual(session.currentSpread, 1)
        assertVisible(controller, at: 1)

        controller.isReduceMotionEnabled = { false }
        session.turn(.next)
        XCTAssertEqual(session.currentSpread, 2)
        let pitch = controller.pagerScrollView.bounds.width
        XCTAssertGreaterThan(abs(controller.visibleSpreadPosition - 2) * pitch,
                             pixelTolerance(of: controller),
                             "the animated turn was already at its target")
    }

    /// VoiceOver increment/decrement move one spread at a time.
    func testVoiceOverAdjustsOneSpreadAtATime() async throws {
        let (session, controller) = try await openReader(page: 0, size: Self.portrait)
        let pager = controller.pagerScrollView
        XCTAssertEqual(session.counterText, "1 / 9")
        pager.accessibilityIncrement()
        pager.accessibilityIncrement()
        XCTAssertEqual(session.counterText, "3 / 9")
        pager.accessibilityDecrement()
        XCTAssertEqual(session.counterText, "2 / 9")
    }

}


/// Samples the pager's visible spread position once per display frame.
@MainActor
private final class FrameSampler: NSObject {
    private let controller: ReaderPagerController
    private var link: CADisplayLink?
    private(set) var positions: [CGFloat] = []

    init(controller: ReaderPagerController) {
        self.controller = controller
        super.init()
    }

    func start() {
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120,
                                                        preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    func clear() {
        positions.removeAll()
    }

    @objc private func tick(_ link: CADisplayLink) {
        positions.append(controller.visibleSpreadPosition)
    }
}
