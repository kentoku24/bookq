import BookqCore
import UIKit
import XCTest
@testable import Bookq

/// The reader's engine turning pages as paper, in a window: what a tap, a
/// burst of taps and a finger do to the session, that the overlay is only up
/// while something moves, and that whatever interrupts a turn leaves the
/// strip on the right spread.
@MainActor
final class PageCurlTests: XCTestCase {
    nonisolated private static let scope = "page-curl.test|anon"
    private static let portrait = CGSize(width: 390, height: 844)
    private static let landscape = CGSize(width: 844, height: 390)

    private var suiteName = ""
    private var defaults: UserDefaults!
    private var prefs: ReaderPreferences!
    private var progress: ReadingProgressStore!
    private var offline: OfflineStore!
    private var pipeline: ImagePipeline!
    private var root: URL!
    private var window: UIWindow!
    private var opened: [(ReaderSession, ReaderPagerController)] = []

    override func setUp() async throws {
        StubURLProtocol.reset()
        suiteName = "PageCurlTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        prefs = ReaderPreferences(defaults: defaults)
        UserDefaults.standard.removeObject(forKey: ReadingProgressStore.storageKey(scope: Self.scope))
        progress = ReadingProgressStore(scopeProvider: { Self.scope })
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PageCurlTests-\(UUID().uuidString)", isDirectory: true)
        offline = OfflineStore(apiProvider: { nil }, root: root.appendingPathComponent("offline"))
        pipeline = ImagePipeline(diskRoot: root.appendingPathComponent("images"),
                                 memoryLimitBytes: 64 * 1024 * 1024, aspectRatioFile: nil)
        // Every page loads at once, each in its own shade.
        pipeline.configure(ImagePipeline.Configuration(scope: Self.scope, fetch: { url, _ in
            .data(Self.makePNG(shade: CGFloat(url.path.hashValue & 0xff) / 255), etag: nil)
        }))
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        window = UIWindow(windowScene: try XCTUnwrap(scene))
    }

    override func tearDown() async throws {
        for (session, controller) in opened {
            controller.teardown()
            session.close()
        }
        opened = []
        window.isHidden = true
        window.rootViewController = nil
        window = nil
        pipeline.reset()
        defaults.removePersistentDomain(forName: suiteName)
        UserDefaults.standard.removeObject(forKey: ReadingProgressStore.storageKey(scope: Self.scope))
        try? FileManager.default.removeItem(at: root)
        StubURLProtocol.reset()
    }

    // MARK: - Helpers

    nonisolated private static func makePNG(shade: CGFloat) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let size = CGSize(width: 280, height: 400)
        return UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            UIColor(white: 0.3 + 0.7 * shade, alpha: 1).setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }

    /// A 12-page chapter open on `spread` in a window of its own.
    private func openReader(spread: Int = 3, size: CGSize = portrait) async throws
        -> (ReaderSession, ReaderPagerController, PageCurl) {
        let tree = [TreeNode(name: "Book", type: "folder", children: (0..<12).map {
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
        window.rootViewController = controller
        window.isHidden = false
        controller.loadViewIfNeeded()
        await wait("shaders") { controller.curl != nil }
        await session.load(viewport: size)
        XCTAssertEqual(session.loadState, .ready)
        layOut(controller, size)
        let page = try XCTUnwrap(session.work?.spreads[safe: spread]?.first)
        session.goTo(page: page, animated: false)
        XCTAssertEqual(session.currentSpread, spread)
        return (session, controller, try XCTUnwrap(controller.curl))
    }

    private func layOut(_ controller: ReaderPagerController, _ size: CGSize) {
        controller.view.frame = CGRect(origin: .zero, size: size)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
    }

    private func wait(_ what: String, upTo limit: Duration = .seconds(5),
                      file: StaticString = #filePath, line: UInt = #line,
                      until condition: () -> Bool) async {
        let clock = ContinuousClock(), start = clock.now
        while !condition() {
            guard clock.now - start < limit else {
                return XCTFail("\(what): not after \(limit)", file: file, line: line)
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Everything down: no overlay, and the strip on the session's spread.
    private func assertAtRest(_ session: ReaderSession, _ controller: ReaderPagerController,
                              on spread: Int, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(session.currentSpread, spread, "session", file: file, line: line)
        XCTAssertEqual(controller.curl?.isActive, false, "still turning", file: file, line: line)
        XCTAssertEqual(controller.curl?.view.isHidden, true, "overlay", file: file, line: line)
        XCTAssertEqual(stripSpread(controller), spread, "strip", file: file, line: line)
    }

    /// The spread whose slot is on screen.
    private func stripSpread(_ controller: ReaderPagerController) -> Int? {
        let pager = controller.pagerScrollView
        return pager.subviews.compactMap { $0 as? SpreadView }
            .first { abs($0.frame.minX - pager.contentOffset.x) < 0.01 }?.spreadIndex
    }

    // MARK: - Commands

    func testTapTurnIsPaperAndEndsOnTheStrip() async throws {
        let (session, controller, curl) = try await openReader()
        XCTAssertTrue(controller.curlsPages)
        XCTAssertTrue(controller.swipesTurnPages)
        XCTAssertFalse(controller.pagerScrollView.isScrollEnabled, "the paper has the swipes")
        for (intent, target) in [(TapIntent.next, 4), (.next, 5), (.previous, 4)] {
            session.turn(intent)
            XCTAssertTrue(curl.isActive)
            XCTAssertFalse(curl.view.isHidden, "up on the frame that answers the tap")
            XCTAssertEqual(stripSpread(controller), target, "the strip waits underneath")
            await wait("turn") { !curl.isActive }
            assertAtRest(session, controller, on: target)
        }
    }

    func testBurstOfTapsTurnsAPageEach() async throws {
        let (session, controller, curl) = try await openReader()
        for _ in 0..<5 {
            session.turn(.next)
            try? await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertTrue(curl.isActive)
        XCTAssertEqual(session.currentSpread, 8)
        await wait("burst") { !curl.isActive }
        assertAtRest(session, controller, on: 8)
    }

    func testFarJumpIsOneTurn() async throws {
        let (session, controller, curl) = try await openReader(spread: 1)
        session.goToChapterEnd()
        XCTAssertTrue(curl.isActive)
        XCTAssertEqual(curl.scene()?.leaves.count, 1)
        await wait("jump") { !curl.isActive }
        assertAtRest(session, controller, on: 11)
    }

    func testAnimatedScrollToWhereItIsStillSettles() async throws {
        let (session, controller, curl) = try await openReader()
        controller.scroll(to: 3, animated: true)
        XCTAssertFalse(curl.isActive)
        assertAtRest(session, controller, on: 3)
    }

    // MARK: - The finger

    func testDragTurnsThePageAndTellsTheSessionAtTheMiddle() async throws {
        let (session, controller, curl) = try await openReader()
        // Right-to-left: a finger going right turns on.
        curl.dragBegan(at: CGPoint(x: 5, y: 600))
        curl.dragMoved(to: CGPoint(x: 60, y: 600))
        XCTAssertTrue(curl.isDragging)
        XCTAssertFalse(curl.view.isHidden)
        XCTAssertEqual(session.currentSpread, 3)
        XCTAssertEqual(stripSpread(controller), 3)
        curl.dragMoved(to: CGPoint(x: 389, y: 560))
        XCTAssertEqual(session.currentSpread, 3, "the edge is not past the middle yet")
        // The sheet's edge caught up with the finger; the rest is let go.
        curl.dragEnded(at: CGPoint(x: 389, y: 560), velocity: CGPoint(x: 300, y: 0))
        XCTAssertEqual(session.currentSpread, 4)
        XCTAssertEqual(stripSpread(controller), 4)
        XCTAssertTrue(curl.isActive, "it still has to come down")
        await wait("release") { !curl.isActive }
        assertAtRest(session, controller, on: 4)
    }

    func testDragPastTheMiddleAndBackChangesNothing() async throws {
        let (session, controller, curl) = try await openReader(size: Self.landscape)
        XCTAssertEqual(session.work?.pageMode, .spread)
        curl.dragBegan(at: CGPoint(x: 160, y: 200))
        curl.dragMoved(to: CGPoint(x: 700, y: 200))
        XCTAssertEqual(session.currentSpread, 4, "more than half over")
        curl.dragMoved(to: CGPoint(x: 200, y: 200))
        XCTAssertEqual(session.currentSpread, 3)
        curl.dragMoved(to: CGPoint(x: 165, y: 200))
        curl.dragEnded(at: CGPoint(x: 165, y: 200), velocity: .zero)
        await wait("release") { !curl.isActive }
        assertAtRest(session, controller, on: 3)
    }

    func testDragBackPastItsStartTurnsTheOtherWay() async throws {
        let (session, controller, curl) = try await openReader()
        curl.dragBegan(at: CGPoint(x: 200, y: 400))
        curl.dragMoved(to: CGPoint(x: 260, y: 400))
        curl.dragMoved(to: CGPoint(x: 198, y: 400))
        curl.dragMoved(to: CGPoint(x: 100, y: 400))
        XCTAssertTrue(curl.isDragging)
        curl.dragEnded(at: CGPoint(x: 100, y: 400), velocity: CGPoint(x: -200, y: 0))
        await wait("release") { !curl.isActive }
        assertAtRest(session, controller, on: 2)
    }

    func testCancelledDragFallsBack() async throws {
        let (session, controller, curl) = try await openReader()
        curl.dragBegan(at: CGPoint(x: 20, y: 400))
        curl.dragMoved(to: CGPoint(x: 200, y: 400))
        curl.dragCancelled()
        await wait("cancel") { !curl.isActive }
        assertAtRest(session, controller, on: 3)
    }

    func testVerticalDragLiftsNothing() async throws {
        let (session, controller, curl) = try await openReader()
        curl.dragBegan(at: CGPoint(x: 200, y: 200))
        curl.dragMoved(to: CGPoint(x: 210, y: 400))
        XCTAssertFalse(curl.isActive)
        curl.dragEnded(at: CGPoint(x: 210, y: 400), velocity: CGPoint(x: 10, y: 900))
        assertAtRest(session, controller, on: 3)
    }

    func testFirstPageGivesALittleAndComesBack() async throws {
        let (session, controller, curl) = try await openReader(spread: 0)
        curl.dragBegan(at: CGPoint(x: 300, y: 400))
        curl.dragMoved(to: CGPoint(x: 100, y: 400))
        XCTAssertTrue(curl.isActive)
        let scene = try XCTUnwrap(curl.scene())
        XCTAssertEqual(scene.leaves.count, 0, "there is no page to turn back to")
        let rest = try XCTUnwrap(controller.curlSpread(0)).frames[0]
        let shift = scene.pages[0].frame.minX - rest.minX
        XCTAssertLessThan(shift, -30)
        XCTAssertGreaterThan(shift, -100)
        curl.dragEnded(at: CGPoint(x: 100, y: 400), velocity: CGPoint(x: -900, y: 0))
        await wait("bounce") { !curl.isActive }
        assertAtRest(session, controller, on: 0)
        // From there the other way still turns.
        curl.dragBegan(at: CGPoint(x: 100, y: 400))
        curl.dragMoved(to: CGPoint(x: 300, y: 400))
        curl.dragEnded(at: CGPoint(x: 300, y: 400), velocity: .zero)
        await wait("turn") { !curl.isActive }
        assertAtRest(session, controller, on: 1)
    }

    func testFingerCatchesAFlyingPage() async throws {
        let (session, controller, curl) = try await openReader()
        session.turn(.next)
        try? await Task.sleep(for: .milliseconds(60))
        curl.dragBegan(at: CGPoint(x: 300, y: 400))
        curl.dragMoved(to: CGPoint(x: 280, y: 400))
        XCTAssertEqual(curl.scene()?.leaves.count, 1, "the same sheet, not another one")
        curl.dragMoved(to: CGPoint(x: 120, y: 400))
        curl.dragEnded(at: CGPoint(x: 120, y: 400), velocity: CGPoint(x: -300, y: 0))
        await wait("release") { !curl.isActive }
        assertAtRest(session, controller, on: 3)
    }

    func testLeftToRightBookTurnsTheOtherWay() async throws {
        prefs.applyDirection(.leftToRight)
        let (session, controller, curl) = try await openReader()
        curl.dragBegan(at: CGPoint(x: 380, y: 400))
        curl.dragMoved(to: CGPoint(x: 200, y: 400))
        curl.dragEnded(at: CGPoint(x: 200, y: 400), velocity: .zero)
        await wait("release") { !curl.isActive }
        assertAtRest(session, controller, on: 4)
    }

    // MARK: - Interruptions

    func testRotationMidTurnLandsOnThePageTurnedTo() async throws {
        let (session, controller, curl) = try await openReader()
        session.turn(.next)
        XCTAssertTrue(curl.isActive)
        session.viewportChanged(Self.landscape)
        layOut(controller, Self.landscape)
        XCTAssertFalse(curl.isActive)
        XCTAssertTrue(curl.view.isHidden)
        XCTAssertEqual(session.work?.pageMode, .spread)
        XCTAssertEqual(session.currentIdx, 4)
        assertAtRest(session, controller, on: session.currentSpread)
        XCTAssertEqual(curl.view.frame.size, Self.landscape)
        session.turn(.next)
        await wait("turn after the rotation") { !curl.isActive }
        assertAtRest(session, controller, on: session.currentSpread)
    }

    func testZoomCoverAndLeavingTheAppLandATurnAtOnce() async throws {
        let (session, controller, curl) = try await openReader()
        let interruptions: [(String, () -> Void)] = [
            ("zoom", { controller.scrollViewWillBeginZooming(controller.zoomScrollView, with: nil) }),
            ("a sheet", { controller.setCovered(true); controller.setCovered(false) }),
            ("leaving the app", {
                NotificationCenter.default.post(name: UIApplication.willResignActiveNotification,
                                                object: nil)
            }),
        ]
        for (i, (what, interrupt)) in interruptions.enumerated() {
            session.turn(.next)
            XCTAssertTrue(curl.isActive, what)
            interrupt()
            assertAtRest(session, controller, on: 4 + i)
        }
        // The same with a page under the finger: it lands where it shows.
        curl.dragBegan(at: CGPoint(x: 5, y: 400))
        curl.dragMoved(to: CGPoint(x: 120, y: 400))
        controller.scrollViewWillBeginZooming(controller.zoomScrollView, with: nil)
        assertAtRest(session, controller, on: 6)
        curl.dragMoved(to: CGPoint(x: 200, y: 400))
        XCTAssertFalse(curl.isActive, "that touch is over")
    }

    /// Not the finger's drag but its tap, after a wobble: the page it has
    /// just lifted goes over, and only that one.
    func testTapThatWobbledStillTurnsAsPaper() async throws {
        let (session, controller, curl) = try await openReader()
        curl.dragBegan(at: CGPoint(x: 60, y: 400))
        curl.dragMoved(to: CGPoint(x: 65, y: 401))
        XCTAssertTrue(curl.isDragging)
        session.turn(.next)
        XCTAssertTrue(curl.isActive, "no cut")
        XCTAssertEqual(curl.scene()?.leaves.count, 1)
        curl.dragMoved(to: CGPoint(x: 66, y: 401))
        curl.dragEnded(at: CGPoint(x: 66, y: 401), velocity: .zero)
        await wait("turn") { !curl.isActive }
        assertAtRest(session, controller, on: 4)
    }

    func testCommandWhileAPageIsHeldCutsToItsTarget() async throws {
        let (session, controller, curl) = try await openReader()
        curl.dragBegan(at: CGPoint(x: 5, y: 400))
        curl.dragMoved(to: CGPoint(x: 120, y: 400))
        session.turn(.next)
        assertAtRest(session, controller, on: 4)
    }

    func testZoomedPageKeepsTheFinger() async throws {
        let (session, controller, curl) = try await openReader()
        controller.zoomScrollView.setZoomScale(2, animated: false)
        XCTAssertTrue(session.isZoomed)
        XCTAssertFalse(controller.swipesTurnPages)
        XCTAssertFalse(curl.pan.isEnabled)
        controller.resetZoom(animated: false)
        XCTAssertTrue(curl.pan.isEnabled)
    }

    func testPeekStripStillSlides() async throws {
        prefs.landscapeSpread = false
        prefs.landscapePeek = true
        let (session, controller, curl) = try await openReader(size: Self.landscape)
        XCTAssertFalse(controller.curlsPages)
        XCTAssertFalse(curl.pan.isEnabled)
        XCTAssertTrue(controller.pagerScrollView.isScrollEnabled)
        session.turn(.next)
        XCTAssertFalse(curl.isActive)
        await wait("slide") { self.stripSpread(controller) == 4 }
        XCTAssertEqual(session.currentSpread, 4)
        XCTAssertTrue(curl.view.isHidden)
    }

    // MARK: - The hand-over

    /// The overlay places pages where the strip shows them, to the bit: a
    /// page must not move when one takes over from the other.
    func testOverlayAndStripPlacePagesAlike() async throws {
        for direction in ReadingDirection.allCases {
            for size in [Self.portrait, Self.landscape] {
                prefs.applyDirection(direction)
                let (session, controller, _) = try await openReader(spread: 2, size: size)
                let view = try XCTUnwrap(controller.pagerScrollView.subviews
                    .compactMap { $0 as? SpreadView }.first { $0.spreadIndex == 2 })
                view.layoutIfNeeded()
                let spread = try XCTUnwrap(controller.curlSpread(2))
                XCTAssertEqual(spread.pages, session.work?.spreads[2])
                let shown = view.subviews.compactMap { $0 as? PageImageView }
                    .map { $0.convert($0.bounds, to: controller.view) }
                XCTAssertEqual(shown.count, spread.frames.count)
                for (a, b) in zip(shown, spread.frames) {
                    XCTAssertEqual(a.minX, b.minX, accuracy: 1e-6, "\(direction) \(size)")
                    XCTAssertEqual(a.minY, b.minY, accuracy: 1e-6)
                    XCTAssertEqual(a.width, b.width, accuracy: 1e-6)
                    XCTAssertEqual(a.height, b.height, accuracy: 1e-6)
                }
            }
        }
    }

    func testLoadedPagesTurnWithTheirBitmaps() async throws {
        let (session, controller, curl) = try await openReader()
        await wait("pages") {
            (2...4).allSatisfy { controller.curlImage(ofPage: $0) != nil }
        }
        session.turn(.next)
        let scene = try XCTUnwrap(curl.scene())
        for print in scene.pages.map(\.print) + scene.leaves.map(\.front) {
            guard case .picture = print else { return XCTFail("an empty page in the air") }
        }
        XCTAssertTrue(curl.shows(4))
        XCTAssertFalse(curl.shows(7))
        await wait("turn") { !curl.isActive }
    }

    /// Nothing runs and nothing is on screen once the pages are down.
    func testNothingRunsAtRest() async throws {
        let (session, _, curl) = try await openReader()
        session.turn(.next)
        await wait("turn") { !curl.isActive }
        let ticks = curl.framesDrawn
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(curl.framesDrawn, ticks)
        XCTAssertTrue(curl.view.isHidden)
    }
}
