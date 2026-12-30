import BookqCore
import SwiftUI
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
    private var window: UIWindow?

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
        for (session, controller) in opened {
            controller.teardown()
            session.close()
        }
        opened = []
        window?.isHidden = true
        window = nil
        defaults.removePersistentDomain(forName: suiteName)
        UserDefaults.standard.removeObject(forKey: "bookq_progress_v1:\(Self.scope)")
        UserDefaults.standard.removeObject(forKey: ReadingProgressStore.storageKey(scope: Self.scope))
        try? FileManager.default.removeItem(at: root)
        StubURLProtocol.reset()
    }

    // MARK: - Helpers

    /// A 9-page single-chapter book in an engine laid out at `size`,
    /// opened on `page`.
    private func openReader(page: Int, size: CGSize,
                            order: @escaping @MainActor (String) -> ReadingOrder? = { _ in nil },
                            now: @escaping @MainActor () -> ContinuousClock.Instant = { .now })
        async throws -> (ReaderSession, ReaderPagerController) {
        let tree = [TreeNode(name: "Book", type: "folder", children: (0..<9).map {
            TreeNode(name: String(format: "p%02d.jpg", $0), type: "image")
        })]
        let session = ReaderSession(
            path: "Book",
            deps: .init(api: StubURLProtocol.api(), tree: tree, progress: progress,
                        offline: offline, originalImages: false, external: nil,
                        pipeline: pipeline, readingOrder: order, now: now),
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

    /// One page of nine is gone from the server. The book stays open, says
    /// which page it is, and reads on past it.
    func testAnUnreadablePageKeepsTheBookOpen() async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let size = CGSize(width: 60, height: 80)
        let png = UIGraphicsImageRenderer(size: size, format: format).pngData { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
        pipeline.configure(ImagePipeline.Configuration(scope: Self.scope, fetch: { url, _ in
            if url.lastPathComponent == "p01.jpg" { throw APIError.status(404) }
            return .data(png, etag: nil)
        }))
        let (session, controller) = try await openReader(page: 1, size: Self.portrait)
        let words = "2 ページ目 このページは開けません"
        func value() -> String { controller.pagerScrollView.accessibilityValue ?? "" }

        await waitUntil { value().contains(words) }
        XCTAssertEqual(session.loadState, .ready)
        XCTAssertEqual(session.counterText, "2 / 9")

        session.turn(.next)
        XCTAssertEqual(session.loadState, .ready)
        XCTAssertEqual(session.counterText, "3 / 9")
        XCTAssertEqual(session.sliderValue, 2)
        await waitUntil { !value().contains(words) }
        session.flush()
        XCTAssertEqual(progress.entries["Book"]?.page, 2)

        // Back on it, without a new load: the words are there at once.
        session.goTo(page: 1, animated: false)
        XCTAssertTrue(value().contains(words), value())
    }

    /// Nine pages, and the end face after the ninth.
    func testVoiceOverIncrementReachesTheEndFace() async throws {
        let (session, controller) = try await openReader(page: 8, size: Self.portrait)
        XCTAssertEqual(session.counterText, "9 / 9")
        controller.pagerScrollView.accessibilityIncrement()
        XCTAssertTrue(session.endReached)
        XCTAssertEqual(session.counterText, "9 / 9")
        controller.pagerScrollView.accessibilityDecrement()
        XCTAssertFalse(session.endReached)
        XCTAssertEqual(session.counterText, "9 / 9")
    }

    private func view(_ identifier: String, in root: UIView) -> UIView? {
        if root.accessibilityIdentifier == identifier { return root }
        return root.subviews.lazy.compactMap { self.view(identifier, in: $0) }.first
    }

    /// VoiceOver turns on the end face the way it does on the pages.
    func testVoiceOverScrollTurnsOnTheEndFace() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first)
        for direction in [ReadingDirection.rightToLeft, .leftToRight] {
            prefs.direction = direction
            // Three fingers to the left show what lies there: the next page
            // of a manga, the previous one of any other book.
            let isManga = direction == .rightToLeft
            let moves: [(String, turnsOn: Bool, (UIView) -> Bool)] = [
                ("left", isManga, { $0.accessibilityScroll(.left) }),
                ("right", !isManga, { $0.accessibilityScroll(.right) }),
                ("increment", true, { $0.accessibilityIncrement(); return true }),
                ("decrement", false, { $0.accessibilityDecrement(); return true }),
            ]
            for (move, turnsOn, make) in moves {
                let what = "\(direction), \(move)"
                var time = ContinuousClock.now
                let (session, controller) = try await openReader(page: 4, size: Self.portrait,
                                                                 now: { time })
                XCTAssertTrue(make(controller.pagerScrollView), what)
                XCTAssertEqual(session.currentIdx, turnsOn ? 5 : 3, what)

                session.goTo(page: 8, animated: false)
                session.turn(.next)
                XCTAssertTrue(session.endReached, what)
                time += .seconds(1)
                let window = UIWindow(windowScene: scene)
                window.rootViewController = UIHostingController(rootView: ReaderEndLayer(session: session))
                window.isHidden = false
                defer { window.isHidden = true }
                await waitUntil { self.view("readerEndFace", in: window) != nil }
                let face = try XCTUnwrap(view("readerEndFace", in: window), what)
                XCTAssertTrue(face.isAccessibilityElement, what)
                XCTAssertEqual(face.accessibilityLabel, "Bookを読み終えました。もう一度めくると棚に戻ります", what)
                XCTAssertEqual(face.frame.size, window.bounds.size, what)
                XCTAssertTrue(make(face), what)
                XCTAssertEqual(session.wantsToClose, turnsOn, what)
                XCTAssertEqual(session.endReached, turnsOn, what)
            }
        }
    }

    /// What lies under the end face.
    private struct Floor: UIViewRepresentable {
        func makeUIView(context: Context) -> UIView {
            let view = UIView()
            view.accessibilityIdentifier = "floor"
            return view
        }
        func updateUIView(_ view: UIView, context: Context) {}
    }

    /// While the end face slides in a finger is where it touches the screen,
    /// not where the face has got to by then. Sliding out, the face is in
    /// nobody's way.
    func testTapsLandInTheirZonesWhileTheEndFaceSlides() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first)
        for direction in [ReadingDirection.rightToLeft, .leftToRight] {
            prefs.direction = direction
            prefs.pageTurnAnimation = true
            let (session, _) = try await openReader(page: 8, size: Self.portrait)
            let window = UIWindow(windowScene: scene)
            window.rootViewController = UIHostingController(rootView: ZStack {
                Floor().ignoresSafeArea()
                ReaderEndLayer(session: session)
            })
            window.isHidden = false
            defer { window.isHidden = true }
            window.layoutIfNeeded()
            session.turn(.next)
            await waitUntil { self.view("readerEndFace", in: window) != nil }
            let face = try XCTUnwrap(view("readerEndFace", in: window))
            let floor = try XCTUnwrap(view("floor", in: window))
            session.turn(.previous)
            await waitUntil { self.view("readerEndFace", in: window) == nil }
            for intent in [TapIntent.next, .previous] {
                session.turn(intent)
                XCTAssertEqual(session.endReached, intent == .next)
                // From that very moment on. By number, for a busy machine
                // takes its time from one look to the next.
                for look in 1...15 {
                    for x in [0.05, 0.5, 0.95] {
                        let point = CGPoint(x: window.bounds.width * x, y: 400)
                        let what = "\(direction), \(intent), \(x), look \(look)"
                        XCTAssertTrue(window.hitTest(point, with: nil) === (intent == .next ? face : floor), what)
                        XCTAssertEqual(face.convert(point, from: window).x, point.x, accuracy: 0.5, what)
                    }
                    try await Task.sleep(for: .milliseconds(20))
                }
            }
        }
    }

    /// What the library holds while a book is open.
    private var volumes: [String] = []

    /// The last page of nine; `volumes` tells what follows by then.
    private func openLastPage() async throws -> (ReaderSession, ReaderPagerController) {
        volumes = ["Book"]
        return try await openReader(page: 8, size: Self.portrait) { [unowned self] _ in
            ReadingOrder(for: "S/Book", in: [TreeNode(name: "S", type: "folder", children: volumes.map {
                TreeNode(name: $0, type: "folder", children: (0..<($0 == "Book" ? 9 : 2)).map {
                    TreeNode(name: "p\($0).jpg", type: "image")
                })
            })])
        }
    }

    /// The first turns bring in spreads for which there were no views yet.
    /// Making one takes a good part of a frame, in the middle of a slide.
    func testNoViewIsMadeDuringATurn() async throws {
        for size in [Self.portrait, Self.landscape] {
            let (session, controller) = try await openReader(page: 0, size: size)
            try expectNoViewIsMade(session, controller, "\(size)")
        }
    }

    /// A page that stands alone and a book turned to its side have pairs
    /// shown by views that had one page before.
    func testNoViewIsMadeForAPairAfterASinglePage() async throws {
        let (turned, turnedController) = try await openReader(page: 0, size: Self.portrait)
        resize(turned, turnedController, through: Self.toLandscape, viewportFirst: true)
        XCTAssertEqual(turned.work?.spreads.first?.count, 2)
        try expectNoViewIsMade(turned, turnedController, "turned to its side")

        // Five wide pages and two pairs. More spreads than there are views:
        // those of the first come back with the last.
        for page in 0..<9 {
            pipeline.recordPixelSize(CGSize(width: page < 5 ? 160 : 60, height: 80),
                                     for: try XCTUnwrap(turned.pageURL(page)),
                                     generation: pipeline.aspectRatioGeneration)
        }
        let (session, controller) = try await openReader(page: 0, size: Self.landscape)
        XCTAssertEqual(session.work?.spreads.map(\.count), [1, 1, 1, 1, 1, 2, 2])
        try expectNoViewIsMade(session, controller, "wide pages first")
    }

    /// Through the book, back, and through it again.
    private func expectNoViewIsMade(_ session: ReaderSession, _ controller: ReaderPagerController,
                                    _ what: String, file: StaticString = #filePath,
                                    line: UInt = #line) throws {
        func views() -> Set<ObjectIdentifier> {
            Set((Array(controller.spreadViews.values) + controller.spreadPool).flatMap { view in
                [ObjectIdentifier(view)] + view.allPageViews.map(ObjectIdentifier.init)
            })
        }
        let made = views()
        let pager = controller.pagerScrollView
        let pitch = pager.bounds.width
        let turns = try XCTUnwrap(session.work?.spreads.count) - 1
        XCTAssertGreaterThan(turns, 3, what, file: file, line: line)
        for direction in [-1, 1, -1] as [CGFloat] {
            for turn in 1...turns {
                // On the way, both ends' neighbours are up at once.
                pager.contentOffset.x += direction * pitch / 2
                pager.contentOffset.x += direction * pitch / 2
                XCTAssertEqual(views().subtracting(made), [], "\(what), turn \(turn)",
                               file: file, line: line)
            }
        }
    }

    /// The strip grows under the last page, which stays where it is until
    /// the turn. (In a right-to-left book every offset moves.)
    func testTheStripGoesOnIntoAVolumeThatCameMeanwhile() async throws {
        for direction in [ReadingDirection.rightToLeft, .leftToRight] {
            prefs.direction = direction
            let (session, controller) = try await openLastPage()
            let pager = controller.pagerScrollView
            let pitch = pager.bounds.width
            XCTAssertEqual(pager.contentSize.width, 9 * pitch, accuracy: 0.5)
            volumes.append("Next")
            session.turn(.next)
            XCTAssertEqual(session.chapterTitle, "Next")
            XCTAssertEqual(session.counterText, "1 / 2")
            XCTAssertEqual(pager.contentSize.width, 11 * pitch, accuracy: 0.5)
            XCTAssertEqual(pager.contentOffset.x, (direction == .rightToLeft ? 1 : 9) * pitch,
                           accuracy: 0.5)
            session.turn(.previous)
            XCTAssertEqual(session.counterText, "9 / 9")
            XCTAssertEqual(pager.contentOffset.x, (direction == .rightToLeft ? 2 : 8) * pitch,
                           accuracy: 0.5)
        }
    }

    /// A swipe leads there, too. The strip grows only once the finger is off
    /// it: UIKit still takes it to the landing it was given, which would be
    /// another page of the longer strip.
    func testASwipeGoesOnIntoAVolumeThatCameMeanwhile() async throws {
        for direction in [ReadingDirection.rightToLeft, .leftToRight] {
            prefs.direction = direction
            let isManga = direction == .rightToLeft
            let (session, controller) = try await openLastPage()
            let pager = controller.pagerScrollView
            let pitch = pager.bounds.width
            let end = pager.contentOffset
            XCTAssertEqual(end.x, isManga ? 0 : 8 * pitch, accuracy: 0.5)
            volumes.append("Next")

            controller.scrollViewWillBeginDragging(pager)
            var landing = end
            try steer(pager.panGestureRecognizer, at: .zero, velocity: .zero,
                      translation: CGPoint(x: (isManga ? 0.4 : -0.4) * pitch, y: 0)) {
                controller.scrollViewWillEndDragging(pager, withVelocity: .zero,
                                                     targetContentOffset: &landing)
            }
            XCTAssertEqual(landing, end, "\(direction)")
            XCTAssertEqual(pager.contentOffset, end, "\(direction)")
            XCTAssertEqual(pager.contentSize.width, 9 * pitch, accuracy: 0.5, "\(direction)")
            XCTAssertEqual(session.counterText, "9 / 9", "\(direction)")
            pager.contentOffset = landing
            controller.scrollViewDidEndDragging(pager, willDecelerate: false)

            await waitUntil { session.chapterTitle == "Next" }
            XCTAssertEqual(session.counterText, "1 / 2", "\(direction)")
            XCTAssertEqual(pager.contentSize.width, 11 * pitch, accuracy: 0.5, "\(direction)")
            XCTAssertEqual(pager.contentOffset.x, (isManga ? 1 : 9) * pitch, accuracy: 0.5,
                           "\(direction)")
        }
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
        await waitUntil { session.pageAR[5] != nil && controller.tellsFailure(ofPage: 4) }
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

    // MARK: - What a finger counts as

    /// The strip moves `slots` pages on under the finger (right to left).
    private func pull(_ controller: ReaderPagerController, by slots: CGFloat) {
        let pager = controller.pagerScrollView
        pager.contentOffset.x -= slots * pager.bounds.width
    }

    /// As how many turns the reader takes `gesture`: an offer goes at the
    /// ninth.
    private func turns(of gesture: () -> Void, in session: ReaderSession) -> Int {
        progress.nowMs = { 1000 }
        let last = progress.entries["Book"]?.ts ?? 1000
        progress.mergeRemote(path: "Book", page: 8, total: 9, ts: last + 1000)
        XCTAssertNotNil(session.elsewhere)
        gesture()
        var more = 0
        while session.elsewhere != nil, more < ReaderOffers.ignoredTurns {
            session.turn(more.isMultiple(of: 2) ? .previous : .next)
            more += 1
        }
        return ReaderOffers.ignoredTurns - more
    }

    /// In the peek strip a slot is narrower than the screen, and one finger
    /// takes it over several.
    func testOneFingerInThePeekStripIsOneTurnAtMost() async throws {
        prefs.landscapeSpread = false
        prefs.landscapePeek = true
        let (session, controller) = try await openReader(page: 4, size: Self.landscape)
        let (pager, zoom) = (controller.pagerScrollView, controller.zoomScrollView)
        XCTAssertLessThan(pager.bounds.width * 2, Self.landscape.width)
        let gestures: [(String, () -> Void, landsOn: Int, turns: Int)] = [
            ("two pages on and back", {
                controller.scrollViewWillBeginDragging(pager)
                self.pull(controller, by: 1)
                self.pull(controller, by: 1)
                XCTAssertEqual(session.currentSpread, 6)
                self.pull(controller, by: -2)
            }, 4, 0),
            ("two pages on", {
                controller.scrollViewWillBeginDragging(pager)
                self.pull(controller, by: 1)
                self.pull(controller, by: 1)
            }, 6, 1),
            ("caught by the next finger and taken back", {
                controller.scrollViewWillBeginDragging(pager)
                self.pull(controller, by: 0.9)
                controller.scrollViewWillBeginDragging(pager)
                self.pull(controller, by: -0.9)
            }, 4, 2),
            ("a zoomed page moved before it is taken back", {
                controller.scrollViewWillBeginDragging(pager)
                self.pull(controller, by: 1)
                zoom.setZoomScale(2, animated: false)
                controller.scrollViewWillBeginDragging(zoom)
                zoom.contentOffset.x += 50
                controller.resetZoom(animated: false)
                self.pull(controller, by: -1)
            }, 4, 0),
            ("caught in a new layout", {
                controller.scrollViewWillBeginDragging(pager)
                self.pull(controller, by: 1)
                self.resize(session, controller, through: [Self.portrait], viewportFirst: true)
                controller.scrollViewWillBeginDragging(pager)
            }, 5, 1),
        ]
        for (name, gesture, landsOn, expected) in gestures {
            session.goTo(page: 4, animated: false)
            let counted = turns(of: {
                gesture()
                controller.scrollViewDidEndDecelerating(pager)
                XCTAssertEqual(session.currentSpread, landsOn, name)
            }, in: session)
            XCTAssertEqual(counted, expected, name)
        }
    }

    /// A finger that catches the slide of a tap takes the session back to
    /// the page still on screen. That is no turn, and going on is the tap's.
    func testAFingerThatCatchesATapsSlideAddsNoTurn() async throws {
        let (session, controller) = try await openReader(page: 4, size: Self.portrait)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: Self.portrait)
        window.rootViewController = controller
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        window.layoutIfNeeded()
        let counted = turns(of: {
            session.turn(.next)
            XCTAssertEqual(session.currentSpread, 5)
            controller.scrollViewWillBeginDragging(controller.pagerScrollView)
            XCTAssertEqual(session.currentSpread, 4, "caught before it had moved")
            pull(controller, by: 1)
            controller.scrollViewDidEndDecelerating(controller.pagerScrollView)
            XCTAssertEqual(session.currentSpread, 5)
        }, in: session)
        XCTAssertEqual(counted, 1)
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

    // MARK: - Turns

    /// `openReader` on the first page, in a window: turns slide.
    private func openInWindow() async throws -> (ReaderSession, ReaderPagerController) {
        let (session, controller) = try await openReader(page: 0, size: Self.portrait)
        controller.isReduceMotionEnabled = { false }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: Self.portrait)
        window.rootViewController = controller
        window.isHidden = false
        window.layoutIfNeeded()
        self.window = window
        return (session, controller)
    }

    private func fingers(on controller: ReaderPagerController) throws -> FingerTapRecognizer {
        try XCTUnwrap(controller.view.gestureRecognizers?
            .compactMap { $0 as? FingerTapRecognizer }.first)
    }

    /// A finger lands `x` pt from the left edge and lifts 0.05 s later,
    /// `slip` pt to the right of that.
    private func tap(_ fingers: FingerTapRecognizer, x: CGFloat = 39, slip: CGFloat = 0,
                     button: UIEvent.ButtonMask = [], meanwhile: () -> Void = {}) {
        let finger = HandTouch(CGPoint(x: x, y: 340))
        fingers.touchesBegan([finger], with: HandEvent([finger], buttons: button))
        meanwhile()
        finger.point.x += slip
        (finger.time, finger.now) = (0.05, .ended)
        fingers.touchesEnded([finger], with: HandEvent([finger]))
    }

    /// One device pixel, in spreads.
    private func pixel(_ controller: ReaderPagerController) -> CGFloat {
        1 / (controller.view.traitCollection.displayScale * controller.pagerScrollView.bounds.width)
    }

    /// A swipe is heard where it is let go: a turn made before the strip
    /// passes the midpoint counts from the swipe's page, not from the one
    /// still in the middle of the screen (that turn was lost).
    func testATurnBeforeTheSwipeLandsCountsFromItsTarget() async throws {
        let (session, controller) = try await openReader(page: 0, size: Self.portrait)
        let pager = controller.pagerScrollView
        let pitch = pager.bounds.width
        // Right to left: the next spread lies at the smaller offset.
        let start = pager.contentOffset.x
        controller.scrollViewWillBeginDragging(pager)
        pager.contentOffset.x = start - pitch * 0.2
        XCTAssertEqual(session.currentSpread, 0, "still under the finger")
        var target = CGPoint(x: start, y: 0)
        controller.scrollViewWillEndDragging(pager, withVelocity: CGPoint(x: -1, y: 0),
                                             targetContentOffset: &target)
        controller.scrollViewDidEndDragging(pager, willDecelerate: true)
        XCTAssertEqual(target.x, start - pitch, accuracy: 0.001)
        XCTAssertEqual(session.currentSpread, 1)

        pager.contentOffset.x = start - pitch * 0.3
        XCTAssertEqual(session.currentSpread, 1, "on its way there")
        session.turn(.next)
        XCTAssertEqual(session.currentSpread, 2)
        XCTAssertEqual(controller.stripPosition, 2, accuracy: 0.001)
    }

    /// A finger that only stops the strip on its way lets it go on to the
    /// spread the session already shows.
    func testAStripCaughtOnItsWayGoesOnToItsTarget() async throws {
        let (session, controller) = try await openReader(page: 0, size: Self.portrait)
        let pager = controller.pagerScrollView
        let pitch = pager.bounds.width
        let start = pager.contentOffset.x
        controller.scrollViewWillBeginDragging(pager)
        pager.contentOffset.x = start - pitch * 0.2
        var target = CGPoint(x: start, y: 0)
        controller.scrollViewWillEndDragging(pager, withVelocity: CGPoint(x: -1, y: 0),
                                             targetContentOffset: &target)
        pager.contentOffset.x = start - pitch * 0.3

        controller.scrollViewWillBeginDragging(pager)
        XCTAssertEqual(session.currentSpread, 1)
        target = CGPoint(x: start, y: 0)
        controller.scrollViewWillEndDragging(pager, withVelocity: .zero, targetContentOffset: &target)
        XCTAssertEqual(target.x, start - pitch, accuracy: 0.001)
        XCTAssertEqual(session.currentSpread, 1)
    }

    /// The app goes away under a swipe. While the finger holds the strip it
    /// can go either way; let go, it is as good as landed.
    func testASwipeIsSavedWhereItLandsOnceTheFingerIsOff() async throws {
        let (session, controller) = try await openReader(page: 4, size: Self.portrait)
        let pager = controller.pagerScrollView
        try pretend(pager, dragging: true) {
            controller.scrollViewWillBeginDragging(pager)
            pager.contentOffset.x -= 0.6 * pager.bounds.width
            XCTAssertEqual(session.currentIdx, 5)
            session.flush()
            XCTAssertEqual(progress.entries["Book"]?.page, 4, "held")
        }
        // UIKit still speaks of a drag then.
        try pretend(pager, dragging: true, decelerating: true) {
            session.flush()
            XCTAssertEqual(progress.entries["Book"]?.page, 5, "sliding")
        }
    }

    /// The drag that UIKit reports as a tapping finger lifts has no finger
    /// behind it: the volume the tap led to is not under one.
    func testATapOnASlidingStripLeadsIntoTheNextVolumeForGood() async throws {
        let (session, controller) = try await openLastPage()
        volumes.append("Next")
        let fingers = try fingers(on: controller)
        tap(fingers)
        XCTAssertEqual(session.chapterTitle, "Next")
        XCTAssertTrue(fingers.isReleasing)
        controller.scrollViewWillBeginDragging(controller.pagerScrollView)
        session.flush()
        XCTAssertEqual(progress.entries["S/Next"]?.page, 0)
    }

    /// Two thumbs in turn, each down until after the other has landed: a page
    /// turns every time one lifts, though a finger is on the glass all along.
    /// By hand, because XCUITest cannot send this (`Fingers`).
    func testDrummingThumbsTurnAPageAtEveryLift() async throws {
        let (session, controller) = try await openReader(page: 0, size: Self.portrait)
        let taps = try fingers(on: controller)
        let upper = CGPoint(x: 39, y: 340), lower = CGPoint(x: 39, y: 500)
        let thumbs = [upper, lower, upper, lower, upper].map(HandTouch.init)
        // Down every 0.12 s for 0.16 s, so the next one lands 0.04 s before
        // each lift.
        var changes = [(thumb: 0, phase: UITouch.Phase.began, time: 0.0)]
        for next in 1..<5 {
            changes.append((next, .began, Double(next) * 0.12))
            changes.append((next - 1, .ended, Double(next) * 0.12 + 0.04))
        }
        changes.append((4, .ended, 0.64))

        var down: Set<UITouch> = []
        var lifted = 0
        for change in changes {
            let thumb = thumbs[change.thumb]
            thumb.now = change.phase
            thumb.time = change.time
            down.insert(thumb)
            let event = HandEvent(down)
            if change.phase == .began {
                taps.touchesBegan([thumb], with: event)
            } else {
                taps.touchesEnded([thumb], with: event)
                down.remove(thumb)
                lifted += 1
            }
            XCTAssertEqual(session.currentSpread, lifted, "at \(change.time) s")
            // Sooner, and the thumb still down would go unheard.
            XCTAssertEqual(taps.isReleasing, down.isEmpty, "at \(change.time) s")
        }
        XCTAssertEqual(lifted, 5)
    }

    /// 15 pt is no more than a tap may slip, and a flick pages before the
    /// strip has moved: only its speed tells. It turns one page, its own way
    /// — a tap there goes the other. A tap beside it still counts.
    func testAShortFlickIsNoTap() async throws {
        let (session, controller) = try await openReader(page: 4, size: Self.portrait)
        let fingers = try fingers(on: controller)
        let pager = controller.pagerScrollView
        try steer(pager.panGestureRecognizer, at: CGPoint(x: 335, y: 340),
                  velocity: CGPoint(x: 600, y: 0)) {
            tap(fingers, x: 320, slip: 15)
            XCTAssertEqual(session.currentSpread, 4)
            controller.scrollViewWillBeginDragging(pager)
            var target = pager.contentOffset
            controller.scrollViewWillEndDragging(pager, withVelocity: CGPoint(x: -0.6, y: 0),
                                                 targetContentOffset: &target)
            XCTAssertEqual(session.currentSpread, 5)

            tap(fingers, x: 39, slip: 15)
            XCTAssertEqual(session.currentSpread, 6)
        }
    }

    /// A right click (or a two-finger click on a trackpad) is no tap.
    func testASecondaryClickIsNoTap() async throws {
        let (session, controller) = try await openReader(page: 0, size: Self.portrait)
        let fingers = try fingers(on: controller)
        let chrome = session.chromeVisible
        tap(fingers, button: .secondary)
        tap(fingers, x: 195, button: .secondary)
        XCTAssertEqual(session.currentSpread, 0)
        XCTAssertEqual(session.chromeVisible, chrome)

        tap(fingers, x: 195, button: .primary)
        XCTAssertNotEqual(session.chromeVisible, chrome)
        tap(fingers, button: .primary)
        XCTAssertEqual(session.currentSpread, 1)
    }

    /// A tap that catches the slide of the one before turns on from where
    /// that was going, not from the page it was still passing.
    func testATapThatCatchesASlideCountsFromItsTarget() async throws {
        let (session, controller) = try await openInWindow()
        let fingers = try fingers(on: controller)
        session.turn(.next)
        XCTAssertLessThan(controller.stripPosition, 0.5)
        tap(fingers) {
            controller.scrollViewWillBeginDragging(controller.pagerScrollView)
        }
        XCTAssertEqual(session.currentSpread, 2)
        await waitUntil { abs(controller.stripPosition - 2) < 0.001 }
    }

    /// A finger halts a swipe's strip short of the midpoint. UIKit reports
    /// nothing when it lands, and as it lifts a drag that began and ended
    /// there (iOS 27; the strip has been `isDecelerating` all along). Let go,
    /// the strip goes on: one turn. A tap turns once more.
    func testASwipeCaughtShortOfTheMidpointKeepsItsLanding() async throws {
        let (session, controller) = try await openReader(page: 4, size: Self.portrait)
        let fingers = try fingers(on: controller)
        let pager = controller.pagerScrollView
        func release(_ velocity: CGFloat) -> CGFloat {
            var target = pager.contentOffset
            controller.scrollViewWillEndDragging(pager, withVelocity: CGPoint(x: velocity, y: 0),
                                                 targetContentOffset: &target)
            controller.scrollViewDidEndDragging(pager, willDecelerate: target != pager.contentOffset)
            return target.x
        }
        for (taps, landsOn) in [(false, 5), (true, 6)] {
            session.goTo(page: 4, animated: false)
            let counted = turns(of: {
                controller.scrollViewWillBeginDragging(pager)
                pull(controller, by: 0.2)
                _ = release(-1)
                pull(controller, by: 0.1)
                XCTAssertEqual(controller.stripPosition, 4.3, accuracy: 0.001)
                if taps { tap(fingers) }
                controller.scrollViewWillBeginDragging(pager)
                pager.contentOffset.x = release(0)
                controller.scrollViewDidEndDecelerating(pager)
                XCTAssertEqual(session.currentSpread, landsOn)
                XCTAssertEqual(controller.stripPosition, CGFloat(landsOn), accuracy: 0.001)
            }, in: session)
            XCTAssertEqual(counted, landsOn - 4)
        }
    }

    /// Five turns 0.12 s apart, each made while the one before still slides:
    /// the strip never runs past the last one's spread and stops on it.
    func testABurstLandsOnItsTargetWithoutCrossingIt() async throws {
        let (session, controller) = try await openInWindow()
        let pixel = pixel(controller)
        for (intent, target) in [(TapIntent.next, 5), (.previous, 0)] {
            let watch = StripWatch(controller)
            for turn in 0..<5 {
                if turn > 0 { try await Task.sleep(for: .milliseconds(120)) }
                session.turn(intent)
            }
            XCTAssertEqual(session.currentSpread, target)
            await waitUntil { watch.hasRested(on: target) }
            watch.stop()
            XCTAssertTrue(watch.positions.allSatisfy { $0 >= -pixel && $0 <= 5 + pixel },
                          "\(intent): \(watch.positions)")
            XCTAssertTrue(watch.positions.contains { $0 > 0.1 && $0 < 4.9 }, "\(intent): it slid")
            XCTAssertEqual(try XCTUnwrap(watch.positions.last), CGFloat(target), accuracy: pixel)
        }
    }

    /// A jump more than two spreads away does not stream the pages between
    /// past the reader; a nearer one slides all the way.
    func testAFarJumpSlidesOnlyTheLastSpread() async throws {
        let (session, controller) = try await openInWindow()
        let pixel = pixel(controller)
        session.goTo(page: 6, animated: true)
        var watch = StripWatch(controller)
        await waitUntil { watch.hasRested(on: 6) }
        watch.stop()
        XCTAssertTrue(watch.positions.allSatisfy { $0 >= 5 - pixel && $0 <= 6 + pixel },
                      "\(watch.positions)")
        XCTAssertTrue(watch.positions.contains { $0 < 5.9 }, "it slid: \(watch.positions)")
        XCTAssertEqual(try XCTUnwrap(watch.positions.last), 6, accuracy: pixel)

        session.goTo(page: 0, animated: false)
        XCTAssertEqual(controller.stripPosition, 0, accuracy: pixel)
        session.goTo(page: 2, animated: true)
        watch = StripWatch(controller)
        await waitUntil { watch.hasRested(on: 2) }
        watch.stop()
        XCTAssertTrue(watch.positions.contains { $0 > 0 && $0 < 1 }, "\(watch.positions)")
        XCTAssertEqual(try XCTUnwrap(watch.positions.last), 2, accuracy: pixel)
    }

    func testReduceMotionTurnsAtOnce() async throws {
        let (session, controller) = try await openInWindow()
        controller.isReduceMotionEnabled = { true }
        session.turn(.next)
        XCTAssertEqual(controller.stripPosition, 1, accuracy: pixel(controller))

        controller.isReduceMotionEnabled = { false }
        session.turn(.next)
        XCTAssertEqual(session.currentSpread, 2)
        XCTAssertLessThan(controller.stripPosition, 1.9, "it slides there")
        await waitUntil { abs(controller.stripPosition - 2) < 0.001 }
    }

    func testVoiceOverAdjustsOneSpreadAtATime() async throws {
        let (session, controller) = try await openInWindow()
        XCTAssertEqual(session.counterText, "1 / 9")
        controller.pagerScrollView.accessibilityIncrement()
        controller.pagerScrollView.accessibilityIncrement()
        XCTAssertEqual(session.counterText, "3 / 9")
        controller.pagerScrollView.accessibilityDecrement()
        XCTAssertEqual(session.counterText, "2 / 9")
    }
}

/// Where the strip is on every frame, from the next one on.
@MainActor
private final class StripWatch: NSObject {
    private(set) var positions: [CGFloat] = []
    private let controller: ReaderPagerController
    private var link: CADisplayLink?

    init(_ controller: ReaderPagerController) {
        self.controller = controller
        super.init()
        let link = CADisplayLink(target: self, selector: #selector(frame))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    /// On `spread` for ten frames on end: it does not move on.
    func hasRested(on spread: Int) -> Bool {
        positions.count >= 10
            && positions.suffix(10).allSatisfy { abs($0 - CGFloat(spread)) < 0.0001 }
    }

    /// The link holds this object until then.
    func stop() {
        link?.invalidate()
        link = nil
    }

    @objc private func frame() {
        positions.append(controller.stripPosition)
    }
}
