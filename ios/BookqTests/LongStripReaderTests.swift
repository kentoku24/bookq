import BookqCore
import os
import UIKit
import XCTest
@testable import Bookq

/// Long strips in the reader, with the whole engine: session, pager, strip
/// view and image pipeline. Screens are 402 x 874 pt at 3x unless a test
/// says otherwise; a strip of 400 x 6000 pixels is 6030 pt high there.
@MainActor
final class LongStripReaderTests: XCTestCase {
    nonisolated private static let scope = "long-strip.test|anon"
    private static let phone = CGSize(width: 402, height: 874)
    private static let phoneOnItsSide = CGSize(width: 874, height: 402)
    private static let plain = CGSize(width: 80, height: 120)
    private static let strip = CGSize(width: 400, height: 6000)
    /// The steps down `strip` when nothing is known of its gutters.
    private static let steps: [CGFloat] = [743, 1486, 2229, 2972, 3715, 4457, 5156]

    private var suiteName = ""
    private var defaults: UserDefaults!
    private var prefs: ReaderPreferences!
    private var progress: ReadingProgressStore!
    private var offline: OfflineStore!
    private var pipeline: ImagePipeline!
    private var account = "a@b"
    private var root: URL!
    private var opened: [(ReaderSession, ReaderPagerController)] = []

    /// Page bytes by file name; a page without any never arrives.
    private final class Pages: Sendable {
        private struct State {
            var files: [String: Data] = [:]
            var errors: [String: any Error & Sendable] = [:]
            var asks: [String: Int] = [:]
        }
        private let state = OSAllocatedUnfairLock(initialState: State())

        subscript(name: String) -> Data? {
            get { state.withLock { $0.files[name] } }
            set { state.withLock { $0.files[name] = newValue } }
        }

        func fail(_ name: String, with error: (any Error & Sendable)?) {
            state.withLock { $0.errors[name] = error }
        }

        /// How often the server was asked for it.
        func asks(for name: String) -> Int { state.withLock { $0.asks[name, default: 0] } }

        func answer(_ name: String) async throws -> Data {
            state.withLock { $0.asks[name, default: 0] += 1 }
            while true {
                let (data, error) = state.withLock { ($0.files[name], $0.errors[name]) }
                if let error { throw error }
                if let data { return data }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
        }
    }
    private let pages = Pages()

    override func setUp() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.handler = { _ in StubURLProtocol.json([:], status: 404) }
        suiteName = "LongStripReaderTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        prefs = ReaderPreferences(defaults: defaults)
        // The automatic one depends on the device's screen.
        prefs.paper = .white
        UserDefaults.standard.removeObject(forKey: ReadingProgressStore.storageKey(scope: Self.scope))
        progress = ReadingProgressStore(scopeProvider: { Self.scope })
        account = "a@b"
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent(suiteName, isDirectory: true)
        offline = OfflineStore(apiProvider: { nil }, root: root.appendingPathComponent("offline"))
        pipeline = ImagePipeline(diskRoot: root.appendingPathComponent("images"),
                                 memoryLimitBytes: 384 * 1024 * 1024, aspectRatioFile: nil)
        let pages = self.pages
        pipeline.configure(ImagePipeline.Configuration(
            scope: Self.scope,
            fetch: { url, _ in .data(try await pages.answer(url.lastPathComponent), etag: nil) }))
    }

    override func tearDown() async throws {
        closeAll()
        pipeline.reset()
        defaults.removePersistentDomain(forName: suiteName)
        UserDefaults.standard.removeObject(forKey: ReadingProgressStore.storageKey(scope: Self.scope))
        try? FileManager.default.removeItem(at: root)
        StubURLProtocol.reset()
    }

    private func closeAll() {
        for (session, controller) in opened {
            controller.teardown()
            session.close()
        }
        opened = []
    }

    // MARK: - Fixtures

    private var depths: StripDepthStore {
        StripDepthStore(defaults: defaults, scope: "unit.test|\(account)")
    }

    private static func name(_ page: Int) -> String { String(format: "p%02d.jpg", page) }

    /// How bright `drawing` paints the row at `height` (0 to 1): a different
    /// grey for each tenth of the page.
    private static func grey(at height: CGFloat) -> CGFloat {
        (0.5 + (height * 10).rounded(.down)) / 10
    }

    /// `hasSides`: the outer fifths of each row have the opposite grey.
    private static func drawing(_ size: CGSize, hasSides: Bool = false) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.jpegData(withCompressionQuality: 0.8) { ctx in
            for band in 0..<10 {
                UIColor(white: grey(at: (CGFloat(band) + 0.5) / 10), alpha: 1).setFill()
                let row = CGRect(x: 0, y: size.height * CGFloat(band) / 10,
                                 width: size.width, height: size.height / 10)
                ctx.fill(row)
                guard hasSides else { continue }
                UIColor(white: 1 - grey(at: (CGFloat(band) + 0.5) / 10), alpha: 1).setFill()
                let (left, rest) = row.divided(atDistance: size.width / 5, from: .minXEdge)
                ctx.cgContext.fill([left, rest.divided(atDistance: size.width / 5, from: .maxXEdge).slice])
            }
        }
    }

    private static func book(_ name: String, pages: Int) -> TreeNode {
        TreeNode(name: name, type: "folder", children: (0..<pages).map {
            TreeNode(name: Self.name($0), type: "image")
        })
    }

    /// Opens the root folder `path` with these page sizes. `known`: the app
    /// has seen the pages before, so it knows their shapes.
    private func open(_ sizes: [CGSize], as path: String = "Book", on screen: CGSize = phone,
                      known: Bool = true, fromStart: Bool = false,
                      facts: BookFactsStore? = nil, tree: [TreeNode]? = nil,
                      external: ExternalDisplayStore? = nil, vigil: Vigil? = nil) async throws
        -> (ReaderSession, ReaderPagerController) {
        let api = StubURLProtocol.api()
        if known {
            for (page, size) in sizes.enumerated() {
                pipeline.recordPixelSize(
                    size, for: api.pageURL(folder: path, name: Self.name(page), original: false),
                    generation: pipeline.aspectRatioGeneration)
            }
        }
        let session = ReaderSession(
            path: path,
            deps: .init(api: api, tree: tree ?? [Self.book(path, pages: sizes.count)],
                        progress: progress,
                        offline: offline, originalImages: false, external: external,
                        pipeline: pipeline, vigil: vigil, bookFacts: facts, stripDepths: depths),
            prefs: prefs, startFromBeginning: fromStart)
        session.setDisplayScale(3)
        let controller = ReaderPagerController(session: session, onClose: {})
        opened.append((session, controller))
        controller.loadViewIfNeeded()
        await session.load(viewport: screen)
        XCTAssertEqual(session.loadState, .ready)
        controller.view.frame = CGRect(origin: .zero, size: screen)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        return (session, controller)
    }

    /// Facts on this device of a book with pages of `sizes`, all of them with
    /// margins of 8% and 6%. `isMeasured`: whether the server has seen all of
    /// them by now.
    private func keptFacts(of path: String, _ sizes: [CGSize],
                           isMeasured: @escaping @Sendable () -> Bool = { true }) async throws
        -> BookFactsStore {
        let book: [String: any Sendable] = [
            "path": path,
            "parts": [["path": path, "title": path, "pages": sizes.count] as [String: any Sendable]],
            "pages": sizes.enumerated().map { page, size in
                ["n": Self.name(page), "v": "1", "w": Int(size.width), "h": Int(size.height),
                 "trim": [0.08, 0.06, 0.08, 0.06]] as [String: any Sendable]
            }]
        StubURLProtocol.handler = { request in
            switch request.url?.path {
            case "/api/v1/works":
                return StubURLProtocol.json(["works": [["id": path, "title": path, "books": [
                    ["path": path, "label": path, "kind": "volume", "pages": sizes.count]
                        as [String: Any]]] as [String: Any]]])
            case "/api/v1/book":
                return StubURLProtocol.json(book.merging(["complete": isMeasured()]) { $1 })
            default: return StubURLProtocol.json([:], status: 404)
            }
        }
        let api = StubURLProtocol.api()
        let store = BookFactsStore(apiProvider: { api }, scopeProvider: { "unit.test|a@b" },
                                   root: root.appendingPathComponent("facts-\(path)"),
                                   // Its own pauses are not what is tested here.
                                   sleep: { _ in try await Task.sleep(nanoseconds: 50_000_000) })
        store.open(path, onScreen: true)
        let isKept = await eventually { store.facts(for: path) != nil }
        XCTAssertTrue(isKept, "no facts for \(path)")
        store.close(path)
        return store
    }

    /// Where the strip on screen is; nil when the page is not shown as one.
    private func position(_ controller: ReaderPagerController) -> CGFloat? {
        controller.currentStripView?.offset
    }

    private func gray(of image: UIImage?, atRow share: CGFloat, column: CGFloat = 0.5) -> CGFloat? {
        guard let cg = image?.cgImage else { return nil }
        let row = min(Int(CGFloat(cg.height) * share), cg.height - 1)
        var pixel: [UInt8] = [0, 0, 0, 0]
        let x = min(Int(CGFloat(cg.width) * column), cg.width - 1)
        guard let part = cg.cropping(to: CGRect(x: x, y: row, width: 1, height: 1)),
              let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8,
                                      bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.draw(part, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return CGFloat(pixel[0]) / 255
    }

    // MARK: - Which pages

    func testAnUnknownPageBesideALongStripIsOrdinary() async throws {
        pages[Self.name(0)] = Self.drawing(Self.strip)
        let (session, controller) = try await open([Self.strip, Self.plain, Self.plain], known: false)
        XCTAssertNil(position(controller), "nothing is known of the page yet")
        let found = await eventually(within: 20) { self.position(controller) != nil }
        XCTAssertTrue(found, "the decoded page did not become a strip")

        XCTAssertEqual(session.work?.longStrips, [0])
        XCTAssertEqual(session.aspectRatio(ofPage: 0), 400.0 / 6000, accuracy: 1e-6)
        XCTAssertEqual(session.aspectRatio(ofPage: 1), 0.7)
        session.goTo(page: 1, animated: false)
        XCTAssertEqual(session.counterText, "2 / 3")
        XCTAssertNil(position(controller))
        XCTAssertEqual(controller.zoomScrollView.maximumZoomScale, 4)
    }

    /// A server that sends no sizes: the page being read turns out to be a
    /// strip, or not to be the one it was taken for.
    func testAPageThatTurnsOutToBeAStripIsReadAsOneAtOnce() async throws {
        pages[Self.name(0)] = Self.drawing(Self.strip)
        let (_, controller) = try await open([Self.strip, Self.plain], known: false)
        let isFound = await eventually(within: 20) { self.position(controller) != nil }
        XCTAssertTrue(isFound)
        XCTAssertEqual(controller.zoomScrollView.maximumZoomScale, 1)
        XCTAssertTrue(value(controller).hasSuffix("0パーセント"), value(controller))
        closeAll()

        pages[Self.name(0)] = Self.drawing(Self.plain)
        let (_, other) = try await open([Self.strip, Self.plain], as: "Taken")
        XCTAssertNotNil(position(other))
        let isOrdinary = await eventually(within: 20) { self.position(other) == nil }
        XCTAssertTrue(isOrdinary)
        XCTAssertEqual(other.zoomScrollView.maximumZoomScale, 4)
        XCTAssertFalse(value(other).contains("パーセント"), value(other))
    }

    // MARK: - Pictures

    /// Pixels held of a page that was cut in these ways: by the view that
    /// shows it or by the cache, which is one bitmap either way.
    private func pixelsHeld(_ cuts: [LongStripView.Content], by view: LongStripView?) -> CGFloat {
        var held: Set<UIImage> = []
        for piece in view?.pieces.values ?? [:].values {
            if let image = piece.displayedImage { held.insert(image) }
        }
        held.formUnion(view?.remains.images ?? [])
        for content in cuts {
            for index in 0..<content.layout.pieceCount {
                if let image = pipeline.cached(content.request(forPiece: index))?.image {
                    held.insert(image)
                }
            }
        }
        return held.reduce(0) { $0 + $1.size.width * $1.size.height }
    }

    private func waitForPieces(_ controller: ReaderPagerController, _ what: String) async throws
        -> LongStripView.Content {
        let view = try XCTUnwrap(controller.currentStripView, what)
        let isLoaded = await eventually(within: 30) {
            !view.pieces.isEmpty && view.pieces.values.allSatisfy(\.showsOwnImage)
        }
        XCTAssertTrue(isLoaded, what)
        await pipeline.drainBackgroundWorkForTesting()
        return try XCTUnwrap(view.content, what)
    }

    /// Turned away from halfway down, a strip is held where it would be
    /// entered next, and nowhere else.
    func testLeavingAStripLetsGoOfItsPieces() async throws {
        let tall = CGSize(width: 1600, height: 20000)
        for page in [0, 2] { pages[Self.name(page)] = Self.drawing(Self.plain) }
        pages[Self.name(1)] = Self.drawing(tall)
        for (stops, next, entry, isSwiped) in [(4, 0, 0..<3, false), (1, 2, 4..<6, false),
                                               (4, 0, 0..<3, true)] {
            let (session, controller) = try await open([Self.plain, tall, Self.plain],
                                                       as: "To \(next) \(isSwiped)")
            session.goTo(page: 1, animated: false)
            for _ in 0..<stops { session.turn(.next) }
            let content = try await waitForPieces(controller, "to \(next)")
            if isSwiped {
                // Its gutters came while it lay still.
                session.strips.learn(cuts: [0.5], ofPage: 1)
                let pager = controller.pagerScrollView
                pager.contentOffset.x += pager.bounds.width
                controller.scrollViewDidEndDecelerating(pager)
                XCTAssertEqual(session.counterText, "1 / 3")
            } else {
                session.goTo(page: next, animated: false)
            }
            let isReady = await eventually(within: 30) {
                entry.allSatisfy { self.pipeline.cached(content.request(forPiece: $0)) != nil }
            }
            // Only the way back down is known in advance: jumps enter a page
            // at its top, turns back at its end.
            XCTAssertTrue(isReady, "to \(next): the way back is not warm")
            await pipeline.drainBackgroundWorkForTesting()
            let held = pixelsHeld([content], by: controller.spreadViews[1]?.stripView)
            XCTAssertLessThanOrEqual(held, 1206 * 2622 * 5, "to \(next), swiped: \(isSwiped)")
            XCTAssertGreaterThan(held, 1206 * 2622, "to \(next), swiped: \(isSwiped)")
            closeAll()
        }
    }

    /// Pieces cut for the other orientation are of no use in this one.
    func testARotationLetsGoOfTheOldPieces() async throws {
        prefs.landscapeSpread = false
        let tall = CGSize(width: 1600, height: 20000)
        pages[Self.name(0)] = Self.drawing(tall)
        // The engine or the session may hear of it first; and the gutters
        // may have come just before.
        for isEngineFirst in [true, false] {
            let what = "engine first: \(isEngineFirst)"
            let (session, controller) = try await open([tall, Self.plain], as: what)
            session.stripMoved(to: 2000)
            controller.scrollStrip(to: 2000, animated: false)
            let before = try await waitForPieces(controller, "upright, \(what)")
            let size = Self.phoneOnItsSide
            controller.view.frame = CGRect(origin: .zero, size: size)
            if isEngineFirst {
                controller.view.layoutIfNeeded()
            } else {
                session.strips.learn(cuts: [0.5], ofPage: 0)
            }
            session.viewportChanged(size)
            controller.view.layoutIfNeeded()
            let after = try await waitForPieces(controller, "on its side, \(what)")
            XCTAssertNotEqual(before.layout.pieceCount, after.layout.pieceCount, what)
            let held = pixelsHeld([before, after], by: controller.currentStripView)
            XCTAssertLessThanOrEqual(held, 1206 * 2622 * 5, what)
            XCTAssertGreaterThan(held, 1440 * 1206, what)
            closeAll()
        }
    }

    /// A step slides: what it brings on screen is there before it arrives,
    /// and nothing that stays is drawn anew. The external display takes its
    /// steps in the same view.
    func testAStepFindsItsPiecesThere() async throws {
        let tall = CGSize(width: 1600, height: 20000)
        pages[Self.name(0)] = Self.drawing(tall)
        let (session, controller) = try await open([tall, Self.plain])
        let window = UIWindow(frame: CGRect(origin: .zero, size: Self.phone))
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()

        func check(_ view: LongStripView, _ what: String, isAlone: Bool = true,
                   _ step: () -> Void) async throws {
            func hasArrived() -> Bool {
                guard let content = view.content else { return false }
                return Set(view.pieces.keys) == Set(content.layout.piecesKept(at: content.offset))
                    && view.pieces.values.allSatisfy(\.showsOwnImage)
            }
            let isReady = await eventually(within: 30, hasArrived)
            XCTAssertTrue(isReady, what)
            let had = view.pieces.compactMapValues(\.displayedImage)
            let start = try XCTUnwrap(view.content).offset
            let seen = try XCTUnwrap(view.content).layout.piecesSeen(at: start)
            step()
            XCTAssertNotNil(view.scrollView.layer.animationKeys(), "\(what): it did not slide")
            for index in seen {
                XCTAssertNotNil(had[index], what)
                XCTAssertIdentical(view.pieces[index]?.displayedImage, had[index],
                                   "\(what): piece \(index) was still on screen")
            }
            let content = try XCTUnwrap(view.content)
            XCTAssertNotEqual(content.offset, start, what)
            let kept = content.layout.piecesKept(at: content.offset)
            func drawnAnew() -> [Int] {
                had.filter { kept.contains($0.key) && view.pieces[$0.key]?.displayedImage !== $0.value }
                    .keys.sorted()
            }
            let missing = content.layout.piecesSeen(at: content.offset)
                .filter { view.pieces[$0] == nil }
            XCTAssertEqual(missing, [], "\(what): nothing where the step goes")
            XCTAssertEqual(drawnAnew(), [], "\(what): let go of on the way")
            if isAlone {
                XCTAssertLessThanOrEqual(pixelsHeld([content], by: view), 1206 * 2622 * 5, what)
            }
            let isThere = await eventually(within: 30, hasArrived)
            XCTAssertTrue(isThere, what)
            XCTAssertEqual(drawnAnew(), [], what)
            if isAlone {
                XCTAssertLessThanOrEqual(pixelsHeld([content], by: view), 1206 * 2622 * 5, what)
            }
        }

        let view = try XCTUnwrap(controller.currentStripView)
        for step in 1...4 { try await check(view, "\(step) down") { session.turn(.next) } }
        for step in 1...2 { try await check(view, "\(step) up") { session.turn(.previous) } }
        try await check(view, "two at once") {
            session.turn(.next)
            session.turn(.next)
        }

        let screen = CGSize(width: 960, height: 540)
        let layout = LongStrip(aspectRatio: tall.width / tall.height, screen: screen)
        let external = LongStripView(frame: CGRect(origin: .zero, size: screen))
        window.addSubview(external)
        let url = try XCTUnwrap(view.content).url
        func show(_ stop: Int) {
            let content = LongStripView.Content(page: 0, layout: layout, offset: layout.stops[stop],
                                                url: url, pieceWidth: 972)
            // As `ExternalStripView` does.
            if external.content != nil { external.scroll(to: content.offset, animated: true) }
            external.configure(content, pipeline: pipeline, priority: .high) { _ in }
        }
        show(0)
        for stop in 1...4 {
            try await check(external, "external, \(stop) down", isAlone: false) { show(stop) }
        }
    }

    func testPicturesKeepTheirWidthAndOnlyNearbyOnesAreHeld() async throws {
        let tall = CGSize(width: 1600, height: 20000)
        pages[Self.name(0)] = Self.drawing(Self.strip)
        pages[Self.name(1)] = Self.drawing(tall)
        let (session, controller) = try await open([Self.strip, tall])

        func loaded(_ what: String) async throws -> LongStripView {
            let view = try XCTUnwrap(controller.currentStripView, what)
            let isLoaded = await eventually(within: 30) {
                !view.pieces.isEmpty && view.pieces.values.allSatisfy(\.showsOwnImage)
            }
            XCTAssertTrue(isLoaded, "pieces are missing: \(what)")
            XCTAssertTrue(view.showsPicture, what)
            return view
        }
        func pixelsAcross(_ view: LongStripView) -> [CGFloat] {
            view.pieces.values.compactMap { $0.displayedImage.map { $0.size.width * $0.scale } }
        }

        let small = try await loaded("the small page")
        XCTAssertEqual(Set(pixelsAcross(small)), [400])

        session.goTo(page: 1, animated: false)
        var most: CGFloat = 0
        var seen: Set<Int> = []
        var stops = 0
        repeat {
            let view = try await loaded("\(stops) steps down")
            let content = try XCTUnwrap(view.content)
            let count = content.layout.pieceCount
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(pixelsAcross(view).min()), 1206)

            // Held by the view or by the cache: one bitmap either way.
            var held: [Int: UIImage] = [:]
            for index in 0..<count {
                held[index] = view.pieces[index]?.displayedImage
                    ?? pipeline.cached(content.request(forPiece: index))?.image
            }
            var pixels = held.values.reduce(0) { $0 + $1.size.width * $1.size.height }
            if let whole = pipeline.cachedAnySize(for: content.url) {
                pixels += whole.pixelSize.width * whole.pixelSize.height
            }
            most = max(most, pixels)

            // Each piece is its own part of the page, the right way up.
            for (index, piece) in view.pieces {
                for share in [0.02, 0.5, 0.98] as [CGFloat] {
                    let height = (CGFloat(index) + share) / CGFloat(count)
                    let shown = try XCTUnwrap(gray(of: piece.displayedImage, atRow: share))
                    XCTAssertEqual(shown, Self.grey(at: height), accuracy: 0.03,
                                   "piece \(index) at \(share)")
                }
            }
            seen.formUnion(view.pieces.keys)
            stops += 1
        } while session.stepInStrip(.next)
        XCTAssertGreaterThan(stops, 5)
        XCTAssertEqual(seen, Set(0..<6), "the whole page came by")
        XCTAssertLessThanOrEqual(most, 1206 * 2622 * 5)
        XCTAssertGreaterThan(most, 1206 * 2622, "what is on screen is held")
        closeAll()

        // Without its margins the page is larger, and cut from what is left.
        let facts = try await keptFacts(of: "Cut", [Self.strip])
        let (_, trimmed) = try await open([Self.strip], as: "Cut", facts: facts)
        let view = try XCTUnwrap(trimmed.currentStripView)
        let isLoaded = await eventually(within: 20) {
            view.pieces.count > 1 && view.pieces.values.allSatisfy(\.showsOwnImage)
        }
        XCTAssertTrue(isLoaded)
        let layout = try XCTUnwrap(view.content).layout
        XCTAssertEqual(layout.width, 402)
        XCTAssertEqual(layout.height, 6309.2, accuracy: 0.05)
        XCTAssertEqual(view.scrollView.contentSize.height, 6309.2, accuracy: 0.05)
        XCTAssertEqual(layout.pieceCount, 8)
        for (index, piece) in view.pieces {
            let asked = try XCTUnwrap(piece.request?.target.piece)
            XCTAssertEqual(asked.index, index)
            XCTAssertEqual(asked.crop.x, 0.068, accuracy: 1e-9)
            XCTAssertEqual(asked.crop.width, 0.864, accuracy: 1e-9)
            XCTAssertEqual(asked.crop.y, 0.048, accuracy: 1e-9)
            XCTAssertEqual(asked.crop.height, 0.904, accuracy: 1e-9)
            for share in [0.05, 0.5, 0.95] as [CGFloat] {
                let height = 0.048 + 0.904 * (CGFloat(index) + share) / 8
                let shown = try XCTUnwrap(gray(of: piece.displayedImage, atRow: share))
                XCTAssertEqual(shown, Self.grey(at: height), accuracy: 0.03,
                               "piece \(index) at \(share)")
            }
        }
        XCTAssertEqual(Set(pixelsAcross(view)), [346])
    }

    /// Pieces cut without the margins are let go of like all others, and
    /// when the margins come back none is of use any more.
    func testPiecesWithoutMarginsAreLetGoOf() async throws {
        let tall = CGSize(width: 1600, height: 20000)
        pages[Self.name(0)] = Self.drawing(tall)
        let facts = try await keptFacts(of: "Cut", [tall])
        let (session, controller) = try await open([tall], as: "Cut", facts: facts)
        var most: CGFloat = 0
        var cut = try await waitForPieces(controller, "at the top")
        repeat {
            cut = try await waitForPieces(controller, "at \(session.strips.depth ?? 0)")
            most = max(most, pixelsHeld([cut], by: controller.currentStripView))
        } while session.stepInStrip(.next)
        XCTAssertEqual(cut.layout.pieceCount, 7)
        XCTAssertGreaterThan(cut.layout.height, 6 * 874)
        XCTAssertLessThanOrEqual(most, 1206 * 2622 * 5)
        XCTAssertGreaterThan(most, 1206 * 2622)

        session.setTrimsMargins(false)
        controller.view.layoutIfNeeded()
        let whole = try await waitForPieces(controller, "with its margins")
        XCTAssertEqual(whole.layout.crop, .whole)
        XCTAssertEqual((0..<7).filter { pipeline.cached(cut.request(forPiece: $0)) != nil }, [])
    }

    /// The margins can come and go while a long page is read: the same line of
    /// it stays at the top of the screen. That is also what is kept.
    func testThePlaceStaysWhenTheMarginsGo() async throws {
        let facts = try await keptFacts(of: "Cut", [Self.strip])
        let (session, controller) = try await open([Self.strip], as: "Cut", facts: facts)
        let height = try XCTUnwrap(session.strips.layout(ofPage: 0)).height
        XCTAssertEqual(height, 6309.2, accuracy: 0.05)
        for _ in 0..<3 { session.turn(.next) }
        let place = try XCTUnwrap(position(controller))
        XCTAssertGreaterThan(place, 2000)
        /// As a share of the whole page.
        let onPage = 0.048 + 0.904 * place / height
        func kept() throws -> CGFloat { CGFloat(try XCTUnwrap(depths.depth(leaf: "Cut", page: Self.name(0)))) }
        XCTAssertEqual(try kept(), onPage, accuracy: 1e-4)

        session.setTrimsMargins(false)
        controller.view.layoutIfNeeded()
        XCTAssertEqual(session.strips.layout(ofPage: 0)?.crop, .whole)
        XCTAssertEqual(try XCTUnwrap(position(controller)), onPage * 6030, accuracy: 0.5)
        session.flush()
        XCTAssertEqual(try kept(), onPage, accuracy: 1e-4)
        session.setTrimsMargins(true)
        controller.view.layoutIfNeeded()
        XCTAssertEqual(try XCTUnwrap(position(controller)), place, accuracy: 0.5)

        // Closed without the margins, opened with them, and the other way.
        for isOn in [false, true] {
            closeAll()
            prefs.trimsMargins = isOn
            let (_, again) = try await open([Self.strip], as: "Cut", facts: facts)
            XCTAssertEqual(try XCTUnwrap(position(again)), isOn ? place : onPage * 6030, accuracy: 0.5)
        }

        // At the very top nothing is kept, whatever was cut off above it.
        let (last, end) = try XCTUnwrap(opened.last)
        last.goToChapterStart()
        XCTAssertEqual(position(end), 0)
        last.flush()
        XCTAssertNil(depths.depth(leaf: "Cut", page: Self.name(0)))

        // In a margin that goes: the first line is up, here and elsewhere.
        // The place is not forgotten for that.
        last.setTrimsMargins(false)
        end.view.layoutIfNeeded()
        last.stripMoved(to: 100)
        end.scrollStrip(to: 100, animated: false)
        last.setTrimsMargins(true)
        end.view.layoutIfNeeded()
        XCTAssertEqual(position(end), 0)
        XCTAssertEqual(try XCTUnwrap(last.strips.depthOnPage), 0.048, accuracy: 1e-9)
        last.setTrimsMargins(false)
        end.view.layoutIfNeeded()
        XCTAssertEqual(try XCTUnwrap(position(end)), 100, accuracy: 0.5)
    }

    /// The margins go or come back while the page is under way. What is
    /// looked at must not jump away under the finger, and the place that is
    /// kept is the one on screen.
    func testTheMarginsWaitUntilALongPageLiesStill() async throws {
        let isMeasured = OSAllocatedUnfairLock(initialState: false)
        let facts = try await keptFacts(of: "Cut", [Self.strip, Self.plain],
                                        isMeasured: { isMeasured.withLock { $0 } })
        let (session, controller) = try await open([Self.strip, Self.plain], as: "Cut", facts: facts)
        let window = UIWindow(frame: CGRect(origin: .zero, size: Self.phone))
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        let view = try XCTUnwrap(controller.currentStripView), scroll = view.scrollView
        let cut = PageCrop(x: 0.068, y: 0.048, width: 0.864, height: 0.904)
        let cutHeight = LongStrip(aspectRatio: 400.0 / 6000, screen: Self.phone,
                                  cut: PageMargins(left: 0.068, top: 0.048, right: 0.068, bottom: 0.048)).height

        /// Everybody goes by the same cut: the page on screen, its place, and
        /// what is asked for ahead of time.
        func expect(_ isCut: Bool, at offset: CGFloat, _ what: String, line: UInt = #line) throws {
            let layout = try XCTUnwrap(view.content?.layout, what, line: line)
            XCTAssertEqual(layout.crop.x, isCut ? cut.x : 0, accuracy: 1e-9, what, line: line)
            XCTAssertEqual(session.strips.layout(ofPage: 0)?.crop, layout.crop, what, line: line)
            XCTAssertEqual(view.offset, offset, accuracy: 0.5, what, line: line)
            XCTAssertEqual(try XCTUnwrap(session.strips.offset(ofPage: 0)), offset, accuracy: 0.5,
                           what, line: line)
            XCTAssertEqual(session.pageRequest(1)?.target.crop == .whole, !isCut, what, line: line)
        }
        func isCut() -> Bool { view.content?.layout.crop != .whole }
        /// Where a place on the whole page lies without its margins.
        func withoutMargins(_ offset: CGFloat) -> CGFloat { (offset / 6030 - 0.048) / 0.904 * cutHeight }
        func setElsewhere(_ isOn: Bool) {
            prefs.trimsMargins = isOn
            session.followTrimsMargins()
        }

        try await pretend(scroll, dragging: true) {
            view.scrollViewWillBeginDragging(scroll)
            scroll.contentOffset.y = 2000
            isMeasured.withLock { $0 = true }
            let areThere = await eventually { facts.facts(for: "Cut")?.book.complete == true }
            XCTAssertTrue(areThere)
            await settle(0.1)
            try expect(false, at: 2000, "the facts came under the finger")
            scroll.contentOffset.y = 2100
            // The turn that brought the page here comes to rest only now.
            session.engineDidSettle(on: 0)
            try expect(false, at: 2100, "and it went on")
            view.scrollViewDidEndDragging(scroll, willDecelerate: true)
        }
        try pretend(scroll, decelerating: true) {
            scroll.contentOffset.y = 2400
            try expect(false, at: 2400, "gliding")
            view.scrollViewDidEndDecelerating(scroll)
            try expect(false, at: 2400, "gliding still")
        }
        view.scrollViewDidEndDecelerating(scroll)
        try expect(true, at: withoutMargins(2400), "at rest")
        session.flush()
        XCTAssertEqual(try XCTUnwrap(depths.depth(leaf: "Cut", page: Self.name(0))), 2400.0 / 6030,
                       accuracy: 1e-4)

        // The last word counts of all that is said on the way.
        try pretend(scroll, dragging: true) {
            view.scrollViewWillBeginDragging(scroll)
            scroll.contentOffset.y = 3000
            for isOn in [false, true, false] { setElsewhere(isOn) }
            try expect(true, at: 3000, "the setting changed under the finger")
        }
        view.scrollViewDidEndDragging(scroll, willDecelerate: false)
        let onPage = (0.048 + 0.904 * 3000 / cutHeight) * 6030
        try expect(false, at: onPage, "with the margins")

        // A step, to its end and cut short.
        for isCutShort in [false, true] {
            let what = isCutShort ? "a step cut short" : "a step"
            session.turn(.next)
            XCTAssertTrue(view.isStepping, "\(what): it does not slide")
            XCTAssertTrue(controller.isMoving, what)
            let end = view.offset
            setElsewhere(true)
            try expect(false, at: end, what)
            if isCutShort { controller.scrollStrip(to: end, animated: false) }
            let hasFollowed = await eventually { isCut() }
            XCTAssertTrue(hasFollowed, "\(what): nothing came of it")
            XCTAssertFalse(view.isStepping, what)
            try expect(true, at: withoutMargins(end), what)
            setElsewhere(false)
            try expect(false, at: end, "\(what), and back")
        }
    }

    /// The page is cut into other pieces when its margins go or come back.
    /// What was on screen stays in its place until those are there, and the
    /// two together never take more memory than the page may.
    func testWhatIsOnScreenStaysUntilTheNewPiecesAreThere() async throws {
        let tall = CGSize(width: 1600, height: 20000)
        pages[Self.name(0)] = Self.drawing(tall, hasSides: true)
        let facts = try await keptFacts(of: "Cut", [tall])
        let (session, controller) = try await open([tall], as: "Cut", facts: facts)
        // Well above the middle: there the page lies the same either way.
        session.stripMoved(to: 1000)
        controller.scrollStrip(to: 1000, animated: false)
        let limit: CGFloat = 1206 * 2622 * 5
        let view = try XCTUnwrap(controller.currentStripView)

        for isOn in [false, true] {
            let what = isOn ? "without margins" : "with margins"
            let before = try await waitForPieces(controller, what)
            let shown = before.layout.piecesSeen(at: view.offset).compactMap { view.pieces[$0]?.displayedImage }
            session.setTrimsMargins(isOn)
            controller.view.layoutIfNeeded()
            // Nothing can have been drawn: the main thread was busy with this.
            let now = try XCTUnwrap(view.content)
            XCTAssertEqual(now.layout.crop == .whole, !isOn, what)
            XCTAssertFalse(view.showsPicture, what)
            XCTAssertEqual(Set(view.remains.images), Set(shown), what)
            XCTAssertEqual(view.pieces.keys.sorted(), Array(now.layout.piecesSeen(at: view.offset)), what)
            let screen = UIGraphicsImageRenderer(bounds: view.bounds, format: TestPicture.format)
                .image { view.layer.render(in: $0.cgContext) }
            var rows = 0
            for y in stride(from: CGFloat(10), to: view.bounds.height, by: 24) {
                let place = now.layout.crop.heightOnPage(
                    ofShown: Double((view.offset + y) / now.layout.height))
                // Not on the seam between two greys, nor where the page had a
                // margin that nobody has drawn yet.
                guard abs(place * 10 - (place * 10).rounded()) > 0.03 else { continue }
                rows += 1
                // On both sides of where the page changes its grey.
                for across in [0.17, 0.23, 0.5, 0.77, 0.83] {
                    let column = (across - now.layout.crop.x) / now.layout.crop.width
                    let grey = Self.grey(at: place)
                    XCTAssertEqual(try XCTUnwrap(gray(of: screen, atRow: y / view.bounds.height,
                                                      column: column)),
                                   (0.2...0.8).contains(across) ? grey : 1 - grey, accuracy: 0.02,
                                   "\(what): \(y) down the screen, \(across) across the page")
                }
            }
            XCTAssertGreaterThan(rows, 20, what)

            var most: CGFloat = 0
            let areThere = await eventually(within: 30) {
                most = max(most, pixelsHeld([before, now], by: view))
                return view.remains.isEmpty && view.pieces.values.allSatisfy(\.showsOwnImage)
                    && view.pieces.keys.sorted() == Array(now.layout.piecesKept(at: view.offset))
            }
            XCTAssertTrue(areThere, what)
            XCTAssertLessThanOrEqual(most, limit, what)
            XCTAssertGreaterThan(most, 1206 * 2622, what)
        }

        // A step takes the room there is for what slides past.
        let window = UIWindow(frame: CGRect(origin: .zero, size: Self.phone))
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        let before = try await waitForPieces(controller, "before the steps")
        session.setTrimsMargins(false)
        controller.view.layoutIfNeeded()
        XCTAssertFalse(view.remains.isEmpty)
        for _ in 0..<3 { session.turn(.next) }
        XCTAssertTrue(view.isStepping)
        let now = try XCTUnwrap(view.content)
        // What there is room for, however late the pictures come.
        let piece = now.layout.height / CGFloat(now.layout.pieceCount)
        XCTAssertGreaterThanOrEqual(view.pieces.count, 4)
        XCTAssertLessThanOrEqual(view.remains.height + piece * CGFloat(view.pieces.count),
                                 5 * now.layout.screenHeight, "at the start of the steps")
        var most: CGFloat = 0
        let hasArrived = await eventually(within: 30) {
            most = max(most, pixelsHeld([before, now], by: view))
            return !view.isStepping && view.remains.isEmpty
                && view.pieces.values.allSatisfy(\.showsOwnImage)
        }
        XCTAssertTrue(hasArrived)
        XCTAssertLessThanOrEqual(most, limit, "during the steps")
    }

    /// What was on screen goes in the very moment in which the last new piece
    /// is there. One that faded in then would show the ground behind the page.
    func testNothingShinesThroughAsTheNewPiecesTakeOver() async throws {
        pages[Self.name(0)] = Self.drawing(Self.strip)
        let facts = try await keptFacts(of: "Cut", [Self.strip])
        let (session, controller) = try await open([Self.strip], as: "Cut", facts: facts)
        let window = UIWindow(frame: CGRect(origin: .zero, size: Self.phone))
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        let view = try XCTUnwrap(controller.currentStripView)

        /// The pieces on screen whose picture is still on its way in.
        func fading() -> [Int] {
            guard let layout = view.content?.layout else { return [] }
            return layout.piecesSeen(at: view.offset).filter { index in
                let pictures = view.pieces[index]?.subviews.compactMap { $0 as? UIImageView } ?? []
                return pictures.isEmpty || pictures.contains { !($0.layer.animationKeys() ?? []).isEmpty }
            }
        }
        for isOn in [false, true, false] {
            let what = isOn ? "without margins" : "with margins"
            _ = try await waitForPieces(controller, what)
            session.setTrimsMargins(isOn)
            controller.view.layoutIfNeeded()
            XCTAssertFalse(view.remains.isEmpty, what)
            XCTAssertFalse(view.showsPicture, what)
            var atOnce: [Int]?
            let told = view.onLoading
            view.onLoading = {
                told?()
                if atOnce == nil, view.remains.isEmpty { atOnce = fading() }
            }
            let isThere = await eventually(within: 30) { atOnce != nil }
            XCTAssertTrue(isThere, what)
            XCTAssertEqual(atOnce, [], what)
            XCTAssertTrue(view.showsPicture, what)
            view.onLoading = told
        }
    }

    /// It is cut anew, and still cannot be had: that is no reason to ask for
    /// it. When something does, it comes as it is wanted then.
    func testAFailedLongPageIsNotAskedForWhenItsMarginsGo() async throws {
        let name = Self.name(1), words = "2 ページ目 このページは読み込めませんでした"
        pages.fail(name, with: URLError(.notConnectedToInternet))
        let sizes = [Self.plain, Self.strip, Self.plain]
        let facts = try await keptFacts(of: "Cut", sizes)
        let (session, controller) = try await open(sizes, as: "Cut", facts: facts)
        session.turn(.next)
        let isSaid = await eventually { self.value(controller).contains(words) }
        XCTAssertTrue(isSaid, value(controller))
        await pipeline.drainBackgroundWorkForTesting()
        let asks = pages.asks(for: name)
        for isOn in [false, true, false] {
            session.setTrimsMargins(isOn)
            controller.view.layoutIfNeeded()
            XCTAssertEqual(controller.currentStripView?.content?.layout.crop == .whole, !isOn)
            XCTAssertTrue(value(controller).contains(words), "\(isOn): \(value(controller))")
            _ = try telling(controller, "\(isOn)")
            XCTAssertFalse(controller.isLoadingPagesOnScreen, "\(isOn): the other pages have to wait")
        }
        await settle()
        XCTAssertEqual(pages.asks(for: name), asks, "asked for again")

        pages.fail(name, with: nil)
        pages[name] = Self.drawing(Self.strip)
        ImageRetry.shared.networkReturned()
        let isShown = await eventually(within: 20) { controller.currentStripView?.showsPicture == true }
        XCTAssertTrue(isShown)
        XCTAssertEqual(controller.currentStripView?.pieces.values.compactMap { $0.request?.target.crop }
            .allSatisfy { $0 == .whole }, true)
    }

    /// A piece is one part of the page: it answers for no other part, nor
    /// for the page, nor the page for it.
    func testAPieceIsNeverTakenForAnotherPart() async throws {
        pages[Self.name(0)] = Self.drawing(Self.strip)
        let url = StubURLProtocol.api().pageURL(folder: "Book", name: Self.name(0), original: false)
        func piece(_ index: Int, width: Int) -> ImageRequest {
            ImageRequest(url: url, target: .piece(.init(index: index, count: 7), width: width))
        }
        let first = try await pipeline.image(piece(0, width: 300))
        XCTAssertEqual(first.pixelSize.width, 300)
        XCTAssertEqual(first.aspectRatio, 400.0 / 6000, accuracy: 1e-6, "the page's, not its own")
        XCTAssertNotNil(pipeline.cached(piece(0, width: 200)), "more detail than asked for")
        XCTAssertNil(pipeline.cached(piece(0, width: 400)))
        XCTAssertNil(pipeline.cached(piece(1, width: 300)))
        XCTAssertNil(pipeline.cachedAnySize(for: url))
        _ = try await pipeline.image(ImageRequest(url: url, target: .original))
        XCTAssertNil(pipeline.cached(piece(1, width: 300)))

        // Nor does one on another paper.
        var night = piece(0, width: 300)
        night.tone = .night
        XCTAssertNil(pipeline.cached(night))
        _ = try await pipeline.image(night)

        pipeline.keepPieces(1..<3, of: 7, width: 300, for: url)
        XCTAssertNil(pipeline.cached(piece(0, width: 300)))
        XCTAssertNotNil(pipeline.cached(night), "the other display's pieces went, too")
        pipeline.keepPieces(1..<3, of: 7, width: 300, on: .night, for: url)
        XCTAssertNil(pipeline.cached(night))
    }

    // MARK: - Paper

    /// Keeps the main thread from anything else, as a slow layout would.
    private func block(for seconds: TimeInterval) { Thread.sleep(forTimeInterval: seconds) }

    /// `content` on every paper used here.
    private func onEveryPaper(_ content: LongStripView.Content) -> [LongStripView.Content] {
        [Tone.white, .cream, .night].map {
            var one = content
            one.tone = $0
            return one
        }
    }

    /// Another paper: every piece on screen stays until it is there on the
    /// new one, and the two of them together never take more memory than the
    /// page may have.
    func testAnotherPaperIsPutOnPieceByPiece() async throws {
        let tall = CGSize(width: 1600, height: 20000), limit: CGFloat = 1206 * 2622 * 5
        pages[Self.name(0)] = Self.drawing(tall)
        let (session, controller) = try await open([tall, Self.plain])
        // In a scene, or a step would be over at once.
        let window = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first))
        window.frame = CGRect(origin: .zero, size: Self.phone)
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        // Where four pieces are kept, as many as there ever are.
        session.stripMoved(to: 2000)
        controller.scrollStrip(to: 2000, animated: false)
        let content = try await waitForPieces(controller, "white")
        let view = try XCTUnwrap(controller.currentStripView)
        XCTAssertEqual(view.pieces.count, 4)

        /// The page is on `tone`, and nowhere on any other paper.
        func expect(_ tone: Tone, _ what: String) async throws {
            let offset = try XCTUnwrap(view.content).offset
            let kept = content.layout.piecesKept(at: offset)
            let isPrinted = await eventually(within: 30) {
                Set(view.pieces.keys) == Set(kept)
                    && view.pieces.values.allSatisfy { $0.shownTone == tone && !$0.isLoading }
            }
            XCTAssertTrue(isPrinted, "\(what): \(view.pieces.mapValues { $0.shownTone?.level ?? -1 })")
            for paper in onEveryPaper(content) {
                let held = (0..<content.layout.pieceCount).filter {
                    pipeline.cached(paper.request(forPiece: $0)) != nil
                }
                XCTAssertTrue(held.allSatisfy { paper.tone == tone && kept.contains($0) },
                              "\(what): \(held) on level \(paper.tone.level)")
            }
            for (index, piece) in view.pieces {
                let height = (CGFloat(index) + 0.5) / CGFloat(content.layout.pieceCount)
                let ink = Int((Self.grey(at: height) * 255).rounded())
                XCTAssertEqual(try XCTUnwrap(gray(of: piece.displayedImage, atRow: 0.5)),
                               CGFloat(tone.tables.red[ink]) / 255, accuracy: 0.03, "\(what), piece \(index)")
            }
        }
        /// What is on screen now must be so all the time.
        func watch(_ change: () async throws -> Void) async throws -> [Bool] {
            var given: [Bool] = []
            let watches = try view.pieces.values.map { piece in
                try XCTUnwrap(piece.subviews.compactMap { $0 as? UIImageView }.first)
                    .observe(\.image, options: [.new]) { canvas, _ in
                        MainActor.assumeIsolated { given.append(canvas.image != nil) }
                    }
            }
            defer { for watch in watches { watch.invalidate() } }
            try await change()
            return given
        }
        func assertRoom(_ what: String) async {
            // The asks go out, and then nothing that comes back can be shown.
            for _ in 0..<8 {
                await settle(0.02)
                block(for: 0.25)
                let held = pixelsHeld(onEveryPaper(content), by: view)
                XCTAssertLessThanOrEqual(held, limit, what)
                XCTAssertGreaterThan(held, 1206 * 2622, what)
            }
        }

        let before = view.pieces.compactMapValues(\.displayedImage)
        let given = try await watch {
            session.setPaper(.night)
            XCTAssertTrue(view.showsPicture)
            for (index, piece) in view.pieces {
                XCTAssertIdentical(piece.displayedImage, before[index], "piece \(index) went at once")
            }
            await assertRoom("at rest")
            try await expect(.night, "at rest")
        }
        XCTAssertEqual(given, [true, true, true, true], "a piece was blank, or drawn more than once")

        // Called back while the first piece is being printed.
        let atNight = view.pieces.compactMapValues(\.displayedImage)
        session.setPaper(.cream)
        session.setPaper(.night)
        try await expect(.night, "back again")
        for (index, piece) in view.pieces {
            XCTAssertIdentical(piece.displayedImage, atNight[index], "piece \(index) was printed again")
        }

        // Three steps at once take all the room there is as they slide: the
        // paper changes in the middle of them, or is still being put on.
        for (isPaperFirst, paper, tone, last) in [(false, ReaderPaper.cream, Tone.cream, Tone.night),
                                                  (true, .white, .white, .cream)] {
            let what = isPaperFirst ? "before a step" : "during a step"
            session.stripMoved(to: 2972)
            controller.scrollStrip(to: 2972, animated: false)
            try await expect(last, "\(what), at the start")
            if isPaperFirst {
                session.setPaper(paper)
                await settle(0.01)
            }
            for _ in 0..<3 { session.turn(.previous) }
            XCTAssertNotNil(view.scrollView.layer.animationKeys(), "\(what): it does not slide")
            XCTAssertEqual(view.offset, 743, what)
            if !isPaperFirst { session.setPaper(paper) }
            XCTAssertEqual(view.pieces.keys.sorted(), [0, 1, 2, 3, 4], what)

            // The step is not over before the main thread hears of it, so all
            // that was asked for comes in while it slides.
            await settle(0.02)
            var printed = content
            printed.tone = tone
            let end = Date().addingTimeInterval(20)
            while (0..<3).contains(where: { pipeline.cached(printed.request(forPiece: $0)) == nil }),
                  Date() < end { block(for: 0.05) }
            block(for: 1)
            let held = pixelsHeld(onEveryPaper(content), by: view)
            XCTAssertLessThanOrEqual(held, limit, what)
            XCTAssertGreaterThan(held, limit * 0.9, "\(what): there was room for one more")
            await assertRoom(what)
            try await expect(tone, what)
        }
        XCTAssertEqual(pages.asks(for: Self.name(0)), 1, "the page was fetched again")
        XCTAssertEqual(session.counterText, "1 / 2")
    }

    /// A finger takes a step over, before its end could go on with the paper
    /// that changed on the way: the pieces it has get it all the same.
    func testThePaperIsPutOnUnderAFingerThatStopsAStep() async throws {
        pages[Self.name(0)] = Self.drawing(Self.strip)
        for isPaperFirst in [false, true] {
            let what = isPaperFirst ? "before the step" : "during the step"
            prefs.paper = .white
            let (session, controller) = try await open([Self.strip, Self.plain], as: what)
            let window = UIWindow(frame: CGRect(origin: .zero, size: Self.phone))
            window.rootViewController = controller
            window.isHidden = false
            defer { window.isHidden = true }
            window.layoutIfNeeded()
            let content = try await waitForPieces(controller, what)
            let view = try XCTUnwrap(controller.currentStripView)
            let scroll = view.scrollView

            if isPaperFirst { session.setPaper(.night) }
            session.turn(.next)
            XCTAssertNotNil(scroll.layer.animationKeys(), "\(what): it does not slide")
            if !isPaperFirst { session.setPaper(.night) }
            try pretend(scroll, dragging: true) {
                view.scrollViewWillBeginDragging(scroll)
                scroll.contentOffset.y = 300
                view.scrollViewDidEndDragging(scroll, willDecelerate: false)
            }
            XCTAssertNil(scroll.layer.animationKeys(), "\(what): it still slides")
            XCTAssertEqual(position(controller), 300, what)
            // The same as on the way: nothing else makes it look again.
            XCTAssertEqual(content.layout.piecesKept(at: 300), 0..<3)

            let isPrinted = await eventually(within: 20) {
                view.pieces.keys.sorted() == [0, 1, 2]
                    && view.pieces.values.allSatisfy { $0.shownTone == .night && !$0.isLoading }
            }
            XCTAssertTrue(isPrinted, "\(what): \(view.pieces.mapValues { $0.shownTone?.level ?? -1 })")
            closeAll()
        }
    }

    /// The pieces ahead wait on the reader's paper, and those of the paper
    /// before are let go of, also of a page nobody is on.
    func testLongPagesNearbyWaitOnThePaper() async throws {
        for page in [0, 2] { pages[Self.name(page)] = Self.drawing(Self.plain) }
        for page in [1, 3] { pages[Self.name(page)] = Self.drawing(Self.strip) }
        prefs.paper = .night
        let (session, _) = try await open([Self.plain, Self.strip, Self.plain, Self.strip])
        func held(_ page: Int, on tone: Tone) throws -> [Int] {
            let s = try XCTUnwrap(session.work).spreadOf(page)
            var strip = try XCTUnwrap(session.stripContent(ofSpread: s))
            strip.tone = tone
            return (0..<strip.layout.pieceCount).filter {
                pipeline.cached(strip.request(forPiece: $0)) != nil
            }
        }
        for (paper, tone, last) in [(ReaderPaper.night, Tone.night, Tone.white), (.cream, .cream, .night)] {
            session.setPaper(paper)
            // The one beside this page a screen further than the other.
            let isReady = await eventually(within: 20) {
                (try? held(1, on: tone)) == [0, 1, 2] && (try? held(3, on: tone)) == [0, 1]
            }
            let next = try held(1, on: tone), later = try held(3, on: tone)
            XCTAssertTrue(isReady, "\(paper): \(next), \(later)")
            for page in [1, 3] { XCTAssertEqual(try held(page, on: last), [], "\(paper): page \(page)") }
        }
    }

    // MARK: - Pages that do not load

    /// The JPEG cut off where its picture begins: its type and size can be
    /// read, and nothing else.
    private static func withoutPicture(_ jpeg: Data) throws -> Data {
        let start = try XCTUnwrap(jpeg.range(of: Data([0xFF, 0xDA])), "no scan").lowerBound
        return jpeg[..<start] + Data([0xFF, 0xD9])
    }

    private func value(_ controller: ReaderPagerController) -> String {
        controller.pagerScrollView.accessibilityValue ?? ""
    }

    /// The one piece that says what is wrong, its words and button all on
    /// screen.
    private func telling(_ controller: ReaderPagerController,
                         _ what: String) throws -> PageImageView {
        controller.view.layoutIfNeeded()
        let view = try XCTUnwrap(controller.currentStripView, what)
        let telling = view.pieces.values.filter { $0.tellsFailure && $0.isShowingFailure }
        XCTAssertEqual(telling.count, 1, what)
        let piece = try XCTUnwrap(telling.first, what)
        piece.layoutIfNeeded()
        for part in [piece.failureNumber, piece.failureMessage, piece.retryButton] as [UIView] {
            let frame = part.convert(part.bounds, to: controller.view)
            XCTAssertTrue(controller.view.bounds.contains(frame), "\(what): \(frame)")
        }
        XCTAssertEqual(piece.failureNumber.text, "2", what)
        XCTAssertEqual(piece.retryButton.configuration?.title, "再読み込み", what)
        return piece
    }

    /// The pieces of a long page are one page to the server and to the
    /// reader: two requests, one message, and it reads on past it.
    func testALongPageThatCannotBeOpenedFailsAsOnePage() async throws {
        let name = Self.name(1)
        let words = "2 ページ目 このページは開けません"
        let answers: [(String, Data?, (any Error & Sendable)?)] = [
            ("Gone", nil, APIError.status(404)),
            ("Empty", try Self.withoutPicture(Self.drawing(Self.strip)), nil),
        ]
        for (book, data, error) in answers {
            pages[name] = data
            pages.fail(name, with: error)
            let before = pages.asks(for: name)
            func expectAsks(_ count: Int, _ what: String) async {
                await pipeline.drainBackgroundWorkForTesting()
                XCTAssertEqual(pages.asks(for: name) - before, count, "\(book): \(what)")
            }
            let (session, controller) = try await open([Self.plain, Self.strip, Self.plain], as: book)
            session.turn(.next)
            let isSaid = await eventually(within: 20) { self.value(controller).contains(words) }
            XCTAssertTrue(isSaid, "\(book): \(value(controller))")
            XCTAssertEqual(session.loadState, .ready)
            XCTAssertTrue(value(controller).hasSuffix("0パーセント、\(words)"), value(controller))
            _ = try telling(controller, book)
            await expectAsks(2, "opened")

            for stop in Self.steps {
                session.turn(.next)
                XCTAssertEqual(position(controller), stop)
                // The next piece finds out for itself; nobody hears of that.
                let isSaid = await eventually { self.value(controller).hasSuffix("パーセント、\(words)") }
                XCTAssertTrue(isSaid, "\(book) at \(stop): \(value(controller))")
                _ = try telling(controller, "\(book) at \(stop)")
            }
            await expectAsks(2, "stepped down")
            session.turn(.next)
            XCTAssertEqual(session.counterText, "3 / 3")
            XCTAssertFalse(value(controller).contains(words))
            session.turn(.previous)
            let isBack = await eventually { self.value(controller).contains(words) }
            XCTAssertTrue(isBack, value(controller))
            await expectAsks(2, "turned back to")

            // 再読み込み: one request each time, whatever comes of it.
            try telling(controller, book).retryButton.sendActions(for: .primaryActionTriggered)
            XCTAssertFalse(value(controller).contains(words), "said while it loads again")
            let isSaidAgain = await eventually { self.value(controller).contains(words) }
            XCTAssertTrue(isSaidAgain, value(controller))
            await expectAsks(3, "asked for again")

            pages.fail(name, with: nil)
            pages[name] = Self.drawing(Self.strip)
            try telling(controller, book).retryButton.sendActions(for: .primaryActionTriggered)
            let isShown = await eventually(within: 20) {
                controller.currentStripView?.showsPicture == true
            }
            XCTAssertTrue(isShown, "\(book): the mended page is not shown")
            XCTAssertTrue(value(controller).hasSuffix("86パーセント"), value(controller))
            XCTAssertEqual(position(controller), 5156)
            await expectAsks(4, "mended")
            closeAll()
        }
    }

    /// Out of reach for a moment: other words, and it comes by itself.
    func testALongPageOutOfReachLoadsWhenTheServerIsBack() async throws {
        let name = Self.name(1)
        let words = "2 ページ目 このページは読み込めませんでした"
        pages.fail(name, with: URLError(.notConnectedToInternet))
        let (session, controller) = try await open([Self.plain, Self.strip, Self.plain])
        session.turn(.next)
        let isSaid = await eventually { self.value(controller).hasSuffix("0パーセント、\(words)") }
        XCTAssertTrue(isSaid, value(controller))
        _ = try telling(controller, "out of reach")

        pages.fail(name, with: nil)
        pages[name] = Self.drawing(Self.strip)
        ImageRetry.shared.networkReturned()
        let isShown = await eventually(within: 20) {
            controller.currentStripView?.showsPicture == true
        }
        XCTAssertTrue(isShown)
        XCTAssertFalse(value(controller).contains(words), value(controller))
    }

    /// One piece of a page fails for good while another can be drawn: the
    /// page has failed, so the count must not start over with each piece.
    func testAPieceThatDecodesDoesNotMakeUpForOneThatDoesNot() async throws {
        pages[Self.name(0)] = Self.drawing(Self.strip)
        let url = StubURLProtocol.api().pageURL(folder: "Book", name: Self.name(0), original: false)
        func load(_ index: Int, width: Int) async throws {
            _ = try await pipeline.image(ImageRequest(
                url: url, target: .piece(.init(index: index, count: 7), width: width)))
        }
        for round in 1...4 {
            do {
                // There is no eighth of seven.
                try await load(7, width: 100)
                XCTFail("round \(round): drawn")
            } catch {
                XCTAssertEqual(error as? ImagePipelineError, .decodeFailed, "round \(round)")
            }
            XCTAssertEqual(pipeline.allowsSecondAsk(for: url), round == 1, "round \(round)")
            // The bytes are on the device by then.
            await pipeline.drainBackgroundWorkForTesting()
            // Wider each time, or it would come from memory.
            try await load(0, width: 100 + round)
        }
        XCTAssertEqual(pages.asks(for: Self.name(0)), 2)
    }

    // MARK: - Steps

    func testStepsThenTurns() async throws {
        let (session, controller) = try await open([Self.plain, Self.strip, Self.plain])
        session.turn(.next)
        XCTAssertEqual(session.counterText, "2 / 3")
        XCTAssertEqual(position(controller), 0)
        session.toggleChrome()
        XCTAssertTrue(session.chromeVisible)
        for stop in Self.steps {
            session.turn(.next)
            XCTAssertEqual(position(controller), stop)
            XCTAssertEqual(session.counterText, "2 / 3")
            XCTAssertFalse(session.chromeVisible)
            XCTAssertTrue(session.barsVisible, "the bars go once the page lies still")
        }
        session.turn(.next)
        XCTAssertEqual(session.counterText, "3 / 3")
        XCTAssertNil(position(controller))

        session.turn(.previous)
        XCTAssertEqual(session.counterText, "2 / 3")
        XCTAssertEqual(position(controller), 5156)
        for stop in Self.steps.dropLast().reversed() + [0] {
            session.turn(.previous)
            XCTAssertEqual(position(controller), stop)
            XCTAssertEqual(session.counterText, "2 / 3")
        }
        session.turn(.previous)
        XCTAssertEqual(session.counterText, "1 / 3")

        // As the last page: the end is said once all of it has been read.
        let (last, _) = try await open([Self.plain, Self.strip], as: "Ends")
        last.turn(.next)
        for _ in Self.steps { last.turn(.next) }
        XCTAssertFalse(last.endReached)
        last.turn(.next)
        XCTAssertTrue(last.endReached)
        XCTAssertEqual(last.counterText, "2 / 2")
        last.turn(.previous)
        XCTAssertFalse(last.endReached)
    }

    /// Home and End go to the ends of a strip that is already being read; a
    /// jump lands at a page's top.
    func testJumpsLandOnTheEndsOfAStrip() async throws {
        let (session, controller) = try await open([Self.strip, Self.plain, Self.strip])
        session.turn(.next)
        session.goToChapterStart()
        XCTAssertEqual(position(controller), 0)
        session.goToChapterEnd()
        XCTAssertEqual(session.counterText, "3 / 3")
        XCTAssertEqual(position(controller), 5156)
        session.goTo(page: 0, animated: false)
        XCTAssertEqual(position(controller), 0)
    }

    /// A strip that was left halfway down is entered from its end, or its
    /// top — and is seen there from the start of the way back, not only once
    /// it has arrived.
    func testAStripWaitsWhereItWillBeEntered() async throws {
        for animated in [false, true] {
            let (session, controller) = try await open([Self.plain, Self.strip, Self.plain],
                                                       as: "Left \(animated)")
            session.goTo(page: 1, animated: false)
            session.turn(.next)
            session.turn(.next)
            XCTAssertEqual(position(controller), 1486)
            // Without a window even an animated turn is instant, as with
            // Reduce Motion.
            session.goTo(page: 2, animated: animated)
            XCTAssertEqual(session.counterText, "3 / 3")
            XCTAssertEqual(controller.spreadViews[1]?.stripView?.offset, 5156, "\(animated)")
        }

        // The End key slides there.
        let (session, controller) = try await open([Self.plain, Self.strip], as: "End")
        let window = UIWindow(frame: CGRect(origin: .zero, size: Self.phone))
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        XCTAssertEqual(controller.spreadViews[1]?.stripView?.offset, 0)
        session.goToChapterEnd()
        XCTAssertTrue(controller.isMoving, "it did not slide")
        XCTAssertEqual(controller.spreadViews[1]?.stripView?.offset, 5156)
        let hasLanded = await eventually { !controller.isMoving }
        XCTAssertTrue(hasLanded)
        XCTAssertEqual(position(controller), 5156)
    }

    /// A finger that takes the page halfway to the next one and back again
    /// finds the strip as it was.
    func testATurnTakenBackKeepsThePlace() async throws {
        let (session, controller) = try await open([Self.plain, Self.strip, Self.plain])
        session.goTo(page: 1, animated: false)
        session.turn(.next)
        session.engineDidChangeSpread(2, userInitiated: true)
        XCTAssertEqual(session.counterText, "3 / 3")
        session.engineDidChangeSpread(1, userInitiated: true)
        session.engineDidSettle(on: 1)
        XCTAssertEqual(session.strips.offset(ofPage: 1), 743)
        XCTAssertEqual(position(controller), 743)

        // Once it has come to rest there, it is entered from its end.
        session.goTo(page: 2, animated: false)
        session.turn(.previous)
        XCTAssertEqual(position(controller), 5156)
    }

    /// A finger may still go back to every page left since the pages last lay
    /// still. What was on screen there is on screen again, though the first
    /// and the last step are elsewhere once the margins or the screen change.
    func testPagesLeftInATurnKeepTheirPlace() throws {
        let screen = CGSize(width: 390, height: 844)
        let margins = PageMargins(left: 0.05, top: 0.1, right: 0.05, bottom: 0.1)
        let changes: [(String, (LongStripReading) -> Void)] = [
            ("margins", {
                $0.marginsWillChange()
                $0.cut = { _ in nil }
            }),
            ("screen", { $0.screen = CGSize(width: 390, height: 700) }),
        ]
        for (what, change) in changes {
            let strips = LongStripReading()
            strips.screen = screen
            strips.cut = { _ in margins }
            for page in 0...4 { strips.learn(aspectRatio: 0.1, ofPage: page) }
            // Page 4 is left at its first step, 3 at its last, 2 on the way.
            strips.open(at: 4, place: .start)
            strips.turn(to: 3, place: .end)
            strips.turn(to: 2, place: .end)
            strips.move(to: 900)
            strips.turn(to: 1, place: .end)
            func tops() throws -> [Double] {
                try (1...4).map { page in
                    let strip = try XCTUnwrap(strips.layout(ofPage: page), what)
                    let top = strip.depthOnPage(atOffset: try XCTUnwrap(strips.offset(ofPage: page), what))
                    XCTAssertEqual(try XCTUnwrap(strips.depthOnPage(ofPage: page), what), top,
                                   accuracy: 1e-9, "\(what), page \(page)")
                    return top
                }
            }
            let before = try tops()
            XCTAssertEqual(before[3], 0.1, accuracy: 1e-9, what)
            change(strips)
            for (page, (old, new)) in zip(1..., zip(before, try tops())) {
                XCTAssertEqual(new, old, accuracy: 1e-9, "\(what), page \(page)")
            }
            XCTAssertNil(strips.depthOnPage(ofPage: 0), what)

            // The finger goes back there.
            for page in [2, 3, 4] {
                strips.turn(to: page, place: .start)
                XCTAssertEqual(try XCTUnwrap(strips.depthOnPage), before[page - 1],
                               accuracy: 1e-9, "\(what), back on page \(page)")
            }
            strips.settle()
            XCTAssertNil(strips.depthOnPage(ofPage: 3), what)
        }
    }

    // MARK: - Other devices

    /// Another device read `path` on to `page`.
    private func readElsewhere(_ page: Int, of total: Int, at ts: Int, in path: String = "Book") {
        progress.mergeRemote(path: path, page: page, total: total, ts: ts)
    }

    private static let twoStrips = [plain, strip, plain, strip, plain]

    /// Whoever has gone further down a long page, or back up, is reading: the
    /// page does not go away under them, they are only told.
    func testStepsKeepTheReaderWhereItIs() async throws {
        let moves: [(String, @MainActor (ReaderSession) -> Void)] = [
            ("a step down", { $0.turn(.next) }),
            ("a step up", { $0.turn(.previous) }),
            ("a finger", { $0.stripMoved(to: 3100) }),
        ]
        for (name, move) in moves {
            readElsewhere(1, of: 5, at: 1000, in: name)
            depths.keep(0.5, leaf: name, page: Self.name(1))
            let (session, controller) = try await open(Self.twoStrips, as: name)
            XCTAssertEqual(position(controller), 3015, name)
            move(session)
            let depth = session.strips.depth
            readElsewhere(3, of: 5, at: 2000, in: name)
            XCTAssertEqual(session.counterText, "2 / 5", name)
            XCTAssertEqual(session.strips.depth, depth, name)
            XCTAssertEqual(session.elsewhere?.text, "別の端末の続き: \(name) 4ページへ", name)
            XCTAssertNil(session.wayBack, name)
            closeAll()
        }

        // Home and End, at the end of the chapter they lead to.
        for (name, page, key, end) in Self.endKeys {
            readElsewhere(page, of: 3, at: 1000, in: name)
            depths.keep(0.5, leaf: name, page: Self.name(page))
            let (session, controller) = try await open([Self.strip, Self.plain, Self.strip], as: name)
            XCTAssertEqual(position(controller), 3015, name)
            key(session)
            XCTAssertEqual(position(controller), end, name)
            readElsewhere(1, of: 3, at: 2000, in: name)
            XCTAssertEqual(session.counterText, "\(page + 1) / 3", name)
            XCTAssertEqual(position(controller), end, name)
            XCTAssertEqual(session.elsewhere?.text, "別の端末の続き: \(name) 2ページへ", name)
            closeAll()
        }
    }

    /// The page each key leads to in a chapter of three, and where on it.
    private static let endKeys: [(String, Int, @MainActor (ReaderSession) -> Void, CGFloat)] = [
        ("Home", 0, { $0.goToChapterStart() }, 0),
        ("End", 2, { $0.goToChapterEnd() }, 5156),
    ]

    /// Nobody has read on by opening a book halfway down a page, turning the
    /// device or having the page found to be a strip. Nor by pulling at its
    /// top edge.
    func testAnotherDevicesPlaceIsFollowedUntilSomebodyReadsOn() async throws {
        let cases: [(String, @MainActor (ReaderSession, ReaderPagerController) async -> Void)] = [
            ("opened halfway", { _, _ in }),
            ("turned on its side", { session, controller in
                controller.view.frame = CGRect(origin: .zero, size: Self.phoneOnItsSide)
                session.viewportChanged(Self.phoneOnItsSide)
                controller.view.layoutIfNeeded()
            }),
            ("found late", { session, _ in
                session.pageDidLoad(1, aspectRatio: 400.0 / 6000)
                let isFound = await eventually { session.work?.longStrips == [1] }
                XCTAssertTrue(isFound)
            }),
            ("pulled at the top", { session, _ in
                session.strips.open(at: 1, place: .start)
                session.stripMoved(to: -40)
            }),
        ]
        for (name, change) in cases {
            readElsewhere(1, of: 5, at: 1000, in: name)
            depths.keep(0.5, leaf: name, page: Self.name(1))
            let (session, controller) = try await open(Self.twoStrips, as: name,
                                                       known: name != "found late")
            await change(session, controller)
            XCTAssertEqual(session.counterText, "2 / 5", name)
            readElsewhere(3, of: 5, at: 2000, in: name)
            XCTAssertEqual(session.counterText, "4 / 5", name)
            XCTAssertEqual(session.wayBack?.text, "\(name) 2ページへ戻る", name)
            XCTAssertNil(session.elsewhere, name)
            closeAll()
        }

        // Home and End, already there.
        for (name, page, key, end) in Self.endKeys {
            let name = name + " again"
            readElsewhere(page, of: 3, at: 1000, in: name)
            depths.keep(Double(end) / 6030, leaf: name, page: Self.name(page))
            let (session, controller) = try await open([Self.strip, Self.plain, Self.strip], as: name)
            XCTAssertEqual(try XCTUnwrap(position(controller)), end, accuracy: 0.5, name)
            key(session)
            readElsewhere(1, of: 3, at: 2000, in: name)
            XCTAssertEqual(session.counterText, "2 / 3", name)
            closeAll()
        }
    }

    /// Steps are no turns, though: they end neither the way back nor an
    /// offer.
    func testStepsTakeNoOfferAway() async throws {
        readElsewhere(1, of: 5, at: 1000)
        let (session, controller) = try await open(Self.twoStrips)
        session.turn(.next)
        session.turn(.next)
        XCTAssertEqual(position(controller), 1486)
        // The page that is on screen already.
        readElsewhere(1, of: 5, at: 2000)
        XCTAssertEqual(session.counterText, "2 / 5")
        XCTAssertEqual(position(controller), 1486)
        XCTAssertNil(session.elsewhere)
        XCTAssertNil(session.wayBack)

        readElsewhere(3, of: 5, at: 3000)
        session.followElsewhere()
        XCTAssertEqual(session.counterText, "4 / 5")
        XCTAssertEqual(position(controller), 0)
        XCTAssertNil(session.elsewhere)
        XCTAssertEqual(session.wayBack?.text, "Book 2ページへ戻る")
        readElsewhere(4, of: 5, at: 4000)
        for _ in 0..<6 { session.turn(.next) }
        for _ in 0..<4 { session.turn(.previous) }
        XCTAssertEqual(session.counterText, "4 / 5")
        XCTAssertEqual(position(controller), 1486)
        XCTAssertEqual(session.wayBack?.text, "Book 2ページへ戻る")
        XCTAssertEqual(session.elsewhere?.text, "別の端末の続き: Book 5ページへ")
        session.goBack()
        XCTAssertEqual(session.counterText, "2 / 5")
        XCTAssertEqual(position(controller), 0)
        XCTAssertNil(session.wayBack)
    }

    /// Read on past the page of the 札, and only looked at it: the position
    /// stays, and so does how deep that page was read.
    func testALookAtAnOfferKeepsTheDepthOfThePosition() async throws {
        readElsewhere(2, of: 5, at: 1000)
        let (session, controller) = try await open(Self.twoStrips)
        session.turn(.next)
        readElsewhere(1, of: 5, at: 2000)
        XCTAssertEqual(session.elsewhere?.text, "別の端末の続き: Book 2ページへ")
        session.turn(.next)
        session.flush()
        XCTAssertEqual(progress.entries["Book"]?.page, 3)
        let depth = try XCTUnwrap(depths.depth(leaf: "Book", page: Self.name(3)))
        XCTAssertGreaterThan(depth, 0)

        session.followElsewhere()
        XCTAssertEqual(session.counterText, "2 / 5")
        XCTAssertEqual(position(controller), 0)
        session.turn(.next)
        XCTAssertEqual(session.counterText, "2 / 5", "a step")
        session.close()
        XCTAssertEqual(progress.entries["Book"]?.page, 3)
        XCTAssertEqual(depths.depth(leaf: "Book", page: Self.name(3)), depth)
    }

    /// The same page under another number is no turn either.
    func testFindingAStripTakesNoOfferAway() async throws {
        prefs.landscapeSpread = true
        let sizes = Array(repeating: Self.plain, count: 8)
        let (session, _) = try await open(sizes, on: Self.phoneOnItsSide, known: false)
        readElsewhere(4, of: 8, at: 1000)
        XCTAssertEqual(session.work?.spreads[session.currentSpread], [4, 5])
        readElsewhere(0, of: 8, at: 2000)
        XCTAssertNotNil(session.elsewhere)
        XCTAssertEqual(session.wayBack?.text, "Book 1ページへ戻る")

        XCTAssertEqual(session.currentSpread, 2)
        session.pageDidLoad(1, aspectRatio: 400.0 / 6000)
        let isSplit = await eventually { session.currentSpread == 3 }
        XCTAssertTrue(isSplit)
        XCTAssertEqual(session.work?.spreads[session.currentSpread], [4, 5])
        session.engineWillBeginDragging()
        XCTAssertNotNil(session.wayBack, "taken for a turn onwards")
        // The ninth turn ends an offer.
        for turn in 1...8 {
            session.turn(turn.isMultiple(of: 2) ? .next : .previous)
            XCTAssertNotNil(session.elsewhere, "after \(turn) turns")
        }
        session.turn(.previous)
        XCTAssertNil(session.elsewhere)
    }

    /// Hidden while it is read halfway down a strip: it closes, and goes on
    /// from there once it is shown again.
    func testAHiddenBookClosesInTheMiddleOfAStrip() async throws {
        let sizes = [Self.plain, Self.strip, Self.plain]
        let model = AppModel(visibilityCache: root.appendingPathComponent("visibility"))
        model.openReader = .solo(path: "Book", fromStart: false)
        let (session, controller) = try await open(sizes)
        for _ in 0..<3 { session.turn(.next) }
        XCTAssertEqual(position(controller), 1486)
        model.visibility.testApply(owner: "o1", revision: 1, roots: ["Book"])
        XCTAssertNil(model.openReader)

        // What the reader's screen does as it goes.
        closeAll()
        XCTAssertEqual(progress.entries["Book"]?.page, 1)
        let (again, pager) = try await open(sizes)
        XCTAssertEqual(again.counterText, "2 / 3")
        XCTAssertEqual(position(pager), 1486)
    }

    // MARK: - Touches

    private final class Pinch: UIPinchGestureRecognizer {
        var phase = UIGestureRecognizer.State.began
        override var state: UIGestureRecognizer.State {
            get { phase }
            set {}
        }
    }

    /// A finger on the reader, `x` being a share of the width.
    private func finger(_ controller: ReaderPagerController, x: CGFloat, y: CGFloat = 400) -> HandTouch {
        HandTouch(CGPoint(x: controller.view.bounds.width * x, y: y))
    }

    private func land(_ finger: HandTouch, on controller: ReaderPagerController,
                      beside others: HandTouch...) {
        controller.tapRecognizer.touchesBegan([finger], with: HandEvent(Set(others + [finger])))
    }

    private func lift(_ finger: HandTouch, from controller: ReaderPagerController,
                      beside others: HandTouch...) {
        (finger.time, finger.now) = (0.05, .ended)
        controller.tapRecognizer.touchesEnded([finger], with: HandEvent(Set(others + [finger])))
    }

    /// A finger down and up again.
    private func tap(_ controller: ReaderPagerController, x: CGFloat) {
        let finger = finger(controller, x: x)
        land(finger, on: controller)
        lift(finger, from: controller)
    }

    /// A finger has let go of `view`, which glides on.
    private func fling(_ view: LongStripView) {
        view.isGliding = { true }
        view.scrollViewDidEndDragging(view.scrollView, willDecelerate: true)
    }

    func testATapOnAMovingStripOnlyStopsIt() async throws {
        let (session, controller) = try await open([Self.strip, Self.plain])
        let view = try XCTUnwrap(controller.currentStripView)
        fling(view)
        tap(controller, x: 0.15)
        XCTAssertEqual(position(controller), 0)
        XCTAssertEqual(session.counterText, "1 / 2")

        view.isGliding = { false }
        tap(controller, x: 0.15)
        XCTAssertEqual(position(controller), 743)

        // On the last step the page must not turn either.
        while session.stepInStrip(.next) {}
        XCTAssertEqual(position(controller), 5156)
        fling(view)
        tap(controller, x: 0.15)
        XCTAssertEqual(session.counterText, "1 / 2")
        view.isGliding = { false }
        tap(controller, x: 0.15)
        XCTAssertEqual(session.counterText, "2 / 2")
    }

    /// Two thumbs in turn, each landing before the other lifts: a step at
    /// every lift, but for the thumb that stopped the page. UIKit calls the
    /// page decelerating until that one lifts.
    func testDrummingThumbsStepOnceTheStripIsStopped() async throws {
        let (session, controller) = try await open([Self.strip, Self.plain])
        let view = try XCTUnwrap(controller.currentStripView)
        for _ in 0..<2 {
            fling(view)
            let thumbs: [HandTouch] = [380, 460, 380, 460].map { finger(controller, x: 0.15, y: $0) }
            land(thumbs[0], on: controller)
            land(thumbs[1], on: controller, beside: thumbs[0])
            lift(thumbs[0], from: controller, beside: thumbs[1])
            XCTAssertEqual(position(controller), 0, "that one stopped it")
            for next in 2...3 {
                land(thumbs[next], on: controller, beside: thumbs[next - 1])
                lift(thumbs[next - 1], from: controller, beside: thumbs[next])
                XCTAssertEqual(position(controller), Self.steps[next - 2])
            }
            lift(thumbs[3], from: controller)
            XCTAssertEqual(position(controller), Self.steps[2])
            while session.stepInStrip(.previous) {}
        }
        XCTAssertEqual(session.counterText, "1 / 2")
    }

    /// The thumb that stopped the page lifts last: the one beside it still
    /// taps.
    func testAThumbBesideTheOneThatStoppedTheStripTaps() async throws {
        let (_, controller) = try await open([Self.strip, Self.plain])
        fling(try XCTUnwrap(controller.currentStripView))
        let holding = finger(controller, x: 0.15, y: 380)
        let tapping = finger(controller, x: 0.15, y: 460)
        land(holding, on: controller)
        land(tapping, on: controller, beside: holding)
        lift(tapping, from: controller, beside: holding)
        XCTAssertEqual(position(controller), 743)
        lift(holding, from: controller)
        XCTAssertEqual(position(controller), 743)
    }

    /// The page follows a finger that slips as it taps, 10 pt behind it. That
    /// is no drag yet: the tap decides about the controls, either way.
    func testATapThatSlipsStillTogglesTheControls() async throws {
        let (session, controller) = try await open([Self.strip, Self.plain])
        let view = try XCTUnwrap(controller.currentStripView)
        let scroll = view.scrollView
        /// A finger in the middle that goes `slip` pt down the page. Whether
        /// the controls show as it lifts, and once the page lies still.
        func touch(slip: CGFloat) throws -> [Bool] {
            let finger = finger(controller, x: 0.5)
            var shown: [Bool] = []
            land(finger, on: controller)
            try steer(scroll.panGestureRecognizer, at: CGPoint(x: finger.point.x, y: finger.point.y - slip)) {
                try pretend(scroll, dragging: true) {
                    view.scrollViewWillBeginDragging(scroll)
                    finger.point.y -= slip
                    scroll.contentOffset.y += slip - 10
                    shown.append(session.chromeVisible)
                    lift(finger, from: controller)
                    var target = CGPoint(x: 0, y: view.offset + 30)
                    view.scrollViewWillEndDragging(scroll, withVelocity: CGPoint(x: 0, y: 0.06),
                                                   targetContentOffset: &target)
                    view.scrollViewDidEndDragging(scroll, willDecelerate: target.y != view.offset)
                    shown.append(session.chromeVisible)
                    // The last of it comes in after the finger has gone.
                    controller.tapRecognizer.reset()
                    scroll.contentOffset.y = target.y + 0.5
                }
            }
            return shown + [session.chromeVisible]
        }

        XCTAssertTrue(session.chromeVisible)
        XCTAssertEqual(try touch(slip: 17), [true, false, false])
        XCTAssertEqual(try touch(slip: 17), [false, true, true])
        // Past what a tap may move the page: a drag hides them, and its end
        // does not bring them back.
        XCTAssertEqual(try touch(slip: 19), [false, false, false])
    }

    /// A finger has the page, and another taps: the page goes where the tap
    /// sends it, not back to where the finger has it.
    func testAStepTakesThePageFromAFinger() async throws {
        let (_, controller) = try await open([Self.strip, Self.plain])
        let view = try XCTUnwrap(controller.currentStripView)
        let holding = finger(controller, x: 0.5, y: 200)
        let tapping = finger(controller, x: 0.15)
        var isPanning: [Bool] = []
        let enable: @convention(block) (AnyObject, Bool) -> Void = { _, isOn in isPanning.append(isOn) }
        let setter = #selector(setter: UIGestureRecognizer.isEnabled)
        land(holding, on: controller)
        land(tapping, on: controller, beside: holding)
        try pretend(view.scrollView, dragging: true) {
            try pretend(view.scrollView.panGestureRecognizer, [(setter, enable)]) {
                lift(tapping, from: controller, beside: holding)
            }
        }
        XCTAssertEqual(position(controller), 743)
        XCTAssertEqual(isPanning, [false, true], "the finger still has it")
    }

    /// Home and End reach a page that still glides, and stop it there.
    func testHomeAndEndStopAGlide() async throws {
        for (name, page, key, end) in Self.endKeys {
            depths.keep(0.5, leaf: name, page: Self.name(page))
            readElsewhere(page, of: 3, at: 1000, in: name)
            let (session, controller) = try await open([Self.strip, Self.plain, Self.strip], as: name)
            let view = try XCTUnwrap(controller.currentStripView)
            XCTAssertEqual(position(controller), 3015, name)
            var stops: [CGFloat] = []
            let stop: @convention(block) (AnyObject, CGPoint, Bool) -> Void = { _, place, _ in
                stops.append(place.y)
            }
            try pretend(view.scrollView, [(#selector(UIScrollView.setContentOffset(_:animated:)), stop)]) {
                try pretend(view.scrollView, decelerating: true) { key(session) }
            }
            XCTAssertEqual(stops.first, 3015, "\(name): it was not stopped")
            XCTAssertEqual(position(controller), end, name)
            XCTAssertEqual(session.strips.offset(ofPage: page), end, name)
            closeAll()
        }
    }

    /// UIKit takes a finger that slips a little as it taps for a drag, and
    /// one that stopped the page, and tells of both only as they lift. The
    /// step has set out by then, and goes on.
    func testAStepOutlastsTheFingersThatLift() async throws {
        let (_, controller) = try await open([Self.strip, Self.plain])
        let window = UIWindow(frame: CGRect(origin: .zero, size: Self.phone))
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        let view = try XCTUnwrap(controller.currentStripView)
        /// A drag that begins and ends here. Where the page goes on to when
        /// the finger's speed is good for `further` points.
        func drag(further: CGFloat) -> CGFloat {
            view.scrollViewWillBeginDragging(view.scrollView)
            var target = CGPoint(x: 0, y: view.offset + further)
            view.scrollViewWillEndDragging(view.scrollView, withVelocity: CGPoint(x: 0, y: further / 500),
                                           targetContentOffset: &target)
            view.scrollViewDidEndDragging(view.scrollView, willDecelerate: true)
            return target.y
        }

        tap(controller, x: 0.15)
        XCTAssertEqual(drag(further: 70), 743)
        XCTAssertEqual(view.offset, 743)
        XCTAssertNotNil(view.scrollView.layer.animationKeys(), "the step was cut short")

        fling(view)
        let holding = finger(controller, x: 0.15, y: 380)
        let tapping = finger(controller, x: 0.15, y: 460)
        land(holding, on: controller)
        land(tapping, on: controller, beside: holding)
        lift(tapping, from: controller, beside: holding)
        lift(holding, from: controller)
        XCTAssertEqual(drag(further: 70), 1486)
        XCTAssertEqual(view.offset, 1486)
        XCTAssertNotNil(view.scrollView.layer.animationKeys(), "the step was cut short")

        // A finger that is there takes the page over, and flings it.
        controller.tapRecognizer.reset()
        land(finger(controller, x: 0.5), on: controller)
        XCTAssertEqual(drag(further: 900), view.offset + 900)
        XCTAssertNil(view.scrollView.layer.animationKeys(), "the step went on under the finger")
    }

    /// A flick up or down can be over before the page has moved: only its
    /// speed tells it from a tap. A tap beside it counts.
    func testAShortFlickOnAStripIsNoTap() async throws {
        let (_, controller) = try await open([Self.strip, Self.plain])
        let pan = try XCTUnwrap(controller.currentStripView).scrollView.panGestureRecognizer
        let own = finger(controller, x: 0.15)
        try steer(pan, at: own.point, velocity: CGPoint(x: 0, y: -600)) {
            land(own, on: controller)
            lift(own, from: controller)
            XCTAssertEqual(position(controller), 0)

            let other = finger(controller, x: 0.15, y: 600)
            land(other, on: controller)
            lift(other, from: controller)
            XCTAssertEqual(position(controller), 743)
        }
    }

    func testALongStripIsNotMagnified() async throws {
        let (session, controller) = try await open([Self.strip, Self.plain])
        XCTAssertEqual(controller.zoomScrollView.maximumZoomScale, 1)
        session.turn(.next)
        XCTAssertEqual(position(controller), 743)

        let chrome = session.chromeVisible
        tap(controller, x: 0.5)
        XCTAssertEqual(session.chromeVisible, !chrome)
        XCTAssertEqual(position(controller), 743)

        let pinch = Pinch()
        controller.handleOverviewPinch(pinch)
        pinch.phase = .changed
        pinch.scale = 0.61
        controller.handleOverviewPinch(pinch)
        XCTAssertFalse(session.overviewPresented)
        pinch.scale = 0.6
        controller.handleOverviewPinch(pinch)
        XCTAssertTrue(session.overviewPresented)
        session.overviewPresented = false

        session.goTo(page: 1, animated: false)
        XCTAssertEqual(controller.zoomScrollView.maximumZoomScale, 4)
        session.goTo(page: 0, animated: false)
        XCTAssertEqual(controller.zoomScrollView.maximumZoomScale, 1)
    }

    // MARK: - In the dark

    /// A vigil whose 300 seconds pass when the test says so.
    private func makeVigil(_ clock: ManualClock) -> Vigil {
        Vigil(prefs: prefs, patience: 300, sleep: { try await clock.sleep($0) },
              idleTimer: IdleTimer(isDisabled: { false }, disable: { _ in }))
    }

    private func pass(_ seconds: TimeInterval, on clock: ManualClock) async {
        let isWaiting = await eventually { clock.sleeping == 1 }
        XCTAssertTrue(isWaiting, "\(clock.sleeping) waits")
        clock.advance(by: seconds)
        await settle(0.05)
    }

    /// What ends the dark neither steps down a long page nor stops one that
    /// glides, and its finger is spent until it has left the screen.
    func testWhatEndsTheDarkLeavesALongPageAlone() async throws {
        let clock = ManualClock(), vigil = makeVigil(clock)
        let (session, controller) = try await open([Self.plain, Self.strip, Self.plain], vigil: vigil)
        session.activate()
        session.goTo(page: 1, animated: false)
        let view = try XCTUnwrap(controller.currentStripView)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first)
        let shade = ShadeWindow(in: scene, vigil: vigil)
        defer { shade.isHidden = true }

        /// A finger on whatever lies on top where "next" is. Lifts it.
        func press(y: CGFloat = 400) -> () -> Void {
            let finger = finger(controller, x: 0.15, y: y)
            if shade.hitTest(finger.point, with: nil) === shade {
                shade.touchesBegan([finger], with: nil)
                return { shade.touchesEnded([finger], with: nil) }
            }
            land(finger, on: controller)
            return { self.lift(finger, from: controller) }
        }
        func fallAsleep(_ what: String) async {
            await pass(300, on: clock)
            XCTAssertTrue(vigil.isAsleep, what)
        }
        func expect(_ offset: CGFloat, _ what: String) {
            XCTAssertFalse(vigil.isAsleep, what)
            XCTAssertEqual(position(controller), offset, what)
            XCTAssertEqual(session.counterText, "2 / 3", what)
        }

        await fallAsleep("a tap")
        press()()
        expect(0, "a tap")
        press()()
        expect(743, "the next tap")

        // Another one beside the finger that woke the screen.
        await fallAsleep("two fingers")
        let first = press(), second = press(y: 500)
        expect(743, "two fingers down")
        second()
        expect(743, "one has left")
        press()()
        expect(743, "a tap beside the one that is still down")
        first()
        expect(743, "both have left")
        press()()
        expect(1486, "a tap after them")

        // It glides: the tap after the waking one stops it, the third steps.
        fling(view)
        await fallAsleep("gliding")
        press()()
        expect(1486, "gliding")
        press()()
        expect(1486, "that one stopped it")
        view.isGliding = { false }
        press()()
        expect(2229, "a tap once it lies still")

        func key(_ input: String) throws -> () -> Void {
            let command = try XCTUnwrap(controller.keyCommands?.first {
                $0.input == input && $0.modifierFlags.isEmpty
            })
            return { controller.perform(command.action) }
        }
        let pager = controller.pagerScrollView
        let commands: [(String, () -> Void, CGFloat)] = [
            ("increment", { pager.accessibilityIncrement() }, 2972),
            ("decrement", { pager.accessibilityDecrement() }, 2229),
            ("three fingers", { _ = pager.accessibilityScroll(.right) }, 1486),
            ("left arrow", try key(UIKeyCommand.inputLeftArrow), 2229),
            ("space", try key(" "), 2972),
        ]
        for (name, command, next) in commands {
            await fallAsleep(name)
            let offset = try XCTUnwrap(position(controller)), depth = value(controller)
            command()
            expect(offset, name)
            XCTAssertEqual(value(controller), depth, name)
            command()
            expect(next, "\(name), again")
        }
    }

    /// Whoever moves down a long page is awake, and the wait starts over. The
    /// page that another device turned to comes by itself: nobody is here.
    func testMovingAlongALongPageStartsTheWaitOver() async throws {
        let clock = ManualClock(), vigil = makeVigil(clock)
        readElsewhere(1, of: 5, at: 1000)
        let (session, controller) = try await open(Self.twoStrips, vigil: vigil)
        session.activate()
        XCTAssertEqual(session.counterText, "2 / 5")
        await pass(200, on: clock)
        readElsewhere(3, of: 5, at: 2000)
        XCTAssertEqual(session.counterText, "4 / 5")
        XCTAssertEqual(position(controller), 0)
        await pass(100, on: clock)
        XCTAssertTrue(vigil.isAsleep, "following another device started the wait over")
        vigil.touched()

        let view = try XCTUnwrap(controller.currentStripView)
        let moves: [(String, () -> Void)] = [
            ("a step", { session.turn(.next) }),
            ("a step back", { session.turn(.previous) }),
            ("VoiceOver", { controller.pagerScrollView.accessibilityIncrement() }),
            ("a finger", {
                view.scrollView.contentOffset.y = 3100
                controller.longStripMoved(view)
            }),
        ]
        for (name, move) in moves {
            await pass(200, on: clock)
            let depth = session.strips.depth
            move()
            XCTAssertNotEqual(session.strips.depth, depth, name)
            XCTAssertEqual(session.counterText, "4 / 5", name)
            await pass(299.9, on: clock)
            XCTAssertFalse(vigil.isAsleep, "\(name) did not start the wait over")
            await pass(0.1, on: clock)
            XCTAssertTrue(vigil.isAsleep, name)
            vigil.touched()
        }
    }

    // MARK: - Depth

    func testTheDepthIsKeptPerAccount() async throws {
        let sizes = [Self.plain, Self.strip, Self.plain]
        func reopened(_ sizes: [CGSize], as path: String = "Book",
                      fromStart: Bool = false) async throws -> CGFloat? {
            closeAll()
            return position(try await open(sizes, as: path, fromStart: fromStart).1)
        }
        func readTo1486(_ path: String = "Book") async throws {
            closeAll()
            let (session, controller) = try await open(sizes, as: path, fromStart: true)
            session.turn(.next)
            session.turn(.next)
            session.turn(.next)
            XCTAssertEqual(position(controller), 1486)
        }

        try await readTo1486()
        let again = try await reopened(sizes)
        XCTAssertEqual(opened.last?.0.counterText, "2 / 3")
        XCTAssertEqual(again, 1486)

        // The account changes first and the reader closes after, as on a
        // logout.
        account = "b@b"
        let other = try await reopened(sizes)
        XCTAssertEqual(opened.last?.0.counterText, "2 / 3")
        XCTAssertEqual(other, 0)
        closeAll()
        account = "a@b"
        let own = try await reopened(sizes)
        XCTAssertEqual(own, 1486)

        // Two folders on the server that `String` takes for one.
        let nfc = "\u{30AC}", nfd = "\u{30AB}\u{3099}"
        XCTAssertEqual(nfc, nfd)
        try await readTo1486(nfc)
        progress.record(path: nfd, page: 1, total: 3)
        let sibling = try await reopened(sizes, as: nfd)
        XCTAssertEqual(opened.last?.0.counterText, "2 / 3")
        XCTAssertEqual(sibling, 0)
        let same = try await reopened(sizes, as: nfc)
        XCTAssertEqual(same, 1486)

        // 「最初から読む」, on a book that begins with the strip.
        closeAll()
        let (first, _) = try await open([Self.strip, Self.plain], as: "First")
        first.turn(.next)
        let resumed = try await reopened([Self.strip, Self.plain], as: "First")
        XCTAssertEqual(resumed, 743)
        let fromStart = try await reopened([Self.strip, Self.plain], as: "First", fromStart: true)
        XCTAssertEqual(fromStart, 0)

        // Another page: the note is gone, and the way back enters at the end.
        try await readTo1486()
        XCTAssertEqual(try XCTUnwrap(depths.depth(leaf: "Book", page: Self.name(1))),
                       1486.0 / 6030, accuracy: 1e-6)
        let (session, controller) = try XCTUnwrap(opened.last)
        session.goTo(page: 2, animated: false)
        XCTAssertNil(depths.depth(leaf: "Book", page: Self.name(1)))
        session.turn(.previous)
        XCTAssertEqual(position(controller), 5156)
        closeAll()

        // The newest 30 chapters are kept, one page of each.
        let many = StripDepthStore(defaults: defaults, scope: "unit.test|many")
        for chapter in 1...31 { many.keep(0.5, leaf: "S/\(chapter)", page: "1.jpg") }
        many.keep(0.25, leaf: "S/31", page: "2.jpg")
        XCTAssertNil(many.depth(leaf: "S/1", page: "1.jpg"))
        for chapter in 2...30 {
            XCTAssertEqual(many.depth(leaf: "S/\(chapter)", page: "1.jpg"), 0.5, "\(chapter)")
        }
        XCTAssertNil(many.depth(leaf: "S/31", page: "1.jpg"))
        XCTAssertEqual(many.depth(leaf: "S/31", page: "2.jpg"), 0.25)

        let isDepth = { (key: String) in key.hasPrefix(StripDepthStore.storagePrefix) }
        XCTAssertFalse(defaults.dictionaryRepresentation().keys.filter(isDepth).isEmpty)
        AppModel.wipeUITestState(in: defaults)
        XCTAssertEqual(defaults.dictionaryRepresentation().keys.filter(isDepth), [])
    }

    func testTheDepthIsNotSent() async throws {
        StubURLProtocol.handler = { _ in StubURLProtocol.json([:]) }
        let sync = ProgressSync(api: StubURLProtocol.api())
        sync.sleep = { _ in }
        progress.attach(sync)
        defer { sync.reset() }
        func puts() -> [StubURLProtocol.Rec] {
            StubURLProtocol.requests.filter {
                $0.request.httpMethod == "PUT" && $0.request.url?.path == "/api/v1/reading-positions"
            }
        }

        let (session, controller) = try await open([Self.plain, Self.strip, Self.plain])
        session.turn(.next)
        let isSaved = await eventually { puts().count == 1 }
        XCTAssertTrue(isSaved, "opening the page is a position")
        for _ in 0..<3 { session.turn(.next) }
        XCTAssertEqual(position(controller), 2229)
        // Longer than a save is put off for.
        await settle(0.8)
        session.close()
        await settle(0.3)

        XCTAssertEqual(puts().count, 1)
        let body = try XCTUnwrap(StubURLProtocol.decodedBody(puts().first))
        XCTAssertEqual(Set(body.keys), ["page", "total", "ts"])
        XCTAssertEqual(body["page"] as? Int, 1)
    }

    /// Turning the device keeps the same drawing at the top.
    func testTheDepthSurvivesARotation() async throws {
        prefs.landscapeSpread = false
        let (session, controller) = try await open([Self.strip, Self.plain])
        for _ in 0..<4 { session.turn(.next) }
        let depth = try XCTUnwrap(session.strips.depth)
        for size in [Self.phoneOnItsSide, Self.phone] {
            controller.view.frame = CGRect(origin: .zero, size: size)
            controller.view.layoutIfNeeded()
            session.viewportChanged(size)
            controller.view.layoutIfNeeded()
            XCTAssertEqual(session.strips.depth, depth)
            let height = LongStrip.displayWidth(in: size) * 15
            XCTAssertEqual(try XCTUnwrap(position(controller)), CGFloat(depth) * height,
                           accuracy: 0.34, "\(size)")
        }
        XCTAssertEqual(try XCTUnwrap(position(controller)), 2972, accuracy: 0.001)
    }

    // MARK: - Neighbours

    func testNoNeighboursBesideALongStrip() async throws {
        prefs.landscapeSpread = false
        prefs.landscapePeek = true
        let (session, controller) = try await open(
            [Self.plain, Self.plain, Self.strip, Self.plain], on: Self.phoneOnItsSide)
        let screen = CGRect(origin: .zero, size: Self.phoneOnItsSide)
        func isOnScreen(_ s: Int) throws -> Bool {
            controller.view.layoutIfNeeded()
            let view = try XCTUnwrap(controller.spreadViews[s], "\(s) is not laid out")
            view.layoutIfNeeded()
            return view.hasPage(inside: screen, of: controller.view)
        }

        session.goTo(page: 1, animated: false)
        XCTAssertTrue(try isOnScreen(0), "the ordinary neighbour is shown")
        XCTAssertTrue(try isOnScreen(1))
        XCTAssertFalse(try isOnScreen(2), "a strip is shown beside a page")

        session.goTo(page: 2, animated: false)
        XCTAssertFalse(try isOnScreen(1))
        XCTAssertTrue(try isOnScreen(2))
        XCTAssertFalse(try isOnScreen(3))
        XCTAssertEqual(try XCTUnwrap(controller.currentStripView?.content).layout.width, 480)
        let piece = try XCTUnwrap(controller.currentStripView?.pieces.values.first)
        XCTAssertEqual(piece.convert(piece.bounds, to: controller.view).midX, 437, accuracy: 0.5,
                       "the strip is not in the middle")

        session.goTo(page: 3, animated: false)
        XCTAssertFalse(try isOnScreen(2))
        XCTAssertTrue(try isOnScreen(3))
    }

    /// Beside a strip there is nothing to see, and past it the pages show
    /// their neighbours again.
    func testTheNeighboursComeBackPastALongStrip() async throws {
        prefs.landscapeSpread = false
        prefs.landscapePeek = true
        let screen = CGRect(origin: .zero, size: Self.phoneOnItsSide)
        // Read up to the strip, and opened on it.
        for before in [2, 0] {
            let sizes = Array(repeating: Self.plain, count: before) + [Self.strip]
                + Array(repeating: Self.plain, count: 3)
            let (session, controller) = try await open(sizes, as: "After \(before)",
                                                       on: Self.phoneOnItsSide)
            func seen(from page: Int) -> [Int] {
                session.goTo(page: page, animated: false)
                controller.view.layoutIfNeeded()
                // The page after next lies under a curtain.
                let covered = [controller.leftCurtain, controller.rightCurtain].map {
                    $0.isHidden ? 0 : $0.frame.width
                }
                let open = screen.inset(by: .init(top: 0, left: covered[0],
                                                  bottom: 0, right: covered[1]))
                return controller.spreadViews.filter {
                    $0.value.layoutIfNeeded()
                    return $0.value.hasPage(inside: open, of: controller.view)
                }.keys.sorted()
            }
            let strip = before
            XCTAssertEqual(seen(from: strip), [strip])
            XCTAssertEqual(seen(from: strip + 1), [strip + 1, strip + 2])
            XCTAssertEqual(seen(from: strip + 2), [strip + 1, strip + 2, strip + 3])
        }
    }

    // MARK: - The other screen

    /// The step slides there exactly when it does here.
    func testTheExternalScreenSlidesOnlyIfTheSettingSaysSo() async throws {
        let external = ExternalDisplayStore()
        external.markAccessoryPresented()
        let (session, _) = try await open([Self.strip, Self.plain], external: external)
        for slides in [true, false] {
            prefs.pageTurnAnimation = slides
            let before = try XCTUnwrap(external.presentation?.stripDepth)
            session.turn(.next)
            let now = try XCTUnwrap(external.presentation)
            XCTAssertGreaterThan(now.stripDepth, before)
            XCTAssertEqual(now.slidesToDepth, slides)
            // The finger that tapped had slipped: its end comes after.
            session.stripRested()
            XCTAssertEqual(external.presentation?.slidesToDepth, slides)
            XCTAssertEqual(external.presentation?.stripDepth, now.stripDepth)
        }
        prefs.pageTurnAnimation = true
        session.turn(.next)
        session.stripMoved(to: 3000)
        session.stripRested()
        XCTAssertEqual(external.presentation?.stripDepth, session.strips.depth)
        XCTAssertEqual(external.presentation?.slidesToDepth, false, "a finger is followed")
    }

    // MARK: - Learning late

    /// A regrouping would undo the zoom, so it waits — but not past the zoom,
    /// or the next turn would pass over a page nobody could read.
    func testAStripFoundWhileZoomedIsNotPassedOver() async throws {
        let sizes = [Self.plain, Self.strip, Self.plain, Self.plain]
        for unzooms in [true, false] {
            let (session, controller) = try await open(
                sizes, as: "Zoomed \(unzooms)", on: Self.phoneOnItsSide, known: false)
            controller.zoomScrollView.setZoomScale(2, animated: false)
            XCTAssertTrue(session.isZoomed)
            session.pageDidLoad(1, aspectRatio: 400.0 / 6000)
            await settle(0.1)
            XCTAssertEqual(session.work?.spreads, [[0, 1], [2, 3]])
            XCTAssertTrue(session.isZoomed)
            if unzooms {
                controller.zoomScrollView.setZoomScale(1, animated: false)
                let isSplit = await eventually { session.work?.spreads == [[0], [1], [2, 3]] }
                XCTAssertTrue(isSplit)
                XCTAssertEqual(session.currentIdx, 0)
            }
            // Otherwise it is a key, which turns the page and ends the zoom.
            session.turn(.next)
            XCTAssertEqual(session.counterText, "2 / 4", "\(unzooms)")
            XCTAssertEqual(position(controller), 0, "\(unzooms)")
            XCTAssertFalse(session.isZoomed)
        }

        // The page being read itself: nobody has seen it at a width to read
        // it at, so the turn that finds out shows its top. A pull past the
        // edge ends the zoom before it turns.
        for (screen, name) in [(Self.phoneOnItsSide, "Pair"), (Self.phone, "Alone")] {
            for pulls in [false, true] {
                let what = "\(name), pulls: \(pulls)"
                let (session, controller) = try await open(
                    [Self.strip, Self.plain, Self.plain, Self.plain], as: what, on: screen,
                    known: false)
                controller.zoomScrollView.setZoomScale(2, animated: false)
                session.pageDidLoad(0, aspectRatio: 400.0 / 6000)
                await settle(0.1)
                XCTAssertTrue(session.isZoomed, what)
                XCTAssertNil(position(controller), what)
                if pulls { controller.resetZoom(animated: false) }
                session.turn(.next)
                XCTAssertEqual(session.counterText, "1 / 4", what)
                XCTAssertEqual(position(controller), 0, what)
                XCTAssertFalse(session.isZoomed, what)
                session.turn(.next)
                XCTAssertEqual(session.counterText, "1 / 4", what)
                XCTAssertGreaterThan(try XCTUnwrap(position(controller), what), 0, what)
            }
        }
    }

    /// The server is asked about a volume once for all its chapters, and not
    /// after the book is closed.
    func testClosingTheBookStopsTheQuestions() async throws {
        let parts = ["S/V/1", "S/V/2"].map {
            ["path": $0, "title": $0, "pages": 2] as [String: Any]
        }
        let works = StubURLProtocol.json(["works": [["id": "S", "title": "S", "books": [
            ["path": "S/V", "label": "V", "kind": "volume", "pages": 4, "cover": "", "v": "",
             "added": 1, "parts": parts] as [String: Any]]] as [String: Any]]])
        let facts = StubURLProtocol.json([
            "path": "S/V", "complete": false, "parts": parts,
            "pages": [0, 1, 0, 1].map {
                ["n": Self.name($0), "v": "1", "w": 0, "h": 0] as [String: Any]
            }] as [String: Any])
        // It answers off the main actor.
        StubURLProtocol.handler = { @Sendable request in
            switch request.url?.path {
            case "/api/v1/works": return works
            case "/api/v1/book": return facts
            default: return StubURLProtocol.json([:], status: 404)
            }
        }
        func questions() -> Int { StubURLProtocol.hits(path: "api/v1/book") }
        let api = StubURLProtocol.api()
        let clock = ManualClock()
        let store = BookFactsStore(apiProvider: { api }, scopeProvider: { "unit.test|a@b" },
                                   root: root.appendingPathComponent("facts"),
                                   sleep: { try await clock.sleep($0) })
        let tree = [TreeNode(name: "S", type: "folder", children: [
            TreeNode(name: "V", type: "folder", children: [
                Self.book("1", pages: 2), Self.book("2", pages: 2),
            ]),
        ])]
        let (session, _) = try await open([Self.plain, Self.plain], as: "S/V/1", known: false,
                                          facts: store, tree: tree)
        let isAsked = await eventually { questions() == 2 && clock.sleeping == 1 }
        XCTAssertTrue(isAsked, "\(questions())")

        session.goToNextChapter()
        XCTAssertEqual(session.counterText, "1 / 2")
        XCTAssertEqual(session.work?.chapterInfo(at: session.currentIdx).chapterIdx, 1)
        await settle()
        clock.advance(by: 1)
        let goesOn = await eventually { questions() == 3 && clock.sleeping == 1 }
        XCTAssertTrue(goesOn, "\(questions())")

        session.close()
        let hasStopped = await eventually { clock.sleeping == 0 }
        XCTAssertTrue(hasStopped)
        clock.advance(by: 60)
        await settle()
        XCTAssertEqual(questions(), 3)
    }

    private final class BusyEngine: ReaderEngine {
        var isMoving = true
        var reloads = 0
        func reloadLayout(scrollTo spread: Int) { reloads += 1 }
        func scroll(to spread: Int, animated: Bool) {}
        func resetZoom(animated: Bool) {}
        func pageGeometryChanged() {}
    }

    func testLateFactsKeepThePlace() async throws {
        // The picture itself says so, after the page has been opened.
        progress.record(path: "Book", page: 1, total: 3)
        depths.keep(0.5, leaf: "Book", page: Self.name(1))
        let (session, controller) = try await open([Self.plain, Self.strip, Self.plain], known: false)
        XCTAssertEqual(session.counterText, "2 / 3")
        XCTAssertNil(position(controller))
        pages[Self.name(1)] = Self.drawing(Self.strip)
        let isStrip = await eventually(within: 20) { self.position(controller) != nil }
        XCTAssertTrue(isStrip)
        XCTAssertEqual(session.counterText, "2 / 3")
        XCTAssertEqual(position(controller), 3015)
        XCTAssertEqual(depths.depth(leaf: "Book", page: Self.name(1)), 0.5)
        closeAll()
        pages[Self.name(1)] = nil

        // One of the two pages being read turns out to be a strip.
        prefs.landscapeSpread = true
        let sizes = [Self.plain, Self.strip, Self.plain, Self.plain]
        let (spread, _) = try await open(sizes, as: "Spread", on: Self.phoneOnItsSide, known: false)
        XCTAssertEqual(spread.work?.spreads, [[0, 1], [2, 3]])
        spread.pageDidLoad(1, aspectRatio: 400.0 / 6000)
        let isSplit = await eventually { spread.work?.spreads == [[0], [1], [2, 3]] }
        XCTAssertTrue(isSplit)
        XCTAssertEqual(spread.currentIdx, 0)
        XCTAssertEqual(spread.currentSpread, 0)

        // In the middle of a turn that waits until it is over.
        let (busy, _) = try await open(sizes, as: "Busy", on: Self.phoneOnItsSide, known: false)
        let engine = BusyEngine()
        busy.engine = engine
        busy.pageDidLoad(1, aspectRatio: 400.0 / 6000)
        await settle(0.1)
        XCTAssertEqual(busy.work?.spreads, [[0, 1], [2, 3]])
        XCTAssertEqual(engine.reloads, 0)
        busy.engineDidSettle(on: 0)
        XCTAssertEqual(busy.work?.spreads, [[0], [1], [2, 3]])
        XCTAssertEqual(engine.reloads, 1)
        XCTAssertEqual(busy.currentIdx, 0)
        closeAll()

        // The gutters come while the page is being read.
        let gate = AsyncGate()
        let asked = OSAllocatedUnfairLock(initialState: 0)
        StubURLProtocol.asyncHandler = { request in
            switch request.url?.path {
            case "/api/v1/works":
                return StubURLProtocol.json(["works": [["id": "Cuts", "title": "Cuts", "books": [
                    ["path": "Cuts", "label": "Cuts", "kind": "volume", "pages": 3,
                     "cover": "", "v": "", "added": 1] as [String: Any]]] as [String: Any]]])
            case "/api/v1/book":
                let isFirst = asked.withLock { count in
                    count += 1
                    return count == 1
                }
                if !isFirst { await gate.wait() }
                let cuts = isFirst ? [] : (0..<10).map { Double(580 + $0 * 600) / 6000 }
                return StubURLProtocol.json([
                    "path": "Cuts", "complete": !isFirst,
                    "parts": [["path": "Cuts", "title": "Cuts", "pages": 3] as [String: Any]],
                    "pages": (0..<3).map { page in
                        ["n": String(format: "p%02d.jpg", page), "v": "1",
                         "w": page == 1 ? 400 : 80, "h": page == 1 ? 6000 : 120,
                         "cuts": page == 1 ? cuts : []] as [String: Any]
                    }] as [String: Any])
            default:
                return StubURLProtocol.json([:], status: 404)
            }
        }
        let api = StubURLProtocol.api()
        let store = BookFactsStore(apiProvider: { api }, scopeProvider: { "unit.test|a@b" },
                                   root: root.appendingPathComponent("facts"))
        // Nothing but the server's answer says that page 2 is a strip.
        progress.record(path: "Cuts", page: 1, total: 3)
        let (reading, engineOfCuts) = try await open(
            [Self.plain, Self.strip, Self.plain], as: "Cuts", known: false, facts: store)
        let isKnown = await eventually { self.position(engineOfCuts) != nil }
        XCTAssertTrue(isKnown, "the server's size did not make it a strip")
        reading.turn(.next)
        XCTAssertEqual(position(engineOfCuts), 743)
        gate.resume()
        let haveCuts = await eventually {
            store.facts(for: "Cuts")?.page(named: Self.name(1))?.cuts.count == 10
        }
        XCTAssertTrue(haveCuts)
        XCTAssertEqual(position(engineOfCuts), 743)
        XCTAssertEqual(reading.counterText, "2 / 3")
        reading.turn(.next)
        XCTAssertEqual(position(engineOfCuts), 1050)
    }
}
