import BookqCore
import os
import SwiftUI
import UIKit
import XCTest
@testable import Bookq

/// The colour of the paper: which pictures get it, that every pixel is the
/// one the tables say, and that a page changes over without going blank.
@MainActor
final class ReaderPaperTests: XCTestCase {
    nonisolated private static let scope = "reader-paper.test|anon"
    private static let night = Tone(level: 7)

    private var suiteName = ""
    private var prefs: ReaderPreferences!
    private var progress: ReadingProgressStore!
    private var offline: OfflineStore!
    private var root: URL!
    private var brightness = 1.0
    private var opened: [(ReaderSession, ReaderPagerController)] = []
    private var windows: [UIWindow] = []

    override func setUp() async throws {
        StubURLProtocol.reset()
        suiteName = "ReaderPaperTests-\(UUID().uuidString)"
        prefs = ReaderPreferences(defaults: try XCTUnwrap(UserDefaults(suiteName: suiteName)))
        UserDefaults.standard.removeObject(forKey: ReadingProgressStore.storageKey(scope: Self.scope))
        progress = ReadingProgressStore(scopeProvider: { Self.scope })
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent(suiteName, isDirectory: true)
        offline = OfflineStore(apiProvider: { nil }, root: root.appendingPathComponent("offline"))
    }

    override func tearDown() async throws {
        for (session, controller) in opened {
            controller.teardown()
            session.close()
        }
        opened = []
        for window in windows { window.isHidden = true }
        windows = []
        ImagePipeline.shared.reset()
        UserDefaults().removePersistentDomain(forName: suiteName)
        UserDefaults.standard.removeObject(forKey: ReadingProgressStore.storageKey(scope: Self.scope))
        UserDefaults.standard.removeObject(forKey: "serverURL")
        try? FileManager.default.removeItem(at: root)
        StubURLProtocol.reset()
    }

    // MARK: - Helpers

    /// Upright stripes of equal width, one per colour.
    nonisolated private static func png(_ colours: [UIColor], width: Int = 900, height: Int = 1200,
                                        opaque: Bool = true) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = opaque
        format.preferredRange = .standard
        let size = CGSize(width: width, height: height)
        let stripe = size.width / CGFloat(colours.count)
        return UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            for (i, colour) in colours.enumerated() {
                colour.setFill()
                context.cgContext.setBlendMode(.copy)
                context.fill(CGRect(x: CGFloat(i) * stripe, y: 0, width: stripe, height: size.height))
            }
        }
    }

    /// Red, green, blue and alpha at `x` (0…1) of the picture's middle row,
    /// as they lie in memory: darkened by the alpha.
    private func pixel(_ image: UIImage?, at x: CGFloat = 0.5) throws -> [Int] {
        let picture = try XCTUnwrap(image?.cgImage)
        var bytes = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(
            data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.interpolationQuality = .none
        context.setBlendMode(.copy)
        context.draw(picture, in: CGRect(x: -(CGFloat(picture.width) * x).rounded(.down),
                                         y: -CGFloat(picture.height / 2),
                                         width: CGFloat(picture.width), height: CGFloat(picture.height)))
        return bytes.map(Int.init)
    }

    private func assert(_ colour: [Int], is expected: [Int], _ message: String = "",
                        file: StaticString = #filePath, line: UInt = #line) {
        for (value, wanted) in zip(colour, expected) where abs(value - wanted) > 1 {
            XCTFail("\(colour) is not \(expected) \(message)", file: file, line: line)
            return
        }
    }

    private func pipeline(_ fetch: @escaping @Sendable (URL, String?) async throws -> ImageFetchResult)
        -> ImagePipeline {
        let pipeline = ImagePipeline(diskRoot: root.appendingPathComponent("images"),
                                     memoryLimitBytes: 256 * 1024 * 1024, aspectRatioFile: nil)
        pipeline.configure(ImagePipeline.Configuration(scope: Self.scope, fetch: fetch))
        return pipeline
    }

    /// A single-chapter book.
    private func makeSession(_ path: String = "Book", pages: Int, pipeline: ImagePipeline,
                             external: ExternalDisplayStore? = nil) -> ReaderSession {
        let tree = [TreeNode(name: path, type: "folder", children: (0..<pages).map {
            TreeNode(name: String(format: "p%02d.jpg", $0), type: "image")
        })]
        return ReaderSession(
            path: path,
            deps: .init(api: StubURLProtocol.api(), tree: tree, progress: progress,
                        offline: offline, originalImages: false, external: external,
                        pipeline: pipeline, brightness: { [unowned self] in brightness }),
            prefs: prefs)
    }

    /// One laid out in portrait, on page 1.
    private func openReader(pages: Int, pipeline: ImagePipeline,
                            external: ExternalDisplayStore? = nil) async throws
        -> (ReaderSession, ReaderPagerController) {
        let size = CGSize(width: 390, height: 844)
        let session = makeSession(pages: pages, pipeline: pipeline, external: external)
        let controller = ReaderPagerController(session: session, onClose: {})
        opened.append((session, controller))
        controller.loadViewIfNeeded()
        session.activate()
        await session.load(viewport: size)
        XCTAssertEqual(session.loadState, .ready)
        controller.view.frame = CGRect(origin: .zero, size: size)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        return (session, controller)
    }

    private func pageView(showing idx: Int, session: ReaderSession,
                          in controller: ReaderPagerController) throws -> PageImageView {
        let url = try XCTUnwrap(session.pageURL(idx))
        return try XCTUnwrap(controller.pagerScrollView.subviews
            .compactMap { $0 as? SpreadView }
            .flatMap { $0.subviews.compactMap { $0 as? PageImageView } }
            .first { $0.request?.url == url })
    }

    @discardableResult
    private func show(_ view: some View,
                      in size: CGSize = CGSize(width: 390, height: 844)) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = UIHostingController(rootView: view)
        window.isHidden = false
        window.layoutIfNeeded()
        windows.append(window)
        return window
    }

    /// The levels at which `ImagePipeline.shared` holds a bitmap of `url`.
    private func levels(_ url: URL) -> Set<Int> {
        Set(Tone.levels.filter {
            ImagePipeline.shared.cachedAnySize(for: url, on: Tone(level: $0)) != nil
        })
    }

    private func stripView(in view: UIView) -> LongStripView? {
        view as? LongStripView ?? view.subviews.lazy.compactMap { self.stripView(in: $0) }.first
    }

    /// All that shows a picture of `url`, or a piece of one.
    private func pageViews(of url: URL, in view: UIView) -> [PageImageView] {
        if let page = view as? PageImageView { return page.request?.url == url ? [page] : [] }
        return view.subviews.flatMap { pageViews(of: url, in: $0) }
    }

    // MARK: - Pixels

    func testPagesAreDrawnInThePaperColour() async throws {
        let png = Self.png([.white, .black])
        let pipeline = pipeline { _, _ in .data(png, etag: nil) }
        let url = try XCTUnwrap(URL(string: "http://unit.test/image/Book/p00.png"))
        let box = ImageRequest.Target.fit(width: 384, height: 512)

        let dark = try await pipeline.image(ImageRequest(url: url, target: box, tone: Self.night))
        assert(try pixel(dark.image, at: 0.25), is: [130, 113, 89, 255])
        assert(try pixel(dark.image, at: 0.75), is: [9, 7, 5, 255])
        let plain = try await pipeline.image(ImageRequest(url: url, target: box))
        XCTAssertEqual(try pixel(plain.image, at: 0.25), [255, 255, 255, 255])
        XCTAssertEqual(try pixel(plain.image, at: 0.75), [0, 0, 0, 255])
        XCTAssertEqual(dark.pixelSize, plain.pixelSize)
    }

    /// What was see-through stays so, and what is half there is paper too.
    func testTransparentPicturesStayTransparent() async throws {
        let png = Self.png([.white, .clear, UIColor(white: 1, alpha: 0.5)], opaque: false)
        let pipeline = pipeline { _, _ in .data(png, etag: nil) }
        let url = try XCTUnwrap(URL(string: "http://unit.test/image/Book/p00.png"))
        let image = try await pipeline.image(ImageRequest(
            url: url, target: .fit(width: 384, height: 512), tone: Self.night)).image
        assert(try pixel(image, at: 1 / 6), is: [130, 113, 89, 255])
        assert(try pixel(image, at: 3 / 6), is: [0, 0, 0, 0])
        assert(try pixel(image, at: 5 / 6), is: [65, 57, 45, 128])
    }

    // MARK: - Which pictures

    func testOnlyTheReadersOwnPicturesAreTinted() async throws {
        let png = Self.png([.white]), long = Self.png([.white], width: 400, height: 6000)
        let fetched = OSAllocatedUnfairLock(initialState: [URL]())
        /// The scope is new every time: nothing comes from an earlier run.
        func serve() {
            ImagePipeline.shared.configure(ImagePipeline.Configuration(
                scope: "\(Self.scope)|\(UUID().uuidString)",
                fetch: { url, _ in
                    fetched.withLock { $0.append(url) }
                    return .data(url.path == "/view/Book/p02.jpg" ? long : png, etag: nil)
                }))
        }
        /// Every picture fetched since `count`: pages, or thumbnails.
        func pages(since count: Int = 0) -> [URL] {
            fetched.withLock { Array($0.dropFirst(count)) }.filter { !$0.path.hasPrefix("/thumb/") }
        }
        func thumbs(since count: Int = 0) -> [URL] {
            fetched.withLock { Array($0.dropFirst(count)) }.filter { $0.path.hasPrefix("/thumb/") }
        }
        func arrived(_ urls: [URL], atLeast count: Int) -> Bool {
            urls.count >= count && urls.allSatisfy { !levels($0).isEmpty }
        }

        // What the server made small to stand in for a page. The store keeps
        // it white; the reader prints it.
        let whitePage = Self.png([.white], width: 240, height: 348)
        let server = PreviewServer([.init("Book", pages: 9)])
        server.start()
        server.answerPreviews { _, _ in
            .init(status: 200, body: TestPicture.pack(Array(repeating: whitePage, count: 9)))
        }
        let app = PreviewHarness(server, device: root.appendingPathComponent("previews"))
        app.prefs.paper = .night
        let (reader, _) = try await app.openReader("Book")
        let decoded = await eventually { reader.previewImage(ofPage: 1) != nil }
        XCTAssertTrue(decoded)
        assert(try pixel(reader.previewImage(ofPage: 1)), is: [130, 113, 89, 255], "preview")
        assert(try pixel(app.previews.image(ofLeaf: "Book", name: "p01.jpg")),
               is: [255, 255, 255, 255], "as the server sent it")
        app.end()
        StubURLProtocol.reset()

        // The reader: the page, the ones fetched ahead, the bubble, the list.
        serve()
        prefs.paper = .night
        let external = ExternalDisplayStore()
        let (session, controller) = try await openReader(pages: 9, pipeline: .shared,
                                                         external: external)
        XCTAssertEqual(session.pageRequest(0)?.tone, Self.night)
        let read = await eventually { arrived(pages(), atLeast: 4) }
        XCTAssertTrue(read, "\(pages())")
        for url in pages() { XCTAssertEqual(levels(url), [7], url.path) }
        assert(try pixel(pageView(showing: 0, session: session, in: controller).displayedImage),
               is: [130, 113, 89])

        try show(ReaderScrubberBubble(session: session, value: 1))
        let bubbled = await eventually { arrived(thumbs(), atLeast: 1) }
        XCTAssertTrue(bubbled)
        let bubble = thumbs()
        for url in bubble { XCTAssertEqual(levels(url), [7], "bubble \(url)") }
        try show(OverviewView(session: session))
        let listed = await eventually { arrived(thumbs(), atLeast: bubble.count + 4) }
        XCTAssertTrue(listed)
        for url in thumbs() { XCTAssertEqual(levels(url), [7], "list \(url)") }

        // The pairs that the page on screen could belong to.
        let wide = makeSession("Wide", pages: 9, pipeline: .shared)
        defer { wide.close() }
        await wide.load(viewport: CGSize(width: 844, height: 390))
        XCTAssertEqual(wide.pairChoices.map(\.pages), [[0, 1], [1, 2], [0], [1]])
        let candidates = try (0...2).map { try XCTUnwrap(wide.thumbnailURL(ofPage: $0, width: 200)) }
        try show(ReaderPairsDrawer(session: wide, low: true))
        let offered = await eventually { arrived(candidates, atLeast: 3) }
        XCTAssertTrue(offered)
        for url in candidates { XCTAssertEqual(levels(url), [7], "candidate \(url)") }

        // Zoomed in, a page asks again for a sharper decode: one that fits
        // into a box, and one to the pixel, as the reader asks for its pages.
        let box = ImageRequest(url: try XCTUnwrap(session.pageURL(8)),
                               target: .fit(width: 128, height: 128), tone: session.tone)
        let own = try XCTUnwrap(session.pageRequest(7))
        guard case .exact = own.target else { return XCTFail("\(own.target)") }
        for request in [box, own] {
            let view = PageImageView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
            view.setRequest(request, pipeline: .shared, priority: .high)
            // Not the page list's picture, which stands in until then: how
            // large that is depends on the screen.
            let shown = await eventually(within: 20) { view.showsOwnImage && !view.isLoading }
            XCTAssertTrue(shown, "\(request.target)")
            let width = try XCTUnwrap(view.displayedImage?.cgImage?.width)
            view.setResolutionFactor(2.5)
            func widthNow() -> Int { view.displayedImage?.cgImage?.width ?? 0 }
            let sharper = await eventually(within: 20) { widthNow() > width }
            XCTAssertTrue(sharper, "\(request.target): \(width) → \(widthNow())")
            XCTAssertTrue(view.showsOwnImage, "\(request.target)")
            assert(try pixel(view.displayedImage), is: [130, 113, 89], "\(request.target), zoomed")
        }

        // The same page on the external display.
        let page = try XCTUnwrap(session.pageURL(0))
        XCTAssertEqual(levels(page), [7])
        try show(ExternalReaderView(p: try XCTUnwrap(external.presentation)))
        let projected = await eventually { levels(page).count == 2 }
        XCTAssertTrue(projected)
        XCTAssertEqual(levels(page), [0, 7])

        // A long page is held in pieces, here and there.
        session.goTo(page: 2, animated: false)
        let isCut = await eventually(within: 20) { controller.currentStripView?.showsPicture == true }
        XCTAssertTrue(isCut)
        let monitor = try show(ExternalReaderView(p: try XCTUnwrap(external.presentation)),
                               in: CGSize(width: 844, height: 390))
        let isProjected = await eventually(within: 20) { self.stripView(in: monitor)?.showsPicture == true }
        XCTAssertTrue(isProjected)
        for (strip, level, colour) in [(controller.currentStripView, 7, [130, 113, 89]),
                                       (stripView(in: monitor), 0, [255, 255, 255])] {
            let strip = try XCTUnwrap(strip)
            XCTAssertEqual(strip.content?.tone.level, level)
            for piece in strip.pieces.values where piece.showsOwnImage {
                XCTAssertEqual(piece.request?.tone.level, level)
                assert(try pixel(piece.displayedImage), is: colour, "piece on level \(level)")
            }
        }

        // The shelf, with the setting still at night.
        let model = AppModel()
        model.config.serverURLString = "http://127.0.0.1:9"
        model.configureAPI()
        serve()
        StubURLProtocol.handler = { request in
            guard request.url?.path == "/api/v1/tree" else {
                return StubURLProtocol.Response(status: 404, body: Data())
            }
            return StubURLProtocol.json(["kind": "tree", "generation": 1, "nodes": [
                ["name": "作品A", "type": "folder", "thumb": "p1.png",
                 "children": [["name": "p1.png", "type": "image"],
                              ["name": "p2.png", "type": "image"]]],
            ]])
        }
        let library = LibraryStore(api: StubURLProtocol.api(host: "paper-\(UUID().uuidString).test"))
        await library.load()
        let node = try XCTUnwrap(library.node(at: "作品A"))
        var count = fetched.withLock { $0.count }
        try show(FolderTileView(path: "作品A", node: node).environmentObject(model))
        let covered = await eventually { arrived(thumbs(since: count), atLeast: 1) }
        XCTAssertTrue(covered)
        for url in thumbs(since: count) { XCTAssertEqual(levels(url), [0], "cover") }

        serve()
        count = fetched.withLock { $0.count }
        progress.record(path: "作品A", page: 1, total: 2)
        let visibility = VisibilityStore(apiProvider: { nil })
        visibility.showAll = true
        try show(ContinueShelf(library: library)
            .environmentObject(model).environmentObject(progress)
            .environmentObject(visibility).environmentObject(model.online))
        let continued = await eventually { arrived(thumbs(since: count), atLeast: 1) }
        XCTAssertTrue(continued)
        for url in thumbs(since: count) { XCTAssertEqual(levels(url), [0], "card") }

        // The page of a paired reader.
        PairBench.stubHTTP()
        let pair = await PairBench.open()
        defer { pair.tearDown() }
        try await pair.startReading(as: .follower)
        // Not before: signing in sets the pipeline up for its own account.
        serve()
        count = fetched.withLock { $0.count }
        pair.show()
        let paired = await eventually { arrived(pages(since: count), atLeast: 1) }
        XCTAssertTrue(paired)
        for url in pages(since: count) { XCTAssertEqual(levels(url), [0], "paired") }
    }

    /// What the external screen shows of `store`.
    private struct Projection: View {
        @ObservedObject var store: ExternalDisplayStore
        var body: some View {
            if let presentation = store.presentation { ExternalReaderView(p: presentation) }
        }
    }

    /// The projection has no paper, so the reader's own pictures are of no
    /// use to it: the next pages have to be there as they came, too, or
    /// every turn begins with an empty frame and a fade. Of a long page those
    /// are the pieces that its own screen cuts.
    func testTheExternalDisplayTurnsWithoutAnEmptyFrame() async throws {
        let png = Self.png([.white]), tall = Self.png([.white], width: 400, height: 6000)
        let upright = CGSize(width: 390, height: 844), onItsSide = CGSize(width: 844, height: 390)
        for (size, long) in [(upright, []), (onItsSide, []), (onItsSide, [2, 3])] as [(CGSize, [Int])] {
            let names = long.map { String(format: "/view/Book/p%02d.jpg", $0) }
            ImagePipeline.shared.configure(ImagePipeline.Configuration(
                scope: "\(Self.scope)|\(UUID().uuidString)",
                fetch: { url, _ in .data(names.contains(url.path) ? tall : png, etag: nil) }))
            for name in names {
                ImagePipeline.shared.recordPixelSize(
                    CGSize(width: 400, height: 6000),
                    for: StubURLProtocol.api().pageURL(
                        folder: "Book", name: String(name.suffix(7)), original: false),
                    generation: ImagePipeline.shared.aspectRatioGeneration)
            }
            let external = ExternalDisplayStore()
            let (session, _) = try await openReader(pages: 9, pipeline: .shared, external: external)
            XCTAssertEqual(session.tone.level, 1)
            // The second time, the book opens where the first has left it.
            session.goTo(page: 0, animated: false)
            // The display comes while the book is open.
            external.markAccessoryPresented()
            let window = try show(Projection(store: external), in: size)
            external.contentResized(to: size, scale: window.traitCollection.displayScale)
            /// The left and the right half, as they are on the screen now.
            func shown() throws -> [[Int]] {
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                let picture = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                    _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
                }
                return [try pixel(picture, at: 0.3), try pixel(picture, at: 0.7)]
            }
            let white = [[255, 255, 255, 255], [255, 255, 255, 255]]
            let began = await eventually { (try? shown()) == white }
            XCTAssertTrue(began, "\(size): nothing on the display")

            /// All that the display begins `page` with.
            func isThere(_ page: Int) -> Bool {
                guard let url = session.pageURL(page) else { return false }
                guard long.contains(page) else { return levels(url).contains(0) }
                let strip = LongStripView.Content(
                    projecting: page, url: url, aspectRatio: 400.0 / 6000, depth: 0, on: size,
                    scale: external.contentScale)
                return strip.layout.piecesSeen(at: 0).allSatisfy {
                    ImagePipeline.shared.cached(strip.request(forPiece: $0)) != nil
                }
            }
            for page in 1...4 {
                let ready = await eventually(within: 5) { isThere(page) && isThere(page + 1) }
                XCTAssertTrue(ready, "\(size): page \(page) is not there as it came")
                // `turn` would first go down a long page.
                session.goTo(page: page, animated: true)
                let turned = await eventually { external.presentation?.currentIdx == page }
                XCTAssertTrue(turned)
                let end = Date().addingTimeInterval(0.3)
                while Date() < end {
                    let now = try shown()
                    guard now == white else {
                        XCTFail("\(size): page \(page) began with \(now)")
                        break
                    }
                    try await Task.sleep(nanoseconds: 5_000_000)
                }
            }
            session.close()
            window.isHidden = true
        }
    }

    /// The shelf's covers are white whatever the paper. The page a book
    /// opens on begins with its cover all the same, on the reader's paper.
    func testTheShelfsCoverStandsInOnThePaper() async throws {
        let png = Self.png([.white])
        let isOpen = OSAllocatedUnfairLock(initialState: false)
        let pipeline = pipeline { url, _ in
            while !url.path.hasPrefix("/thumb/"), !isOpen.withLock({ $0 }) {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            return .data(png, etag: nil)
        }
        let cover = StubURLProtocol.api().thumbURL(folder: "Book", name: "p00.jpg", w: 400)
        _ = try await pipeline.image(ImageRequest(url: cover, target: .fit(width: 384, height: 384)))

        XCTAssertEqual(prefs.paper, .auto)
        brightness = 0.05
        let (session, controller) = try await openReader(pages: 3, pipeline: pipeline)
        let view = try pageView(showing: 0, session: session, in: controller)
        XCTAssertTrue(view.showsPlaceholder, "the book opened on an empty frame")
        assert(try pixel(view.displayedImage), is: [106, 91, 70])

        isOpen.withLock { $0 = true }
        let arrived = await eventually { view.showsOwnImage }
        XCTAssertTrue(arrived)
        assert(try pixel(view.displayedImage), is: [106, 91, 70])
    }

    // MARK: - Changing over

    /// The cover that stands in goes along when the paper changes before
    /// the page is there: nothing else would, for as long as that takes.
    func testACoverStandingInFollowsThePaper() async throws {
        let png = Self.png([.white])
        let fetched = OSAllocatedUnfairLock(initialState: 0)
        let pipeline = pipeline { url, _ in
            fetched.withLock { $0 += 1 }
            while !url.path.hasPrefix("/thumb/") { try await Task.sleep(nanoseconds: 5_000_000) }
            return .data(png, etag: nil)
        }
        let cover = StubURLProtocol.api().thumbURL(folder: "Book", name: "p00.jpg", w: 400)
        _ = try await pipeline.image(ImageRequest(url: cover, target: .fit(width: 384, height: 384)))

        brightness = 0.05
        let (session, controller) = try await openReader(pages: 1, pipeline: pipeline)
        let view = try pageView(showing: 0, session: session, in: controller)
        assert(try pixel(view.displayedImage), is: [106, 91, 70])
        let isAsked = await eventually { fetched.withLock { $0 } == 2 }
        XCTAssertTrue(isAsked)

        for (paper, colour) in [(ReaderPaper.night, [130, 113, 89]), (.white, [255, 255, 255]),
                                (.night, [130, 113, 89])] {
            session.setPaper(paper)
            controller.view.layoutIfNeeded()
            XCTAssertTrue(view.showsPlaceholder, "\(paper): an empty frame")
            assert(try pixel(view.displayedImage), is: colour, "\(paper)")
            // An abandoned fetch is over by then, and would start anew.
            await settle(0.4)
        }
        XCTAssertEqual(fetched.withLock { $0 }, 2, "something was fetched for it")
    }

    /// An iPad shows two books side by side, and the paper is one setting for
    /// both: the other one goes along, be it on a long page.
    func testTheBookInTheOtherWindowFollows() async throws {
        let page = Self.png([.white]), long = Self.png([.white], width: 400, height: 6000)
        let fetched = OSAllocatedUnfairLock(initialState: [String]())
        let pipeline = pipeline { url, _ in
            fetched.withLock { $0.append(url.path) }
            return .data(url.path.hasPrefix("/view/Long/") ? long : page, etag: nil)
        }
        prefs.paper = .white
        let sessions = ["Book", "Long"].map { makeSession($0, pages: 2, pipeline: pipeline) }
        defer { for session in sessions { session.close() } }
        let readers = try sessions.map {
            try show(ReaderSessionView(session: $0).environmentObject(ExternalDisplayStore()))
        }
        /// The page on screen in each window.
        func shown() -> [[PageImageView]] {
            zip(sessions, readers).map { session, window in
                session.pageURL(0).map { pageViews(of: $0, in: window) } ?? []
            }
        }
        func areOn(_ tone: Tone) -> Bool {
            shown().allSatisfy { views in
                !views.isEmpty && views.allSatisfy { $0.showsOwnImage && $0.shownTone == tone }
            }
        }
        let areOpen = await eventually(within: 20) {
            areOn(.white) && self.stripView(in: readers[1])?.pieces.isEmpty == false
        }
        XCTAssertTrue(areOpen, "\(shown())")

        for (changed, paper, tone) in [(0, ReaderPaper.night, Tone.night), (1, .cream, .cream),
                                       (0, .white, .white)] {
            let before = shown()
            sessions[changed].setPaper(paper)
            for _ in 0..<5 {
                XCTAssertTrue(before.joined().allSatisfy(\.showsOwnImage), "\(paper): an empty frame")
                await settle(0.01)
            }
            let haveFollowed = await eventually { areOn(tone) }
            XCTAssertTrue(haveFollowed, "\(paper): \(shown().map { $0.map { $0.shownTone?.level } })")
            let white = [tone.tables.red, tone.tables.green, tone.tables.blue].map { Int($0[255]) }
            for view in shown().joined() {
                assert(try pixel(view.displayedImage), is: white, "\(paper)")
            }
        }
        let paths = fetched.withLock { $0 }
        XCTAssertEqual(paths.count, Set(paths).count, "fetched again: \(paths)")
    }

    func testABrightnessChangeRedrawsTheShownPage() async throws {
        let png = Self.png([.white])
        StubURLProtocol.handler = { request in
            request.url?.path.hasPrefix("/view/Book/") == true
                ? StubURLProtocol.Response(status: 200, body: png, headers: ["ETag": "\"e1\""])
                : StubURLProtocol.Response(status: 404, body: Data())
        }
        let api = StubURLProtocol.api()
        let pipeline = pipeline { try await api.imageFetch(url: $0, ifNoneMatch: $1) }
        let (session, controller) = try await openReader(pages: 3, pipeline: pipeline)
        let view = try pageView(showing: 0, session: session, in: controller)
        let loaded = await eventually {
            view.displayedImage != nil && (0..<3).allSatisfy {
                session.pageRequest($0).flatMap(pipeline.cached) != nil
            }
        }
        XCTAssertTrue(loaded)
        XCTAssertEqual(session.tone.level, 1)
        assert(try pixel(view.displayedImage), is: [253, 250, 243])
        // The other papers are made from what is on the device by then.
        await pipeline.drainBackgroundWorkForTesting()
        let requests = StubURLProtocol.requests.count
        XCTAssertGreaterThanOrEqual(requests, 3)

        // Every picture the page is given from here on.
        var given: [UIImage?] = []
        let canvas = try XCTUnwrap(view.subviews.lazy.compactMap { $0 as? UIImageView }
            .first { $0.image === view.displayedImage })
        let watch = canvas.observe(\.image, options: [.new]) { canvas, _ in
            MainActor.assumeIsolated { given.append(canvas.image) }
        }
        defer { watch.invalidate() }

        brightness = 0.05
        let white = view.displayedImage
        NotificationCenter.default.post(name: UIScreen.brightnessDidChangeNotification, object: nil)
        XCTAssertEqual(session.tone.level, 8)
        XCTAssertTrue(view.displayedImage === white, "the old page left before the new one was there")
        let darkened = await eventually { view.displayedImage !== white }
        XCTAssertTrue(darkened)
        assert(try pixel(view.displayedImage), is: [106, 91, 70])

        let dark = view.displayedImage
        session.setPaper(.night)
        XCTAssertTrue(view.displayedImage === dark)
        let atNight = await eventually { view.displayedImage !== dark }
        XCTAssertTrue(atNight)
        assert(try pixel(view.displayedImage), is: [130, 113, 89])

        await settle()
        XCTAssertGreaterThanOrEqual(given.count, 2, "the changes were not seen")
        XCTAssertFalse(given.contains { $0 == nil }, "the page was blank in between")
        XCTAssertEqual(StubURLProtocol.requests.count, requests, "a page was fetched again")
        XCTAssertTrue(try pageView(showing: 0, session: session, in: controller) === view)

        // Nothing follows the screen once the reader is closed.
        session.setPaper(.auto)
        let last = session.tone
        session.close()
        brightness = 1
        NotificationCenter.default.post(name: UIScreen.brightnessDidChangeNotification, object: nil)
        XCTAssertEqual(session.tone, last)
    }

    // MARK: - Around the pages

    /// The face after the last page is on the paper, its words are in the
    /// colour that can be read there, and both go along when it changes.
    func testTheEndFaceIsOnThePaper() async throws {
        let pipeline = pipeline { _, _ in throw URLError(.notConnectedToInternet) }
        let (session, _) = try await openReader(pages: 1, pipeline: pipeline)
        session.setBackground(.white)
        session.setPaper(.white)
        session.turn(.next)
        XCTAssertTrue(session.endReached)
        let window = try show(ReaderEndLayer(session: session))
        /// Its corner, and the darkest and the lightest pixel of the words.
        func seen() throws -> (face: [Int], darkest: Int, lightest: Int) {
            let image = UIGraphicsImageRenderer(bounds: window.bounds, format: TestPicture.format)
                .image { _ in _ = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
            let pixels = try XCTUnwrap(TestPicture.Pixels(image))
            let words = (250..<430).flatMap { y in (40..<350).map { pixels[$0, y].reduce(0, +) / 3 } }
            return (pixels[5, 5], words.min() ?? 0, words.max() ?? 0)
        }
        for (paper, tone) in [(ReaderPaper.white, Tone.white), (.night, .night), (.cream, .cream)] {
            session.setPaper(paper)
            let face = [tone.tables.red, tone.tables.green, tone.tables.blue].map { Int($0[255]) }
            var last = try seen()
            for _ in 0..<50 where last.face != face {
                await settle(0.02)
                last = try seen()
            }
            assert(last.face, is: face, "\(paper)")
            if tone.isLight {
                XCTAssertLessThan(last.darkest, 60, "\(paper): dark words")
            } else {
                XCTAssertGreaterThan(last.lightest, 220, "\(paper): light words")
            }
            XCTAssertTrue(session.endReached)
        }
    }

    func testTheWhiteCanvasTakesThePaperColour() async throws {
        func colour(_ colour: UIColor?) throws -> [Int] {
            var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0
            XCTAssertTrue(try XCTUnwrap(colour).getRed(&red, green: &green, blue: &blue, alpha: nil))
            return [red, green, blue].map { Int(($0 * 255).rounded()) }
        }
        let expected: [(level: Int, canvas: [Int], scheme: ColorScheme)] = [
            (0, [255, 255, 255], .light), (4, [202, 186, 160], .light), (5, [178, 160, 133], .dark),
        ]
        for (level, canvas, scheme) in expected {
            let tone = Tone(level: level)
            XCTAssertEqual(try colour(ReaderBackground.white.uiColor(on: tone)), canvas)
            XCTAssertEqual(ReaderBackground.white.chromeColorScheme(on: tone), scheme, "level \(level)")
        }
        for level in Tone.levels {
            let tone = Tone(level: level)
            XCTAssertEqual(ReaderBackground.white.chromeColorScheme(on: tone),
                           level <= 4 ? .light : .dark, "level \(level)")
            XCTAssertEqual(try colour(ReaderBackground.black.uiColor(on: tone)), [0, 0, 0])
            XCTAssertEqual(try colour(ReaderBackground.gray.uiColor(on: tone)), [43, 43, 43])
            XCTAssertEqual(ReaderBackground.black.chromeColorScheme(on: tone), .dark)
            XCTAssertEqual(ReaderBackground.gray.chromeColorScheme(on: tone), .dark)
        }

        // The pager's own surfaces, and the scheme the chrome asks for.
        let pipeline = pipeline { _, _ in throw URLError(.notConnectedToInternet) }
        let (session, controller) = try await openReader(pages: 3, pipeline: pipeline)
        session.setBackground(.white)
        session.setPaper(.night)
        XCTAssertEqual(session.chromeColorScheme, .dark)
        controller.apply(background: .white, tone: session.tone)
        XCTAssertEqual(try colour(controller.leftCurtain.backgroundColor), [130, 113, 89])
        XCTAssertEqual(try colour(controller.rightCurtain.backgroundColor), [130, 113, 89])
        session.setPaper(.white)
        XCTAssertEqual(session.chromeColorScheme, .light)
        session.setBackground(.black)
        XCTAssertEqual(session.chromeColorScheme, .dark)
    }
}
