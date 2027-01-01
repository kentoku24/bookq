import BookqCore
import Metal
import os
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
    /// Pages whose bytes do not come yet.
    private let heldBack = OSAllocatedUnfairLock(initialState: Set<String>())
    /// Pages whose bytes are no picture; their thumbnails are.
    private let brokenPages = OSAllocatedUnfairLock(initialState: Set<String>())
    /// Pages that are long strips.
    private let stripPages = OSAllocatedUnfairLock(initialState: Set<String>())
    private var opened: [(ReaderSession, ReaderPagerController)] = []

    override func setUp() async throws {
        // Without one the pages slide, which other tests cover.
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "no GPU on this machine")
        StubURLProtocol.reset()
        suiteName = "PageCurlTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        prefs = ReaderPreferences(defaults: defaults)
        prefs.paperPageTurn = true
        prefs.paper = .white   // the automatic one depends on the screen
        UserDefaults.standard.removeObject(forKey: ReadingProgressStore.storageKey(scope: Self.scope))
        progress = ReadingProgressStore(scopeProvider: { Self.scope })
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PageCurlTests-\(UUID().uuidString)", isDirectory: true)
        offline = OfflineStore(apiProvider: { nil }, root: root.appendingPathComponent("offline"))
        pipeline = ImagePipeline(diskRoot: root.appendingPathComponent("images"),
                                 memoryLimitBytes: 64 * 1024 * 1024, aspectRatioFile: nil)
        // Every page loads at once, each in its own shade.
        let heldBack = self.heldBack, brokenPages = self.brokenPages, stripPages = self.stripPages
        pipeline.configure(ImagePipeline.Configuration(scope: Self.scope, fetch: { url, _ in
            let isPage = !url.path.contains("/thumb/")
            while isPage, heldBack.withLock({ $0.contains(url.lastPathComponent) }) {
                try await Task.sleep(for: .milliseconds(5))
            }
            if isPage, brokenPages.withLock({ $0.contains(url.lastPathComponent) }) {
                return .data(Data("no picture".utf8), etag: nil)
            }
            let isStrip = stripPages.withLock { $0.contains(url.lastPathComponent) }
            return .data(Self.makePNG(shade: CGFloat(url.path.hashValue & 0xff) / 255,
                                      size: isStrip ? CGSize(width: 100, height: 1500)
                                          : CGSize(width: 280, height: 400)), etag: nil)
        }))
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        window = UIWindow(windowScene: try XCTUnwrap(scene))
    }

    override func tearDown() async throws {
        guard window != nil else { return }   // skipped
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

    nonisolated private static func makePNG(shade: CGFloat, size: CGSize) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            UIColor(white: 0.3 + 0.7 * shade, alpha: 1).setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }

    /// A 12-page chapter open on `spread` in a window of its own. In portrait
    /// its pages are all on sheets of their own, so that every turn is paper,
    /// unless they are `paired`: 0 1 | 2 3 | 4 5 | …
    private func openReader(spread: Int = 3, size: CGSize = portrait, paired: Bool = false) async throws
        -> (ReaderSession, ReaderPagerController, PageCurl) {
        let (session, controller) = try await openBook(spread: spread, size: size, paired: paired)
        return (session, controller, try XCTUnwrap(controller.curl))
    }

    /// The same, whichever way its pages turn.
    private func openBook(spread: Int = 3, size: CGSize = portrait, paired: Bool = false) async throws
        -> (ReaderSession, ReaderPagerController) {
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
        controller.isReduceMotionEnabled = { false }
        opened.append((session, controller))
        window.rootViewController = controller
        window.isHidden = false
        controller.loadViewIfNeeded()
        if prefs.paperPageTurn { await wait("shaders") { controller.curl != nil } }
        await session.load(viewport: size)
        XCTAssertEqual(session.loadState, .ready)
        if size == Self.portrait, !paired {
            for page in 0..<11 { session.evidence.pins[page] = .apart }
            session.regroup(atOnce: true)
        }
        layOut(controller, size)
        let page = try XCTUnwrap(session.work?.spreads[safe: spread]?.first)
        session.goTo(page: page, animated: false)
        XCTAssertEqual(session.currentSpread, spread)
        return (session, controller)
    }

    private func layOut(_ controller: ReaderPagerController, _ size: CGSize) {
        controller.view.frame = CGRect(origin: .zero, size: size)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
    }

    /// The limit is for a loaded CI Mac: the shaders may still have to be
    /// compiled, and a turn takes at least 17 frames, however long those are.
    private func wait(_ what: String, upTo limit: Duration = .seconds(20),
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

    /// The view of a page that is alone on its spread.
    private func pageView(_ spread: Int, _ controller: ReaderPagerController) throws -> PageImageView {
        try XCTUnwrap(controller.pagerScrollView.subviews
            .compactMap { $0 as? SpreadView }.first { $0.spreadIndex == spread }?
            .subviews.compactMap { $0 as? PageImageView }.first)
    }

    // MARK: - Commands

    func testTapTurnIsPaperAndEndsOnTheStrip() async throws {
        let (session, controller, curl) = try await openReader()
        XCTAssertTrue(controller.curlsPages)
        XCTAssertTrue(controller.swipesTurnPages)
        XCTAssertFalse(controller.pagerScrollView.isScrollEnabled, "the paper has the swipes")
        for (intent, target) in [(TapIntent.next, 4), (.next, 5), (.previous, 4)] {
            let landings = session.landings
            session.turn(intent)
            XCTAssertTrue(curl.isActive)
            XCTAssertFalse(curl.view.isHidden, "up on the frame that answers the tap")
            XCTAssertEqual(stripSpread(controller), target, "the strip waits underneath")
            XCTAssertEqual(session.landings, landings, "not down yet")
            await wait("turn") { !curl.isActive }
            assertAtRest(session, controller, on: target)
            XCTAssertEqual(session.landings, landings + 1, "the engine says once that it is")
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
        let landings = session.landings
        controller.scroll(to: 3, animated: true)
        XCTAssertFalse(curl.isActive)
        assertAtRest(session, controller, on: 3)
        XCTAssertEqual(session.landings, landings + 1)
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

    /// Which way a page goes when it is let go: the swipe rule of the strip
    /// and the web, and where that leaves it open, any flick.
    func testReleaseRule() {
        func commit(_ travel: Double, _ speed: Double) -> Int? {
            PageCurl.commit(travel: travel, speed: speed, width: 400)
        }
        XCTAssertEqual(commit(45, 0), 1, "more than a tenth of the page")
        XCTAssertEqual(commit(-45, 0), -1)
        XCTAssertNil(commit(30, 0))
        XCTAssertNil(commit(30, 150), "slower than a flick")
        XCTAssertEqual(commit(15, 250), 1, "a light flick")
        XCTAssertEqual(commit(-15, -250), -1)
        XCTAssertEqual(commit(120, -900), -1, "thrown back")
    }

    func testLightFlickTurnsThePage() async throws {
        let (session, controller, curl) = try await openReader()
        curl.dragBegan(at: CGPoint(x: 100, y: 400))
        curl.dragMoved(to: CGPoint(x: 118, y: 402))
        curl.dragEnded(at: CGPoint(x: 118, y: 402), velocity: CGPoint(x: 260, y: 20))
        XCTAssertEqual(session.currentSpread, 4)
        await wait("flick") { !curl.isActive }
        assertAtRest(session, controller, on: 4)
    }

    /// The finger was gone before the recognizer had reported a movement.
    func testFlickWithoutAMoveTurnsThePage() async throws {
        let (session, controller, curl) = try await openReader()
        for (speed, target) in [(1400.0, 4), (-1400, 3)] {
            curl.dragBegan(at: CGPoint(x: 150, y: 400))
            curl.dragEnded(at: CGPoint(x: 150, y: 400), velocity: CGPoint(x: speed, y: 100))
            XCTAssertTrue(curl.isActive)
            await wait("flick") { !curl.isActive }
            assertAtRest(session, controller, on: target)
        }
        curl.dragBegan(at: CGPoint(x: 150, y: 400))
        curl.dragEnded(at: CGPoint(x: 150, y: 400), velocity: CGPoint(x: 400, y: 1400))
        XCTAssertFalse(curl.isActive, "that one went down the page")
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

    /// Pulled again while it is still coming back, or pulled on while the
    /// last page is still coming down, the book moves on from where it is.
    func testPullAtTheEndNeverJumps() async throws {
        let (session, controller, curl) = try await openReader(spread: 0)
        let rest = try XCTUnwrap(controller.curlSpread(0)).frames[0].minX
        func shift() throws -> CGFloat {
            try XCTUnwrap(curl.scene()).pages[0].frame.minX - rest
        }
        curl.dragBegan(at: CGPoint(x: 300, y: 400))
        curl.dragMoved(to: CGPoint(x: 100, y: 400))
        curl.dragEnded(at: CGPoint(x: 100, y: 400), velocity: .zero)
        let released = try shift()
        XCTAssertLessThan(released, -30)
        curl.dragBegan(at: CGPoint(x: 300, y: 400))
        curl.dragMoved(to: CGPoint(x: 298, y: 400))
        XCTAssertEqual(try shift(), released, accuracy: 3)
        curl.dragMoved(to: CGPoint(x: 280, y: 400))
        XCTAssertLessThan(try shift(), released - 3, "and on from there")
        curl.dragEnded(at: CGPoint(x: 280, y: 400), velocity: .zero)
        await wait("bounce") { !curl.isActive }

        session.goTo(page: 10, animated: false)
        session.turn(.next)
        let end = try XCTUnwrap(controller.curlSpread(11)).frames[0].minX
        curl.dragBegan(at: CGPoint(x: 100, y: 400))
        curl.dragMoved(to: CGPoint(x: 300, y: 400))
        XCTAssertFalse(curl.isDragging, "the last page is still on its way")
        await wait("last page") { !curl.isActive }
        curl.dragMoved(to: CGPoint(x: 302, y: 400))
        XCTAssertTrue(curl.isDragging)
        XCTAssertEqual(try XCTUnwrap(curl.scene()).pages[0].frame.minX, end, accuracy: 3)
        curl.dragCancelled()
        await wait("bounce") { !curl.isActive }
        assertAtRest(session, controller, on: 11)
    }

    /// Turned on from the last page, by the finger as by a tap: the end face.
    func testDragPastTheLastPageReachesTheEnd() async throws {
        let (session, controller, curl) = try await openReader(spread: 11)
        func drag(to x: CGFloat) {
            curl.dragBegan(at: CGPoint(x: 100, y: 400))
            curl.dragMoved(to: CGPoint(x: x, y: 400))
            curl.dragEnded(at: CGPoint(x: x, y: 400), velocity: .zero)
        }
        drag(to: 115)
        await wait("bounce") { !curl.isActive }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(session.endReached, "it only gave a little")
        drag(to: 300)
        await wait("the end") { session.endReached }
        controller.setCovered(true)
        XCTAssertTrue(curl.isActive, "it goes back under the end face, not at once")
        await wait("bounce") { !curl.isActive }
        assertAtRest(session, controller, on: 11)
    }

    /// Two quick flicks at the page before the last: the second one comes
    /// while the last page is still on its way.
    func testFlickOnWhileTheLastPageComesDownReachesTheEnd() async throws {
        let (session, controller, curl) = try await openReader(spread: 10)
        for _ in 0..<2 {
            curl.dragBegan(at: CGPoint(x: 100, y: 400))
            curl.dragMoved(to: CGPoint(x: 130, y: 400))
            curl.dragEnded(at: CGPoint(x: 130, y: 400), velocity: CGPoint(x: 900, y: 0))
        }
        XCTAssertEqual(session.currentSpread, 11)
        await wait("the end") { session.endReached }
        await wait("the last page") { !curl.isActive }
        assertAtRest(session, controller, on: 11)
    }

    /// The app goes away under the finger: until it lets go, the reader is
    /// where the drag began.
    func testPageUnderTheFingerIsNotReadYet() async throws {
        let (session, _, curl) = try await openReader(size: Self.landscape)
        let start = session.currentIdx
        curl.dragBegan(at: CGPoint(x: 160, y: 200))
        curl.dragMoved(to: CGPoint(x: 700, y: 200))
        XCTAssertEqual(session.currentSpread, 4)
        session.flush()
        XCTAssertEqual(progress.entries["Book"]?.page, start, "held")
        curl.dragEnded(at: CGPoint(x: 700, y: 200), velocity: .zero)
        session.flush()
        XCTAssertEqual(progress.entries["Book"]?.page, session.currentIdx, "let go")
        await wait("release") { !curl.isActive }
    }

    /// The system's bars go once the page lies still (`followBars`): a sheet
    /// in the air is not, however long it is held there.
    func testTheBarsWaitForThePaper() async throws {
        let (session, controller, curl) = try await openReader(size: Self.landscape)
        XCTAssertTrue(session.barsVisible)
        curl.dragBegan(at: CGPoint(x: 160, y: 200))
        curl.dragMoved(to: CGPoint(x: 700, y: 200))
        XCTAssertEqual(session.currentSpread, 4)
        XCTAssertFalse(session.chromeVisible)
        try await Task.sleep(for: ReaderSession.barsDelay * 3)
        XCTAssertTrue(session.barsVisible, "gone under the held sheet")
        curl.dragEnded(at: CGPoint(x: 700, y: 200), velocity: .zero)
        await wait("release") { !curl.isActive }
        XCTAssertTrue(session.barsVisible, "gone in the frame it lands in")
        await wait("bars") { !session.barsVisible }
        assertAtRest(session, controller, on: 4)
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

    // MARK: - The feature flag

    /// The paper's overlay, wherever it is.
    private func overlays(_ controller: ReaderPagerController) -> Int {
        controller.view.subviews.filter { $0 is CurlOverlayView }.count
    }

    /// As the settings do it to an open book.
    private func switchPaper(_ on: Bool, _ controller: ReaderPagerController) {
        controller.apply(paperPageTurn: on)
        controller.view.layoutIfNeeded()
    }

    /// Off, there is no paper at all: nothing made, nothing in the view tree,
    /// and the strip turns the pages.
    func testSwitchedOffThePagesSlide() async throws {
        prefs.paperPageTurn = false
        let (session, controller) = try await openBook()
        // Time enough for shaders that are compiled already.
        _ = await Task.detached { CurlPipelines.shared }.value
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(controller.curl)
        XCTAssertFalse(controller.curlsPages)
        XCTAssertEqual(overlays(controller), 0)
        XCTAssertTrue(controller.pagerScrollView.isScrollEnabled)
        let landings = session.landings
        session.turn(.next)
        XCTAssertNotEqual(stripSpread(controller), 4, "it slides there")
        await wait("slide") { session.landings > landings }
        XCTAssertEqual(session.currentSpread, 4)
        XCTAssertEqual(stripSpread(controller), 4)
    }

    /// Off, a sheet over the reader or a glance at another app leaves a
    /// running slide alone, as before there was any paper.
    func testSwitchedOffInterruptionsLeaveTheSlideAlone() async throws {
        prefs.paperPageTurn = false
        let (session, controller) = try await openBook()
        let landings = session.landings
        session.turn(.next)
        controller.setCovered(true)
        NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
        NotificationCenter.default.post(
            name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
        controller.view.layoutIfNeeded()
        XCTAssertEqual(session.landings, landings, "still on its way")
        await wait("slide") { session.landings > landings }
        XCTAssertEqual(session.landings, landings + 1)
        XCTAssertEqual(stripSpread(controller), 4)
    }

    /// Switched while a book is open, the next turn is the other kind, and
    /// the reader stays on the page.
    func testSwitchingChangesTheOpenBook() async throws {
        prefs.paperPageTurn = false
        let (session, controller) = try await openBook()
        for _ in 0..<2 {
            let start = session.currentSpread
            switchPaper(true, controller)
            await wait("paper") { controller.curlsPages }
            XCTAssertEqual(overlays(controller), 1)
            XCTAssertFalse(controller.pagerScrollView.isScrollEnabled)
            assertAtRest(session, controller, on: start)
            session.turn(.next)
            XCTAssertEqual(controller.curl?.isActive, true)
            await wait("turn") { controller.curl?.isActive == false }
            assertAtRest(session, controller, on: start + 1)

            weak let paper = controller.curl
            switchPaper(false, controller)
            XCTAssertNil(controller.curl)
            XCTAssertEqual(overlays(controller), 0)
            XCTAssertTrue(controller.pagerScrollView.isScrollEnabled)
            XCTAssertEqual(session.currentSpread, start + 1)
            XCTAssertEqual(stripSpread(controller), start + 1)
            await wait("the paper's memory") { paper == nil }
            let landings = session.landings
            session.turn(.next)
            await wait("slide") { session.landings > landings }
            XCTAssertEqual(stripSpread(controller), start + 2)
        }
    }

    func testSwitchingOffMidTurnLandsIt() async throws {
        let (session, controller, _) = try await openReader()
        session.turn(.next)
        let landings = session.landings
        switchPaper(false, controller)
        XCTAssertNil(controller.curl)
        XCTAssertEqual(session.currentSpread, 4)
        XCTAssertEqual(stripSpread(controller), 4)
        XCTAssertEqual(session.landings, landings + 1)
    }

    /// The paper is ready while the strip slides, and the device is turned
    /// before that has landed: the paper has the next turn all the same.
    func testPaperReadyMidSlideTakesOverAfterARotation() async throws {
        prefs.paperPageTurn = false
        let (session, controller) = try await openBook()
        switchPaper(true, controller)
        session.turn(.next)
        _ = await Task.detached { CurlPipelines.shared }.value
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(controller.curl, "never under a slide")
        session.viewportChanged(Self.landscape)
        layOut(controller, Self.landscape)
        XCTAssertTrue(controller.curlsPages)
        XCTAssertEqual(session.currentIdx, 4)
        assertAtRest(session, controller, on: session.currentSpread)
    }

    /// Switched on and off again before the shaders are there: the late
    /// answer must not bring the paper back.
    func testSwitchedOffWhileThePaperIsBeingMade() async throws {
        prefs.paperPageTurn = false
        let (_, controller) = try await openBook()
        switchPaper(true, controller)
        switchPaper(false, controller)
        _ = await Task.detached { CurlPipelines.shared }.value
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(controller.curl)
        XCTAssertTrue(controller.pagerScrollView.isScrollEnabled)
        // On twice in a row makes one overlay.
        switchPaper(true, controller)
        switchPaper(false, controller)
        switchPaper(true, controller)
        await wait("paper") { controller.curlsPages }
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(overlays(controller), 1)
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
            let landings = session.landings
            session.turn(.next)
            XCTAssertTrue(curl.isActive, what)
            interrupt()
            assertAtRest(session, controller, on: 4 + i)
            XCTAssertEqual(session.landings, landings + 1, what)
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
        XCTAssertTrue(controller.isStripHeld)
        let fingers = try XCTUnwrap(controller.view.gestureRecognizers?
            .compactMap { $0 as? FingerTapRecognizer }.first)
        let finger = HandTouch(CGPoint(x: 60, y: 400))
        fingers.touchesBegan([finger], with: HandEvent([finger]))
        finger.point = CGPoint(x: 65, y: 401)
        (finger.time, finger.now) = (0.05, .ended)
        fingers.touchesEnded([finger], with: HandEvent([finger]))
        XCTAssertEqual(session.currentSpread, 4)
        XCTAssertTrue(curl.isActive, "no cut")
        XCTAssertEqual(curl.scene()?.leaves.count, 1)
        curl.dragMoved(to: CGPoint(x: 66, y: 401))
        curl.dragEnded(at: CGPoint(x: 66, y: 401), velocity: .zero)
        await wait("turn") { !curl.isActive }
        assertAtRest(session, controller, on: 4)
    }

    /// Quick taps, the second of which slips a little and so catches the page
    /// the first has sent off: two pages all the same.
    func testTapThatCatchesAFlyingPageTurnsTheNextOne() async throws {
        let (session, controller, curl) = try await openReader()
        session.turn(.next)
        curl.dragBegan(at: CGPoint(x: 60, y: 400))
        curl.dragMoved(to: CGPoint(x: 56, y: 400))
        XCTAssertTrue(curl.isDragging, "caught")
        XCTAssertEqual(session.currentSpread, 4, "it may be a tap")
        curl.dragMoved(to: CGPoint(x: 45, y: 400))
        XCTAssertEqual(session.currentSpread, 3, "a drag back")
        curl.dragMoved(to: CGPoint(x: 56, y: 400))
        curl.dragEnded(at: CGPoint(x: 56, y: 400), velocity: .zero)
        await wait("down") { !curl.isActive }
        assertAtRest(session, controller, on: session.currentSpread)

        session.goTo(page: 3, animated: false)
        session.turn(.next)
        curl.dragBegan(at: CGPoint(x: 60, y: 400))
        curl.dragMoved(to: CGPoint(x: 56, y: 400))
        let fingers = try XCTUnwrap(controller.view.gestureRecognizers?
            .compactMap { $0 as? FingerTapRecognizer }.first)
        let finger = HandTouch(CGPoint(x: 60, y: 400))
        fingers.touchesBegan([finger], with: HandEvent([finger]))
        finger.point = CGPoint(x: 56, y: 400)
        (finger.time, finger.now) = (0.05, .ended)
        fingers.touchesEnded([finger], with: HandEvent([finger]))
        XCTAssertEqual(session.currentSpread, 5)
        curl.dragEnded(at: CGPoint(x: 56, y: 400), velocity: .zero)
        await wait("turns") { !curl.isActive }
        assertAtRest(session, controller, on: 5)
    }

    /// The same, and a pinch begins: the page lands where the strip is.
    func testCaughtPageLandsWhereTheStripIs() async throws {
        let (session, controller, curl) = try await openReader()
        for (intent, from, to, spread) in [(TapIntent.next, 60.0, 56.0, 4), (.previous, 60, 64, 3)] {
            session.turn(intent)
            curl.dragBegan(at: CGPoint(x: from, y: 400))
            curl.dragMoved(to: CGPoint(x: to, y: 400))
            XCTAssertTrue(curl.isDragging)
            controller.scrollViewWillBeginZooming(controller.zoomScrollView, with: nil)
            assertAtRest(session, controller, on: spread)
        }
    }

    func testCommandWhileAPageIsHeldCutsToItsTarget() async throws {
        let (session, controller, curl) = try await openReader()
        curl.dragBegan(at: CGPoint(x: 5, y: 400))
        curl.dragMoved(to: CGPoint(x: 120, y: 400))
        let landings = session.landings
        session.turn(.next)
        assertAtRest(session, controller, on: 4)
        XCTAssertEqual(session.landings, landings + 1)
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

    /// A long strip is no sheet of paper. To it, on it and from it the strip
    /// of spreads slides, for taps and swipes alike; the turns before and
    /// after are paper.
    func testLongStripsSlide() async throws {
        stripPages.withLock { $0 = ["p05.jpg"] }
        let (session, controller, curl) = try await openReader()
        await wait("the strip's shape") { session.work?.longStrip(inSpread: 5) != nil }
        XCTAssertNil(controller.curlSpread(5))
        XCTAssertTrue(controller.curlsPages)
        XCTAssertTrue(curl.pan.isEnabled)

        session.turn(.next)
        XCTAssertTrue(curl.isActive)
        XCTAssertFalse(curl.pan.isEnabled, "the next swipe leads to the strip")
        XCTAssertTrue(controller.pagerScrollView.isScrollEnabled)
        session.turn(.next)
        XCTAssertFalse(curl.isActive, "that one slides")
        XCTAssertTrue(curl.view.isHidden)
        XCTAssertLessThan(controller.stripPosition, 4.9)
        await wait("the strip") { abs(controller.stripPosition - 5) < 0.001 && !controller.isSliding }
        XCTAssertEqual(session.currentSpread, 5)
        XCTAssertFalse(controller.curlsPages)
        XCTAssertNotNil(controller.currentStripView)

        for spread in [6, 7] {
            session.turn(.next, pastStrip: true)
            XCTAssertFalse(curl.isActive)
            await wait("slide") { !controller.isSliding }
            assertAtRest(session, controller, on: spread)
        }
        XCTAssertTrue(controller.curlsPages)
        XCTAssertFalse(controller.pagerScrollView.isScrollEnabled)
        session.turn(.next)
        XCTAssertTrue(curl.isActive)
        await wait("turn") { !curl.isActive }
        assertAtRest(session, controller, on: 8)
        session.goTo(page: 5, animated: true)
        XCTAssertFalse(curl.isActive, "a jump there slides, too")
        await wait("jump") { !controller.isSliding }
        assertAtRest(session, controller, on: 5)
    }

    /// While the strip slides, the finger gets the strip, wherever it goes
    /// and whatever becomes known of the pages meanwhile. The paper has it
    /// again at rest, open where the reader is.
    func testSlidingStripKeepsTheFinger() async throws {
        stripPages.withLock { $0 = ["p05.jpg"] }
        let (session, controller, curl) = try await openReader()
        await wait("the strip's shape") { session.work?.longStrip(inSpread: 5) != nil }
        let pager = controller.pagerScrollView
        XCTAssertTrue(curl.pan.isEnabled)
        for page in [5, 8, 5, 6, 7] {
            session.goTo(page: page, animated: true)
            XCTAssertFalse(curl.isActive, "to \(page)")
            for _ in 0..<2 {
                XCTAssertTrue(controller.isSliding, "to \(page)")
                XCTAssertFalse(curl.pan.isEnabled, "to \(page)")
                XCTAssertTrue(pager.isScrollEnabled, "to \(page)")
                controller.pageGeometryChanged()
            }
            await wait("slide") { !controller.isSliding }
            assertAtRest(session, controller, on: page)
            XCTAssertEqual(curl.pan.isEnabled, page > 6, "at \(page)")
            XCTAssertEqual(pager.isScrollEnabled, page <= 6, "at \(page)")
        }
        curl.dragBegan(at: CGPoint(x: 330, y: 400))
        curl.dragMoved(to: CGPoint(x: 300, y: 400))
        XCTAssertEqual(curl.scene()?.leaves.count, 1)
        curl.dragCancelled()
        await wait("down") { !curl.isActive }
        assertAtRest(session, controller, on: 7)
    }

    /// The same while it glides after a swipe, away from a long strip.
    func testGlidingStripIsNotStopped() async throws {
        stripPages.withLock { $0 = ["p05.jpg"] }
        let (session, controller, curl) = try await openReader(spread: 6)
        await wait("the strip's shape") { session.work?.longStrip(inSpread: 5) != nil }
        let pager = controller.pagerScrollView
        var target = pager.contentOffset
        // As UIKit has it. The page ahead may arrive in this very moment, and
        // a strip that nothing moves would hand the finger to the paper.
        try pretend(pager, dragging: true) {
            controller.scrollViewWillBeginDragging(pager)
            controller.scrollViewWillEndDragging(pager, withVelocity: CGPoint(x: -1, y: 0),
                                                 targetContentOffset: &target)
        }
        XCTAssertEqual(session.currentSpread, 7)
        try pretend(pager, decelerating: true) {
            controller.pageGeometryChanged()
            XCTAssertTrue(pager.isScrollEnabled)
            XCTAssertFalse(curl.pan.isEnabled)
        }
        pager.contentOffset = target
        controller.scrollViewDidEndDecelerating(pager)
        assertAtRest(session, controller, on: 7)
        XCTAssertFalse(pager.isScrollEnabled)
        XCTAssertTrue(curl.pan.isEnabled)
        for page in [8, 9] {
            session.turn(.next)
            XCTAssertTrue(curl.isActive)
            await wait("turn") { !curl.isActive }
            assertAtRest(session, controller, on: page)
        }
    }

    /// The strip gets the finger while the page before it still comes down.
    func testSwipeToALongStripWhileThePageBeforeItLands() async throws {
        stripPages.withLock { $0 = ["p05.jpg"] }
        let (session, controller, curl) = try await openReader()
        await wait("the strip's shape") { session.work?.longStrip(inSpread: 5) != nil }
        curl.dragBegan(at: CGPoint(x: 60, y: 400))
        curl.dragMoved(to: CGPoint(x: 160, y: 400))
        curl.dragEnded(at: CGPoint(x: 160, y: 400), velocity: CGPoint(x: 600, y: 0))
        XCTAssertTrue(curl.isActive)
        let pager = controller.pagerScrollView
        XCTAssertTrue(pager.isScrollEnabled)
        controller.scrollViewWillBeginDragging(pager)
        XCTAssertFalse(curl.isActive)
        XCTAssertEqual(session.currentSpread, 4)
        var target = pager.contentOffset
        controller.scrollViewWillEndDragging(pager, withVelocity: CGPoint(x: -1, y: 0),
                                             targetContentOffset: &target)
        XCTAssertEqual(session.currentSpread, 5)
        pager.contentOffset = target
        controller.scrollViewDidEndDecelerating(pager)
        assertAtRest(session, controller, on: 5)
    }

    // MARK: - The two pages of an opening

    /// Portrait shows an open book one page at a time. From the first page of
    /// an opening to the second, and back, no sheet is turned: that slides.
    func testWithinAnOpeningPagesSlide() async throws {
        for direction in ReadingDirection.allCases {
            prefs.applyDirection(direction)
            let (session, controller, curl) = try await openReader(spread: 2, paired: true)
            XCTAssertTrue(controller.curlsPages)
            for (intent, target, isPaper) in [(TapIntent.next, 3, false), (.next, 4, true),
                                              (.next, 5, false), (.previous, 4, false),
                                              (.previous, 3, true), (.previous, 2, false)] {
                let what = "\(direction): to \(target)", landings = session.landings
                session.turn(intent)
                XCTAssertEqual(curl.isActive, isPaper, what)
                XCTAssertEqual(curl.view.isHidden, !isPaper, what)
                XCTAssertTrue(controller.isSliding, "\(what): no cut")
                await wait("turn") { !controller.isSliding }
                assertAtRest(session, controller, on: target)
                XCTAssertEqual(session.landings, landings + 1, what)
            }
        }
    }

    /// Landscape on single pages is left as it is.
    func testWithinAnOpeningPagesTurnInLandscape() async throws {
        prefs.landscapeSpread = false
        prefs.landscapePeek = false
        let (session, controller, curl) = try await openReader(spread: 2, size: Self.landscape)
        XCTAssertEqual(session.work?.pageMode, .single)
        session.turn(.next)
        XCTAssertTrue(curl.isActive)
        await wait("turn") { !curl.isActive }
        assertAtRest(session, controller, on: 3)
    }

    /// Each swipe goes to one of the two, by the side it leads to.
    func testASwipeGoesToTheStripWithinAnOpening() async throws {
        let (session, controller, curl) = try await openReader(spread: 2, paired: true)
        let pager = controller.pagerScrollView
        /// Who begins for a finger that has moved by `x`, `y`.
        func begins(_ x: CGFloat, _ y: CGFloat = 0) -> (paper: Bool, strip: Bool) {
            let pan = SwipedPan()
            pan.moved = CGPoint(x: x, y: y)
            XCTAssertTrue(curl.pan.isEnabled && pager.isScrollEnabled)
            return (!controller.stripTakes(pan), controller.stripTakes(pan))
        }
        XCTAssertTrue(begins(12) == (false, true), "on to 3")
        XCTAssertTrue(begins(-12) == (true, false), "back to 1")
        XCTAssertTrue(begins(3, 12) == (true, false), "down the page")
        session.goTo(page: 3, animated: false)
        XCTAssertTrue(begins(12) == (true, false), "on to 4")
        XCTAssertTrue(begins(-12) == (false, true), "back to 2")

        // On its way the strip keeps the finger, whichever way that goes.
        var target = pager.contentOffset
        controller.scrollViewWillBeginDragging(pager)
        controller.scrollViewWillEndDragging(pager, withVelocity: CGPoint(x: 1, y: 0),
                                             targetContentOffset: &target)
        XCTAssertEqual(session.currentSpread, 2)
        XCTAssertTrue(begins(12) == (false, true))
        XCTAssertTrue(begins(-12) == (false, true))
        pager.contentOffset = target
        controller.scrollViewDidEndDecelerating(pager)
        assertAtRest(session, controller, on: 2)
        XCTAssertTrue(begins(-12) == (true, false), "at rest again")

        // And the paper lies open where the strip has led.
        curl.dragBegan(at: CGPoint(x: 330, y: 400))
        curl.dragMoved(to: CGPoint(x: 100, y: 400))
        curl.dragEnded(at: CGPoint(x: 100, y: 400), velocity: .zero)
        await wait("turn") { !curl.isActive }
        assertAtRest(session, controller, on: 1)
    }

    /// A finger that has lifted a page and goes back past where it began lays
    /// it down, but the page on the other side is none to be lifted.
    func testDragBackWithinAnOpeningLiftsNothing() async throws {
        let (session, controller, curl) = try await openReader(spread: 2, paired: true)
        curl.dragBegan(at: CGPoint(x: 200, y: 400))
        curl.dragMoved(to: CGPoint(x: 140, y: 400))
        XCTAssertTrue(curl.isDragging)
        curl.dragMoved(to: CGPoint(x: 202, y: 400))
        curl.dragMoved(to: CGPoint(x: 300, y: 400))
        XCTAssertFalse(curl.isDragging)
        curl.dragEnded(at: CGPoint(x: 300, y: 400), velocity: CGPoint(x: 900, y: 0))
        await wait("down") { !curl.isActive }
        assertAtRest(session, controller, on: 2)
    }

    /// Tapped on before the page is down: the sheet makes way for the slide,
    /// and taps during a slide go on sliding.
    func testQuickTapsAcrossOpenings() async throws {
        let (session, controller, curl) = try await openReader(spread: 1, paired: true)
        session.turn(.next)
        XCTAssertTrue(curl.isActive)
        for target in [3, 4, 5] {
            try? await Task.sleep(for: .milliseconds(40))
            session.turn(.next)
            XCTAssertFalse(curl.isActive, "to \(target)")
            XCTAssertTrue(curl.view.isHidden)
            XCTAssertEqual(session.currentSpread, target)
        }
        await wait("slides") { !controller.isSliding }
        assertAtRest(session, controller, on: 5)
        session.turn(.next)
        XCTAssertTrue(curl.isActive, "paper again")
        await wait("turn") { !curl.isActive }
        assertAtRest(session, controller, on: 6)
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
            (2...4).allSatisfy { controller.curlPicture(ofPage: $0) != nil }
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

    /// A page that arrives while the paper turns is on the paper at once: the
    /// strip must not still be fading it in when the paper is gone.
    func testPageThatArrivedMidTurnIsThereWhenItLands() async throws {
        heldBack.withLock { $0 = ["p04.jpg"] }
        let (session, controller, curl) = try await openReader()
        session.turn(.next)
        curl.timeScale = 0.01   // it is still in the air when the page is there
        XCTAssertNil(controller.curlPicture(ofPage: 4))
        XCTAssertFalse(curl.shows(4), "an empty page is not the page")
        let page = try pageView(4, controller)
        heldBack.withLock { $0 = [] }
        await wait("page") { page.displayedImage != nil }
        XCTAssertTrue(curl.isActive)
        controller.scrollViewWillBeginZooming(controller.zoomScrollView, with: nil)
        assertAtRest(session, controller, on: 4)
        let bitmap = try XCTUnwrap(page.subviews.compactMap { $0 as? UIImageView }.first)
        XCTAssertNotNil(bitmap.image)
        XCTAssertNil(bitmap.layer.animation(forKey: "opacity"))
        XCTAssertEqual(bitmap.alpha, 1)
    }

    /// A page that fails empties its frame, though the page list has left a
    /// thumbnail of it in memory: the paper must not bring that back.
    func testFailedPageIsEmptyOnThePaperToo() async throws {
        heldBack.withLock { $0 = ["p04.jpg"] }
        brokenPages.withLock { $0 = ["p04.jpg"] }
        let (session, controller, curl) = try await openReader(spread: 9)
        let thumb = try XCTUnwrap(session.thumbnailURL(ofPage: 4, width: 400))
        _ = try await pipeline.image(ImageRequest(url: thumb, target: .fit(width: 384, height: 384)))
        session.goTo(page: 3, animated: false)
        XCTAssertNotNil(controller.curlPicture(ofPage: 4), "the thumbnail stands in")
        func turnsWithPicture() throws -> Bool {
            session.turn(.next)
            let scene = try XCTUnwrap(curl.scene())
            XCTAssertEqual(scene.pages.count, 1, "the page that comes up")
            if case .picture = try XCTUnwrap(scene.pages.first).print { return true }
            return false
        }
        XCTAssertTrue(try turnsWithPicture())
        await wait("turn") { !curl.isActive }
        let page = try pageView(4, controller)
        heldBack.withLock { $0 = [] }
        await wait("failure", upTo: .seconds(60)) { page.isShowingFailure }
        XCTAssertNil(controller.curlPicture(ofPage: 4))
        session.goTo(page: 3, animated: false)
        XCTAssertFalse(try turnsWithPicture())
        await wait("turn") { !curl.isActive }
        assertAtRest(session, controller, on: 4)
    }

    /// The first frame of a turn right after a new layout has the pages as
    /// they lie in it, also when the whole book was laid out anew.
    func testNewLayoutIsOnTheFirstFrame() async throws {
        let made = await Task.detached { CurlPipelines.shared }.value
        let host = StubHost()
        let curl = PageCurl(renderer: CurlRenderer(pipelines: try XCTUnwrap(made)), host: host)
        curl.setting.size = Self.portrait
        curl.open(count: 5, at: 1, shared: [])
        func texture() throws -> (any MTLTexture)? {
            XCTAssertTrue(curl.turn(to: 2, at: nil))
            defer {
                _ = curl.land()
                curl.rest(at: 1)
            }
            if case .picture(let texture) = try XCTUnwrap(curl.scene()?.pages.first).print {
                return texture
            }
            return nil
        }
        let first = try XCTUnwrap(try texture())
        XCTAssertTrue(try texture() === first, "nothing has changed")
        host.place = CGRect(x: -0.1, y: 0, width: 1.2, height: 1)
        curl.layoutChanged()
        let second = try XCTUnwrap(try texture())
        XCTAssertFalse(second === first)
        host.place = nil
        curl.open(count: 5, at: 1, shared: [])
        XCTAssertFalse(try XCTUnwrap(try texture()) === second)
        host.hasPictures = false
        curl.layoutChanged()
        XCTAssertNotNil(try texture(), "the caches have let go of it")
        curl.open(count: 5, at: 1, shared: [])
        XCTAssertNil(try texture(), "it may be another page now")
    }

    /// Nothing runs and nothing is on screen once the pages are down.
    func testNothingRunsAtRest() async throws {
        let (session, _, curl) = try await openReader()
        session.turn(.next)
        await wait("turn") { !curl.isActive }
        let ticks = curl.framesDrawn, landings = session.landings
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(curl.framesDrawn, ticks)
        XCTAssertEqual(session.landings, landings, "a display link still runs")
        XCTAssertTrue(curl.view.isHidden)
    }
}

/// A pan whose finger has moved as the test says.
private final class SwipedPan: UIPanGestureRecognizer {
    var moved = CGPoint.zero

    init() { super.init(target: nil, action: nil) }

    override func translation(in view: UIView?) -> CGPoint { moved }
}

/// A book of single pages that all have the same picture.
@MainActor
private final class StubHost: PageCurlHost {
    var place: CGRect?
    var hasPictures = true
    private let image = UIGraphicsImageRenderer(size: CGSize(width: 39, height: 84)).image { _ in }

    func curlSpread(_ s: Int) -> LeafLayout.Spread? {
        .init(pages: [s], frames: [CGRect(x: 0, y: 0, width: 390, height: 840)])
    }
    func curlPicture(ofPage page: Int) -> CurlPicture? {
        hasPictures ? CurlPicture(image: image, place: place) : nil
    }
    func curlLifts(from spread: Int, forward: Bool) -> Bool { true }
    func curlWillFollowFinger() {}
    func curlFollowedFinger() {}
    func curlReleased(pastEnd: Bool) {}
    func curlTurned(to spread: Int) {}
    func curlRested(on spread: Int) {}
}
