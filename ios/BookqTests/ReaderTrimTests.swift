import BookqCore
import Metal
import SwiftUI
import UIKit
import XCTest
@testable import Bookq

/// Pages without their margins, to the pixel, with the whole engine: session,
/// pager, page views and image pipeline. 390 × 844 pt at 3x. Pages are
/// 1000 × 1500 with margins of 8% and 6%, and the server has measured them
/// all, unless a test says otherwise.
@MainActor
final class ReaderTrimTests: XCTestCase {
    private static let landscape = CGSize(width: 844, height: 390)
    nonisolated private static let pageSize = CGSize(width: 1000, height: 1500)
    /// What is shown of a page upright: the sides go, above and below there is
    /// room for the paper.
    private static let sides = PageCrop(x: 0.068, y: 0, width: 0.864, height: 1)

    private var device: URL!
    private var apps: [PreviewHarness] = []
    private var windows: [UIWindow] = []

    override func setUp() async throws {
        StubURLProtocol.reset()
        device = PreviewHarness.makeDevice()
    }

    override func tearDown() async throws {
        for window in windows { window.isHidden = true }
        windows = []
        apps.forEach { $0.end() }
        apps = []
        try? FileManager.default.removeItem(at: device)
        StubURLProtocol.reset()
    }

    // MARK: - A book in the reader

    @MainActor
    private struct Reading {
        var server: PreviewServer
        var app: PreviewHarness
        var session: ReaderSession
        var controller: ReaderPagerController
        /// Pixels to a point.
        var scale: CGFloat

        func view(_ page: Int, line: UInt = #line) throws -> PageImageView {
            controller.view.layoutIfNeeded()
            return try XCTUnwrap(app.pageView(page, session, controller),
                                 "page \(page) is not laid out", line: line)
        }

        /// Frame, request and picture of `page` as they are now, in pixels.
        func pixels(_ page: Int, line: UInt = #line) throws
            -> (frame: CGSize, asked: CGSize, drawn: CGSize?) {
            let view = try view(page, line: line)
            guard case .exact(let width, let height, _)? = view.request?.target else {
                XCTFail("page \(page) is not asked for at its frame's pixels", line: line)
                return (.zero, .zero, nil)
            }
            return (CGSize(width: view.bounds.width * scale, height: view.bounds.height * scale),
                    CGSize(width: width, height: height),
                    view.displayedImage?.cgImage.map { CGSize(width: $0.width, height: $0.height) })
        }

        /// For the message of a failure.
        func state(_ page: Int) -> String {
            (try? pixels(page)).map { "\($0)" } ?? "not laid out"
        }

        /// The page itself is up, drawn for the frame it has now.
        func isDrawn(_ page: Int) -> Bool {
            guard let view = try? view(page), let now = try? pixels(page) else { return false }
            return view.showsOwnImage && !view.isLoading && now.drawn == now.asked
                && view.request == session.pageRequest(page)
        }

        /// Their pictures are in memory as the session asks for them now.
        func isReady(_ page: Int) -> Bool {
            session.pageRequest(page).flatMap(app.pipeline.cached) != nil
        }

        /// The device is turned, or the window gets another size.
        func resize(to size: CGSize) {
            controller.view.frame = CGRect(origin: .zero, size: size)
            controller.view.layoutIfNeeded()
            session.viewportChanged(size)
            controller.view.layoutIfNeeded()
        }
    }

    private func launch(pages: Int = 9, size: CGSize = pageSize,
                        trim: [Double] = [0.08, 0.06, 0.08, 0.06],
                        facts: PreviewServer.Facts = .complete) -> (PreviewServer, PreviewHarness) {
        var volume = PreviewServer.Volume("Book", pages: pages)
        volume.sizes = Dictionary(uniqueKeysWithValues: (0..<pages).map { ($0, size) })
        volume.trim = trim
        return launch([volume], facts: facts)
    }

    private func launch(_ volumes: [PreviewServer.Volume],
                        facts: PreviewServer.Facts = .complete) -> (PreviewServer, PreviewHarness) {
        let server = PreviewServer(volumes)
        server.start()
        server.answerFacts(facts)
        let folder = device.appendingPathComponent("\(apps.count)")
        // Nothing of a book this short is pushed out of memory.
        let app = PreviewHarness(server, device: folder, pipeline: ImagePipeline(
            diskRoot: folder.appendingPathComponent("images"),
            memoryLimitBytes: 1 << 30, aspectRatioFile: nil))
        apps.append(app)
        return (server, app)
    }

    /// Volumes of three such pages in the folder `S`, each with one chapter
    /// or, as `S/V`, all of them in one.
    private static func volumes(_ names: [String], inOne: Bool = false) -> [PreviewServer.Volume] {
        let chapters = names.map { (leaf: inOne ? "S/V/\($0)" : "S/\($0)", pages: 3) }
        var volumes = inOne ? [PreviewServer.Volume("S/V", chapters: chapters)]
            : chapters.map { PreviewServer.Volume($0.leaf, chapters: [$0]) }
        for i in volumes.indices {
            volumes[i].sizes = Dictionary(uniqueKeysWithValues: (0..<3).map { ($0, pageSize) })
            volumes[i].trim = [0.08, 0.06, 0.08, 0.06]
        }
        return volumes
    }

    /// Opens the book. Facts that are complete are on the device by then.
    private func open(_ server: PreviewServer, _ app: PreviewHarness, _ path: String = "Book",
                      withPreviews: Bool = false,
                      originalImages: Bool = false, keepsFacts: Bool = true, scale: CGFloat = 3,
                      external: ExternalDisplayStore? = nil,
                      isThere: ((String) -> Bool)? = nil) async throws -> Reading {
        if keepsFacts { await app.keepFacts("Book") }
        let (session, controller) = try await app.openReader(
            path, withPreviews: withPreviews, scale: scale, originalImages: originalImages,
            external: external, isThere: isThere)
        return Reading(server: server, app: app, session: session, controller: controller,
                       scale: scale)
    }

    // MARK: - What is seen

    private func assert(_ crop: PageCrop?, is expected: PageCrop, _ label: String = "",
                        accuracy: Double = 1e-6, line: UInt = #line) {
        guard let crop else { return XCTFail("\(label): nothing is asked for", line: line) }
        XCTAssertEqual(crop.x, expected.x, accuracy: accuracy, "\(label): x", line: line)
        XCTAssertEqual(crop.y, expected.y, accuracy: accuracy, "\(label): y", line: line)
        XCTAssertEqual(crop.width, expected.width, accuracy: accuracy, "\(label): width", line: line)
        XCTAssertEqual(crop.height, expected.height, accuracy: accuracy, "\(label): height", line: line)
    }

    /// Frame, request and picture agree, and no pixel of the picture lies
    /// across two of the screen.
    private func assertToThePixel(_ page: Int, in reading: Reading, _ size: CGSize? = nil,
                                  _ label: String = "", line: UInt = #line) throws {
        let now = try reading.pixels(page, line: line)
        XCTAssertEqual(now.frame.width, now.asked.width, accuracy: 0.001, "\(label): width", line: line)
        XCTAssertEqual(now.frame.height, now.asked.height, accuracy: 0.001, "\(label): height", line: line)
        XCTAssertEqual(now.drawn, now.asked, "\(label): the picture", line: line)
        if let size { XCTAssertEqual(now.asked, size, label, line: line) }
        let view = try reading.view(page, line: line)
        XCTAssertEqual(view.request, reading.session.pageRequest(page), label, line: line)
        let origin = view.convert(CGPoint.zero, to: reading.controller.view)
        for (value, side) in [(origin.x, "x"), (origin.y, "y")] {
            let pixels = value * reading.scale
            XCTAssertEqual(pixels, pixels.rounded(), accuracy: 0.001, "\(label): \(side)", line: line)
        }
    }

    /// Where the picture on screen is drawn, in the page's frame.
    private func drawnRect(in view: PageImageView, line: UInt = #line) throws -> CGRect {
        let canvas = try XCTUnwrap(view.subviews.compactMap { $0 as? UIImageView }.first,
                                   line: line)
        let image = try XCTUnwrap(canvas.image, "the frame is empty", line: line)
        if canvas.contentMode == .scaleToFill { return canvas.frame }
        XCTAssertEqual(canvas.contentMode, .scaleAspectFit, line: line)
        let fit = min(canvas.frame.width / image.size.width, canvas.frame.height / image.size.height)
        let size = CGSize(width: image.size.width * fit, height: image.size.height * fit)
        return CGRect(x: canvas.frame.midX - size.width / 2, y: canvas.frame.midY - size.height / 2,
                      width: size.width, height: size.height)
    }

    /// The part of the page that a picture of all of it shows.
    private func rangeShown(in view: PageImageView, line: UInt = #line) throws -> PageCrop {
        let page = try drawnRect(in: view, line: line)
        return PageCrop(x: -page.minX / page.width, y: -page.minY / page.height,
                        width: view.bounds.width / page.width, height: view.bounds.height / page.height)
    }

    /// What `view` shows, a point to a pixel.
    private func render(_ view: UIView) throws -> TestPicture.Pixels {
        let image = UIGraphicsImageRenderer(bounds: view.bounds, format: TestPicture.format)
            .image { view.layer.render(in: $0.cgContext) }
        return try XCTUnwrap(TestPicture.Pixels(image))
    }

    /// Where two pictures of `TestPicture.fields` without its sides differ,
    /// but for the seams between two fields.
    private func moved(_ before: TestPicture.Pixels, _ after: TestPicture.Pixels) -> [String] {
        guard before.width == after.width, before.height == after.height else { return ["the size"] }
        var out: [String] = []
        for y in stride(from: 2, to: after.height, by: 9) {
            for x in stride(from: 2, to: after.width, by: 9) {
                let across = Self.sides.x + Double(x) / Double(after.width) * Self.sides.width
                let column = across * 3, row = Double(y) / Double(after.height) * 4
                guard abs(column - column.rounded()) > 0.06,
                      abs(row - row.rounded()) > 0.06 || row < 0.06 || row > 3.94 else { continue }
                if !after.isAt(x, y, before[x, y], within: 8) {
                    out.append("\(x),\(y): \(before[x, y]) → \(after[x, y])")
                }
            }
        }
        return out
    }

    // MARK: - Tests

    func testWithoutCompleteFactsNothingIsCut() async throws {
        let picture = TestPicture.jpeg([90, 120, 150], size: Self.pageSize)
        for (label, facts, isOn) in [("no facts", .none, true), ("half measured", .unfinished, true),
                                     ("turned off", .complete, false)]
            as [(String, PreviewServer.Facts, Bool)] {
            let (server, app) = launch(facts: facts)
            app.prefs.trimsMargins = isOn
            server.set("/view/Book", .image(picture))
            let reading = try await open(server, app, keepsFacts: facts != .none)
            XCTAssertEqual(app.facts.facts(for: "Book")?.book.complete,
                           facts == .none ? nil : facts == .complete, label)

            // 1.5 times as high as wide, as `ReaderWork.spreadFit` has it.
            var fit = ReaderWork.spreadFit(ars: [2.0 / 3], gap: 0, in: PreviewHarness.size)
            XCTAssertEqual(fit.height, 585, accuracy: 0.001, label)
            let isUp = await eventually(within: 20) { reading.isDrawn(0) }
            XCTAssertTrue(isUp, label)
            try assertToThePixel(0, in: reading, CGSize(width: 1170, height: 1755), label)
            assert(reading.session.pageRequest(0)?.target.crop, is: .whole, label)

            // Two beside each other, and one alone at their size: the cover,
            // which only facts tell, or else the last one.
            reading.resize(to: Self.landscape)
            let pair = facts == .none ? [0, 1] : [1, 2], lone = facts == .none ? 4 : 0
            XCTAssertEqual(reading.session.work?.spreads[lone], [facts == .none ? 8 : 0], label)
            reading.session.goTo(page: pair[0], animated: false)
            XCTAssertEqual(reading.session.work?.spreads[reading.session.currentSpread], pair, label)
            fit = ReaderWork.spreadFit(ars: [2.0 / 3, 2.0 / 3], gap: 1.0 / 3,
                                       in: Self.landscape)
            XCTAssertEqual(fit.height, 390, label)
            let size = CGSize(width: 780, height: 1170)
            let areUp = await eventually(within: 20) { pair.allSatisfy(reading.isDrawn) }
            XCTAssertTrue(areUp, label)
            for page in pair {
                try assertToThePixel(page, in: reading, size, "\(label), page \(page)")
                assert(reading.session.pageRequest(page)?.target.crop, is: .whole, label)
            }
            let alone = try XCTUnwrap(reading.session.placement(ofSpread: lone, in: Self.landscape))
            XCTAssertEqual(alone.size, CGSize(width: 260, height: 390), label)
        }
    }

    func testFramesRequestsAndPicturesAreTheSamePixels() async throws {
        for size in [Self.pageSize, CGSize(width: 200, height: 300)] {
            // All of it is fetched ahead.
            let (server, app) = launch(pages: 5, size: size)
            server.set("/view/Book", .image(TestPicture.fields(size: size)))
            let reading = try await open(server, app)
            let session = reading.session, pipeline = app.pipeline
            let isUp = await eventually(within: 20) { reading.isDrawn(0) }
            XCTAssertTrue(isUp, "\(size)")
            try assertToThePixel(0, in: reading, CGSize(width: 1170, height: 2031), "\(size)")
            assert(session.pageRequest(0)?.target.crop, is: Self.sides, "\(size)")

            func pictures() -> [UIImage?] {
                (0..<5).map { session.pageRequest($0).flatMap(pipeline.cached)?.image }
            }
            let isAhead = await eventually(within: 20) { !pictures().contains(nil) }
            XCTAssertTrue(isAhead, "\(size): not fetched ahead")
            let ahead = pictures(), requests = server.pageRequests
            XCTAssertEqual(requests.count, 5)
            for page in 1..<5 {
                session.turn(.next)
                let view = try reading.view(page)
                XCTAssertTrue(view.displayedImage === ahead[page], "\(size): page \(page) is not there")
                XCTAssertFalse(view.isLoading)
                try assertToThePixel(page, in: reading, CGSize(width: 1170, height: 2031), "\(size)")
            }
            await settle()
            XCTAssertEqual(server.pageRequests, requests, "\(size): fetched again")
            for (now, before) in zip(pictures(), ahead) {
                XCTAssertTrue(now === before, "\(size): drawn again")
            }
        }
    }

    /// The paper that turns (`PageCurl`) shows the same parts of the pages in
    /// the same places, or they would jump as a turn begins and ends.
    func testPaperLiesWhereThePagesDo() async throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "no GPU on this machine")
        let (server, app) = launch()
        server.set("/view/Book", .image(TestPicture.fields(size: Self.pageSize)))
        let reading = try await open(server, app)
        let controller = reading.controller
        controller.isReduceMotionEnabled = { false }
        controller.apply(paperPageTurn: true)
        controller.view.layoutIfNeeded()
        let isReady = await eventually(within: 20) { controller.curlsPages }
        XCTAssertTrue(isReady)
        for size in [PreviewHarness.size, Self.landscape] {
            reading.resize(to: size)
            reading.session.goTo(page: 3, animated: false)
            let s = reading.session.currentSpread
            let pages = try XCTUnwrap(reading.session.work?.spreads[s])
            let areUp = await eventually(within: 20) { pages.allSatisfy(reading.isDrawn) }
            XCTAssertTrue(areUp, "\(size)")
            let spread = try XCTUnwrap(controller.curlSpread(s))
            XCTAssertEqual(spread.pages, pages)
            for (page, frame) in zip(pages, spread.frames) {
                let view = try reading.view(page)
                XCTAssertNotEqual(view.request?.target.crop, .whole, "nothing is cut")
                let shown = view.convert(view.bounds, to: controller.view)
                for (a, b) in [(shown.minX, frame.minX), (shown.minY, frame.minY),
                               (shown.width, frame.width), (shown.height, frame.height)] {
                    XCTAssertEqual(a, b, accuracy: 1e-6, "\(size), page \(page)")
                }
                let picture = try XCTUnwrap(controller.curlPicture(ofPage: page))
                XCTAssertTrue(picture.image === view.displayedImage)
                XCTAssertNil(picture.place, "made for this frame")
            }
        }
    }

    /// Wherever pages lie side by side: a pair, and one page between its
    /// neighbours. The screen can be wider than they are by an odd number of
    /// pixels then.
    func testPagesBesideEachOtherLieOnWholePixels() async throws {
        let (server, app) = launch()
        server.set("/view/Book", .image(TestPicture.fields(size: Self.pageSize)))
        // The seam between two slots is a pixel of the real screen.
        let scale = UIScreen.main.scale
        let reading = try await open(server, app, scale: scale)
        app.prefs.landscapePeek = true
        // The first one is turned without being grouped anew.
        for (isSpread, pages) in [(false, [2, 3, 4]), (true, [3, 4])] {
            reading.session.setLandscapeSpread(isSpread)
            reading.session.goTo(page: 3, animated: false)
            // Nothing that is still to come lays the pages out anew.
            let isUp = await eventually(within: 20) { pages.allSatisfy(reading.isReady) }
            XCTAssertTrue(isUp, "\(pages)")
            await settle()
            reading.resize(to: Self.landscape)
            let areUp = await eventually(within: 20) { pages.allSatisfy(reading.isDrawn) }
            XCTAssertTrue(areUp, "\(pages)")
            let width = (390 / 0.904 * 2 / 3 * scale).rounded()
            if !isSpread {
                let left = Int(844 * scale - width)
                XCTAssertFalse(left.isMultiple(of: 2), "this size does not test it")
            }
            for page in pages {
                try assertToThePixel(page, in: reading, CGSize(width: width, height: 390 * scale),
                                     "\(page) of \(pages)")
                assert(reading.session.pageRequest(page)?.target.crop,
                       is: PageCrop(x: 0, y: 0.048, width: 1, height: 0.904))
            }
            // One pixel apart. Right to left: the later page is on the left.
            for (page, next) in zip(pages, pages.dropFirst()) {
                let right = try reading.view(page), left = try reading.view(next)
                let end = left.convert(CGPoint(x: left.bounds.width, y: 0), to: reading.controller.view)
                let start = right.convert(CGPoint.zero, to: reading.controller.view)
                XCTAssertEqual((start.x - end.x) * scale, 1, accuracy: 0.001, "\(page) and \(next)")
            }
        }
    }

    func testBackAtOneTheExactPictureReturns() async throws {
        let (server, app) = launch()
        server.set("/view/Book", .image(TestPicture.fields(size: Self.pageSize)))
        let reading = try await open(server, app)
        let isUp = await eventually(within: 20) { reading.isDrawn(0) }
        XCTAssertTrue(isUp)
        let zoom = reading.controller.zoomScrollView
        zoom.setZoomScale(2.5, animated: false)
        reading.controller.scrollViewDidEndZooming(zoom, with: nil, atScale: 2.5)
        let sharp = PageRenderer.zoomedSize(width: 1170, height: 2031, zoom: 2.5)
        XCTAssertGreaterThan(sharp.width, 2 * 1170)
        let isSharp = await eventually(within: 20) {
            (try? reading.pixels(0).drawn) == CGSize(width: sharp.width, height: sharp.height)
        }
        XCTAssertTrue(isSharp, reading.state(0))
        let view = try reading.view(0)
        XCTAssertEqual(try drawnRect(in: view), view.bounds, "the sharper picture lies elsewhere")

        reading.controller.resetZoom(animated: false)
        let isBack = await eventually(within: 20) { reading.isDrawn(0) }
        XCTAssertTrue(isBack, reading.state(0))
        try assertToThePixel(0, in: reading, CGSize(width: 1170, height: 2031))
    }

    func testThePageStaysWhenItsSizeChanges() async throws {
        let (server, app) = launch(facts: .unfinished)
        server.set("/view/Book", .image(TestPicture.fields(size: Self.pageSize)))
        app.progress.record(path: "Book", page: 3, total: 9)
        let reading = try await open(server, app)
        let session = reading.session
        XCTAssertEqual(session.currentIdx, 3)
        let isUp = await eventually(within: 20) { reading.isDrawn(3) }
        XCTAssertTrue(isUp)
        try assertToThePixel(3, in: reading, CGSize(width: 1170, height: 1755), "at first")

        /// `change`, and what is on screen from then on until page 4 is drawn
        /// for its new frame.
        func check(_ label: String, _ size: CGSize, _ crop: PageCrop, line: UInt = #line,
                   _ change: () -> Void) async throws {
            change()
            var isGone = false
            let hasChanged = await eventually(within: 20) {
                let shown = session.work?.spreads[safe: session.currentSpread] ?? []
                if !shown.contains(3) || (try? reading.view(3))?.showsOwnImage != true { isGone = true }
                return reading.isDrawn(3) && (try? reading.pixels(3).asked) == size
            }
            XCTAssertTrue(hasChanged, "\(label): \(reading.state(3))", line: line)
            XCTAssertFalse(isGone, "\(label): the page was gone in between", line: line)
            try assertToThePixel(3, in: reading, size, label, line: line)
            assert(session.pageRequest(3)?.target.crop, is: crop, label, line: line)
            let areNear = await eventually(within: 20) { (1...7).allSatisfy(reading.isReady) }
            XCTAssertTrue(areNear, "\(label): the pages near are not made anew", line: line)
            XCTAssertEqual(session.work?.spreads[session.currentSpread].contains(3), true, line: line)
        }
        let whole = CGSize(width: 1170, height: 1755), cut = CGSize(width: 1170, height: 2031)
        try await check("the facts are there", cut, Self.sides) { server.answerFacts(.complete) }
        // Not with pictures that are left over from before.
        try await check("turned off", whole, .whole) {
            app.pipeline.clearMemory()
            session.setTrimsMargins(false)
        }
        try await check("turned on", cut, Self.sides) {
            app.pipeline.clearMemory()
            session.setTrimsMargins(true)
        }
        try await check("in another window", whole, .whole) {
            app.prefs.trimsMargins = false
            session.followTrimsMargins()
        }
        try await check("and back", cut, Self.sides) {
            app.prefs.trimsMargins = true
            session.followTrimsMargins()
        }
        // Beside page 5, both without the paper above and below.
        try await check("on its side", CGSize(width: 863, height: 1170),
                        PageCrop(x: 0, y: 0.048, width: 1, height: 0.904)) {
            reading.resize(to: Self.landscape)
        }
        XCTAssertEqual(session.work?.spreads[session.currentSpread], [3, 4])

        // Where a pair fills the width, the cover is as large as if it had a
        // partner.
        let wide = CGSize(width: 1366, height: 1024)
        let scales = try [1, 0].map { spread in
            let page = try XCTUnwrap(session.placement(ofSpread: spread, in: wide)?.pages.first)
            return page.frame.height / page.crop.height
        }
        XCTAssertEqual(session.work?.spreads[0], [0])
        XCTAssertEqual(scales[1] / scales[0], 1, accuracy: 0.001)
    }

    /// A server without facts can still tell the sizes, after the reader
    /// began to fetch the pages near: they are made anew in their own shape.
    func testPagesNearAreMadeInTheirOwnShape() async throws {
        // Narrower than a page is taken to be until then: fitted into such a
        // frame, the picture is smaller than its own.
        let size = CGSize(width: 1000, height: 1800)
        let (server, app) = launch(size: size, facts: .none)
        server.answerSizes(.held)
        // No other page is fetched before the one on screen.
        server.set("/view/Book/p00.jpg", .image(TestPicture.fields(size: size)))
        let reading = try await open(server, app, keepsFacts: false)
        let isAsked = await eventually { server.pageRequests.contains("/view/Book/p01.jpg") }
        XCTAssertTrue(isAsked)
        XCTAssertNil(reading.session.knownAspectRatio(ofPage: 4))
        server.answerSizes(.known)
        let isKnown = await eventually { reading.session.knownAspectRatio(ofPage: 4) != nil }
        XCTAssertTrue(isKnown)
        server.set("/view/Book", .image(TestPicture.fields(size: size)))
        let isReady = await eventually(within: 20) { (0...4).allSatisfy(reading.isReady) }
        XCTAssertTrue(isReady)
        XCTAssertEqual(reading.session.pageRequest(4)?.target,
                       .exact(width: 1170, height: 2106, crop: .whole))
    }

    func testAnUnknownShapeIsNotStretched() async throws {
        let (server, app) = launch(facts: .none)
        let reading = try await open(server, app, keepsFacts: false)
        XCTAssertNil(reading.session.knownAspectRatio(ofPage: 0))
        XCTAssertEqual(try reading.view(0).bounds.width / reading.view(0).bounds.height, 0.7,
                       accuracy: 0.001)
        var shown: [(ratio: CGFloat, frame: CGFloat)] = []
        func look() throws {
            let view = try XCTUnwrap(app.pageView(0, reading.session, reading.controller))
            guard view.displayedImage != nil else { return }
            let rect = try drawnRect(in: view)
            shown.append((rect.width / rect.height, view.bounds.width / view.bounds.height))
        }
        server.set("/view/Book", .image(TestPicture.jpeg([90, 120, 150],
                                                         size: CGSize(width: 300, height: 200))))
        let isUp = await eventually(within: 20) {
            // Before the frame follows the picture, and after.
            try? look()
            reading.controller.view.layoutIfNeeded()
            try? look()
            return reading.isDrawn(0)
        }
        XCTAssertTrue(isUp)
        try assertToThePixel(0, in: reading, CGSize(width: 1170, height: 780))
        XCTAssertEqual(shown.first?.frame ?? 0, 0.7, accuracy: 0.001, "never seen in the first frame")
        XCTAssertEqual(shown.last?.frame ?? 0, 1.5, accuracy: 0.001)
        for (ratio, frame) in shown {
            XCTAssertEqual(ratio, 1.5, accuracy: 0.015, "in a frame of \(frame)")
        }
    }

    func testStandInsShowTheSameRange() async throws {
        let page = TestPicture.fields(size: Self.pageSize)
        for paper in [ReaderPaper.white, .night] {
            // The page list's picture is all that is in memory.
            var (server, app) = launch()
            app.prefs.paper = paper
            server.set("/thumb/Book", .image(TestPicture.fields(size: CGSize(width: 400, height: 600))))
            var reading = try await open(server, app)
            let thumb = try XCTUnwrap(reading.session.thumbnailURL(ofPage: 7, width: 400))
            _ = try await app.pipeline.image(
                ImageRequest(url: thumb, target: .fit(width: 384, height: 384)), priority: .high)
            reading.session.goTo(page: 7, animated: false)
            let listed = try reading.view(7)
            XCTAssertTrue(listed.showsPlaceholder && !listed.showsPreview, "\(paper)")
            assert(try rangeShown(in: listed), is: Self.sides, "\(paper): thumbnail", accuracy: 0.002)
            var before = try render(listed)
            server.set("/view/Book/p07.jpg", .image(page))
            var isUp = await eventually(within: 20) { reading.isDrawn(7) }
            XCTAssertTrue(isUp, "\(paper)")
            XCTAssertEqual(moved(before, try render(listed)), [], "\(paper): thumbnail")

            // The preview.
            (server, app) = launch()
            app.prefs.paper = paper
            let pack = TestPicture.pack(Array(
                repeating: TestPicture.fields(size: CGSize(width: 240, height: 360)), count: 9))
            server.answerPreviews { _, _ in .init(status: 200, body: pack) }
            reading = try await open(server, app, withPreviews: true)
            let first = try reading.view(0)
            let isPreviewed = await eventually { first.showsPreview }
            XCTAssertTrue(isPreviewed, "\(paper)")
            assert(try rangeShown(in: first), is: Self.sides, "\(paper): preview", accuracy: 0.002)
            before = try render(first)
            server.set("/view/Book/p00.jpg", .image(page))
            isUp = await eventually(within: 20) { reading.isDrawn(0) }
            XCTAssertTrue(isUp, "\(paper)")
            XCTAssertEqual(moved(before, try render(first)), [], "\(paper): preview")

            try await checkThePictureWithoutMargins(on: paper)
        }
    }

    /// The setting is turned off, and only the page without its margins is in
    /// memory. Those are wider on one side than on the other here, or a
    /// picture merely fitted into the frame would lie in the right place, too.
    private func checkThePictureWithoutMargins(on paper: ReaderPaper) async throws {
        let (server, app) = launch(trim: [0.1, 0.06, 0.03, 0.06])
        app.prefs.paper = paper
        server.set("/view/Book/p00.jpg", .image(TestPicture.fields(size: Self.pageSize)))
        let reading = try await open(server, app)
        var isUp = await eventually(within: 20) { reading.isDrawn(0) }
        XCTAssertTrue(isUp, "\(paper)")
        assert(reading.session.pageRequest(0)?.target.crop,
               is: PageCrop(x: 0.088, y: 0, width: 0.894, height: 1), "\(paper)")
        let cut = try XCTUnwrap(reading.view(0).displayedImage)

        func assertInPlace(_ view: PageImageView, _ label: String, line: UInt = #line) throws {
            XCTAssertTrue(view.displayedImage === cut, "\(label): another picture", line: line)
            XCTAssertEqual(view.bounds.width, 390, accuracy: 0.01, label, line: line)
            XCTAssertEqual(view.bounds.height, 585, accuracy: 0.01, label, line: line)
            let rect = try drawnRect(in: view, line: line)
            XCTAssertEqual(rect.minX, 0.088 * 390, accuracy: 0.2, label, line: line)
            XCTAssertEqual(rect.width, 0.894 * 390, accuracy: 0.2, label, line: line)
            XCTAssertEqual(rect.minY, 0, accuracy: 0.2, label, line: line)
            XCTAssertEqual(rect.height, 585, accuracy: 0.2, label, line: line)
        }
        reading.session.setTrimsMargins(false)
        try assertInPlace(try reading.view(0), "\(paper), as it was up")
        reading.controller.reloadLayout(scrollTo: 0)
        try assertInPlace(try reading.view(0), "\(paper), from memory")
        isUp = await eventually(within: 20) { reading.isDrawn(0) }
        XCTAssertTrue(isUp, "\(paper)")
        try assertToThePixel(0, in: reading, CGSize(width: 1170, height: 1755), "\(paper)")
    }

    /// What lies under the pieces of a long page until they are there.
    func testTheLongPagesPreviewShowsTheSameRange() async throws {
        let (server, app) = launch(pages: 1, size: CGSize(width: 400, height: 6000))
        let pack = TestPicture.pack([TestPicture.fields(size: CGSize(width: 240, height: 3600))])
        server.answerPreviews { _, _ in .init(status: 200, body: pack) }
        let reading = try await open(server, app, withPreviews: true)
        let strip = try XCTUnwrap(reading.controller.currentStripView)
        let isPreviewed = await eventually { strip.showsPreview }
        XCTAssertTrue(isPreviewed)
        let count = try XCTUnwrap(strip.content).layout.pieceCount
        XCTAssertGreaterThan(strip.pieces.count, 1)
        for (index, piece) in strip.pieces {
            let part = try XCTUnwrap(piece.backdrop).part
            assert(PageCrop(x: part.minX, y: part.minY, width: part.width, height: part.height),
                   is: PageCrop(x: 0.068, y: 0.048 + 0.904 * Double(index) / Double(count),
                                width: 0.864, height: 0.904 / Double(count)),
                   // To the pixel.
                   "piece \(index)", accuracy: 1e-4)
        }
    }

    func testTheToggleAsksTheServerForNothing() async throws {
        let picture = TestPicture.fields(size: Self.pageSize)
        for original in [false, true] {
            let (server, app) = launch(pages: 1)
            let path = (original ? "/image" : "/view") + "/Book/p00.jpg"
            server.set(path, .image(picture))
            let reading = try await open(server, app, originalImages: original)
            let cut = CGSize(width: 1170, height: 2031), whole = CGSize(width: 1170, height: 1755)
            var isUp = await eventually(within: 20) { reading.isDrawn(0) }
            XCTAssertTrue(isUp, path)
            try assertToThePixel(0, in: reading, cut, path)
            for (isOn, size) in [(false, whole), (true, cut)] {
                reading.session.setTrimsMargins(isOn)
                isUp = await eventually(within: 20) { reading.isDrawn(0) }
                XCTAssertTrue(isUp, "\(path), \(isOn)")
                try assertToThePixel(0, in: reading, size, "\(path), \(isOn)")
            }
            await settle()
            XCTAssertEqual(server.pageRequests, [path])
            await app.pipeline.drainBackgroundWorkForTesting()
            let kept = ImageDiskCache(root: app.pipeline.diskRoot, scope: app.scope)
                .read(try XCTUnwrap(reading.session.pageURL(0)))
            XCTAssertEqual(kept?.data, picture, path)
        }
    }

    /// Another screen shows the margins. It cannot make do with the pictures
    /// for this one, so the pages it will show are ready with them.
    func testAnotherScreenHasTheWholePageReady() async throws {
        let (server, app) = launch()
        server.set("/view/Book", .image(TestPicture.fields(size: Self.pageSize)))
        let external = ExternalDisplayStore()
        external.markAccessoryPresented()
        let reading = try await open(server, app, external: external)
        func isReady(_ page: Int) -> Bool {
            guard let request = reading.session.pageRequest(page), request.target.crop != .whole
            else { return false }
            return app.pipeline.cached(request) != nil
                && app.pipeline.cachedAnySize(for: request.url)?.crop == .whole
        }
        let areReady = await eventually(within: 20) { (0...2).allSatisfy(isReady) }
        XCTAssertTrue(areReady)
    }

    // MARK: - While something moves

    /// The facts and the switch in another window come when they like. A page
    /// that is magnified stays under the finger as it is, and so do its
    /// neighbours, until it is back at its size.
    func testAMagnifiedPageKeepsItsMargins() async throws {
        for isBeside in [false, true] {
            let label = isBeside ? "beside its neighbours" : "alone"
            let (server, app) = launch(facts: .unfinished)
            server.set("/view/Book", .image(TestPicture.fields(size: Self.pageSize)))
            app.prefs.landscapeSpread = false
            app.prefs.landscapePeek = isBeside
            let reading = try await open(server, app)
            let session = reading.session, controller = reading.controller
            let zoom = controller.zoomScrollView
            if isBeside { reading.resize(to: Self.landscape) }
            let whole = PageCrop.whole
            let cut = isBeside ? PageCrop(x: 0, y: 0.048, width: 1, height: 0.904) : Self.sides

            /// Magnifies page 1, lets `change` happen, and sees that nobody
            /// goes by another answer than before.
            func magnified(_ what: String, _ crop: PageCrop, line: UInt = #line,
                           _ change: () async throws -> Void) async throws {
                let what = "\(label), \(what)"
                let isUp = await eventually(within: 20) {
                    reading.isDrawn(0) && (1...4).allSatisfy(reading.isReady)
                }
                XCTAssertTrue(isUp, what, line: line)
                zoom.setZoomScale(3, animated: false)
                zoom.contentOffset = CGPoint(x: isBeside ? 900 : 300, y: 500)
                XCTAssertTrue(session.isZoomed, what, line: line)
                let page = try reading.view(0), place = page.convert(page.bounds, to: controller.view)
                let request = page.request
                assert(request?.target.crop, is: crop, what, line: line)
                try await change()
                controller.view.layoutIfNeeded()
                XCTAssertEqual(zoom.zoomScale, 3, accuracy: 0.001, what, line: line)
                XCTAssertTrue(try reading.view(0) === page, "\(what): made anew", line: line)
                XCTAssertEqual(page.convert(page.bounds, to: controller.view), place, what, line: line)
                XCTAssertEqual(page.request, request, what, line: line)
                XCTAssertEqual(session.pageRequest(0), request, what, line: line)
                XCTAssertTrue((1...4).allSatisfy(reading.isReady),
                              "\(what): the pages ahead are wanted otherwise", line: line)
            }
            func setElsewhere(_ isOn: Bool) {
                app.prefs.trimsMargins = isOn
                session.followTrimsMargins()
            }
            /// Back at its size, page 1 is drawn anew.
            func expectBack(_ what: String, _ crop: PageCrop, line: UInt = #line) async throws {
                let isBack = await eventually(within: 20) {
                    reading.isDrawn(0) && abs((session.pageRequest(0)?.target.crop.width ?? 0) - crop.width) < 1e-6
                        && abs((session.pageRequest(0)?.target.crop.height ?? 0) - crop.height) < 1e-6
                }
                XCTAssertTrue(isBack, "\(label), \(what): \(reading.state(0))", line: line)
                XCTAssertFalse(session.isZoomed, "\(label), \(what)", line: line)
            }

            try await magnified("the facts", whole) {
                server.answerFacts(.complete)
                let areThere = await eventually { app.facts.facts(for: "Book")?.book.complete == true }
                XCTAssertTrue(areThere, label)
                await settle(0.1)
            }
            zoom.setZoomScale(1, animated: false)
            // It still has to shrink back on screen.
            assert(session.pageRequest(0)?.target.crop, is: whole, "\(label), at once")
            try await expectBack("the facts", cut)

            try await magnified("the switch", cut) {
                // The last word counts.
                for isOn in [false, true, false] { setElsewhere(isOn) }
                await settle(0.1)
            }
            controller.resetZoom(animated: false)
            try await expectBack("the switch", whole)

            // Called back before it was seen: nothing changes.
            try await magnified("called back", whole) { [true, false].forEach(setElsewhere) }
            controller.resetZoom(animated: false)
            await settle(0.5)
            assert(session.pageRequest(0)?.target.crop, is: whole, "\(label), called back")

            // A key turns the page and ends the zoom. The next one must not
            // change its size after it has come.
            try await magnified("before a turn", whole) { setElsewhere(true) }
            session.turn(.next)
            let next = try reading.view(1).request
            XCTAssertEqual(next, session.pageRequest(1), label)
            assert(next?.target.crop, is: cut, "\(label), turned")
            session.turn(.previous)

            // The switch in this reader's own sheet: whoever turns it looks at
            // what it does.
            try await magnified("before the own switch", cut) {}
            session.setTrimsMargins(false)
            XCTAssertFalse(session.isZoomed, label)
            XCTAssertEqual(zoom.zoomScale, 1, label)
            try await expectBack("the own switch", whole)
        }
    }

    /// The facts tell the margins and the pairs. Neither is on screen before
    /// the other, and both wait for the end of a zoom.
    func testPairsAndMarginsChangeInOneStep() async throws {
        var volume = PreviewServer.Volume("Book", pages: 9)
        volume.sizes = Dictionary(uniqueKeysWithValues: (0..<9).map { ($0, Self.pageSize) })
        volume.trim = [0.08, 0.06, 0.08, 0.06]
        // Right-hand pages have even indices.
        for page in 1..<9 { volume.leans[page] = page.isMultiple(of: 2) ? 1.5 : -1.5 }
        let (server, app) = launch([volume], facts: .unfinished)
        server.set("/view/Book", .image(TestPicture.fields(size: Self.pageSize)))
        app.progress.record(path: "Book", page: 3, total: 9)
        let reading = try await open(server, app)
        let session = reading.session, controller = reading.controller
        reading.resize(to: Self.landscape)
        func shown() -> [Int] { session.work?.spreads[safe: session.currentSpread] ?? [] }
        let cut = PageCrop(x: 0, y: 0.048, width: 1, height: 0.904)
        let isUp = await eventually(within: 20) { shown().allSatisfy(reading.isDrawn) }
        XCTAssertTrue(isUp)
        XCTAssertEqual(shown(), [3, 4])
        assert(session.pageRequest(3)?.target.crop, is: .whole)

        controller.zoomScrollView.setZoomScale(3, animated: false)
        XCTAssertTrue(session.isZoomed)
        server.answerFacts(.complete)
        let isKnown = await eventually { session.isLayoutWaiting }
        XCTAssertTrue(isKnown)
        await settle(0.1)
        XCTAssertEqual(shown(), [3, 4])
        assert(session.pageRequest(3)?.target.crop, is: .whole, "magnified")
        XCTAssertTrue(session.isZoomed)

        // Whatever the screen shows on the way is either one or the other.
        controller.resetZoom(animated: false)
        var steps: [String] = []
        let hasChanged = await eventually(within: 20) {
            let isCut = session.pageRequest(3)?.target.crop != .whole
            let step = "\(shown()) \(isCut)"
            if steps.last != step { steps.append(step) }
            return shown() == [2, 3] && shown().allSatisfy(reading.isDrawn)
        }
        XCTAssertTrue(hasChanged)
        XCTAssertEqual(steps, ["[3, 4] false", "[2, 3] true"])
        XCTAssertEqual(session.currentIdx, 3)
        for page in shown() {
            assert(session.pageRequest(page)?.target.crop, is: cut, "page \(page)")
            try assertToThePixel(page, in: reading, CGSize(width: 863, height: 1170), "page \(page)")
        }
        // The one that stands alone now is as large as those in pairs.
        XCTAssertEqual(session.work?.spreads[1], [1])
        let alone = try XCTUnwrap(session.placement(ofSpread: 1, in: Self.landscape)?.pages.first)
        XCTAssertEqual(alone.frame.height, 390, accuracy: 0.001)
        XCTAssertEqual(alone.crop.y, cut.y, accuracy: 1e-6)
    }

    /// Nor does a page change its size while it is being turned.
    func testAPageBeingTurnedKeepsItsMargins() async throws {
        let (server, app) = launch()
        server.set("/view/Book", .image(TestPicture.fields(size: Self.pageSize)))
        let reading = try await open(server, app)
        let session = reading.session, controller = reading.controller, pager = controller.pagerScrollView
        let window = UIWindow(frame: CGRect(origin: .zero, size: PreviewHarness.size))
        window.rootViewController = controller
        window.isHidden = false
        windows.append(window)
        window.layoutIfNeeded()
        let isUp = await eventually(within: 20) { (0...2).allSatisfy(reading.isReady) && reading.isDrawn(0) }
        XCTAssertTrue(isUp)

        func expect(_ isCut: Bool, _ what: String, line: UInt = #line) throws {
            for page in 0...2 {
                assert(session.pageRequest(page)?.target.crop, is: isCut ? Self.sides : .whole,
                       "\(what), page \(page)", line: line)
                XCTAssertEqual(try reading.view(page).request, session.pageRequest(page), what, line: line)
            }
        }
        func setElsewhere(_ isOn: Bool) {
            app.prefs.trimsMargins = isOn
            session.followTrimsMargins()
        }

        // By itself.
        app.prefs.pageTurnAnimation = true
        session.turn(.next)
        XCTAssertTrue(controller.isMoving, "it does not slide")
        setElsewhere(false)
        try expect(true, "sliding")
        let hasLanded = await eventually { !controller.isMoving }
        XCTAssertTrue(hasLanded)
        try expect(false, "landed")

        // Under a finger, and after it.
        try pretend(pager, dragging: true) {
            controller.scrollViewWillBeginDragging(pager)
            setElsewhere(true)
            try expect(false, "dragged")
        }
        try pretend(pager, decelerating: true) {
            setElsewhere(true)
            try expect(false, "gliding")
        }
        controller.scrollViewDidEndDecelerating(pager)
        try expect(true, "at rest")

        // Under two, on the way to the page list.
        let isZooming: @convention(block) (AnyObject) -> Bool = { _ in true }
        try pretend(controller.zoomScrollView,
                    [(#selector(getter: UIScrollView.isZooming), isZooming)]) {
            setElsewhere(false)
            try expect(true, "pinched")
        }
        controller.scrollViewDidEndZooming(controller.zoomScrollView, with: nil, atScale: 1)
        let hasFollowed = await eventually { session.pageRequest(1)?.target.crop == .whole }
        XCTAssertTrue(hasFollowed)
        try expect(false, "let go of")

        // A key turns a magnified page: the next one slides in at the size it
        // will have, instead of changing once it is there.
        controller.zoomScrollView.setZoomScale(3, animated: false)
        XCTAssertTrue(session.isZoomed)
        setElsewhere(true)
        try expect(false, "magnified")
        session.turn(.previous)
        XCTAssertTrue(controller.isMoving, "it does not slide")
        try expect(true, "sliding after a zoom")
        let isBack = await eventually { !controller.isMoving }
        XCTAssertTrue(isBack)
        try expect(true, "back")
    }

    /// Of all that is heard while nothing may change, the newest counts.
    func testTheNewestAnswerIsTheOneThatComes() throws {
        /// nil: still being measured.
        func facts(_ margin: Double?) throws -> LeafFacts {
            let page = PageFacts(name: "1.jpg", trim: PageMargins(
                left: margin ?? 0, top: 0, right: margin ?? 0, bottom: 0))
            return try XCTUnwrap(LeafFacts(leaf: "Book", book: BookFacts(
                path: "Book", complete: margin != nil, pages: [page])))
        }
        let trims = PageTrims(isOn: true)
        func left() -> Double? { trims.cut(of: PageRef(name: "1.jpg", folder: "Book")) { nil }?.left }
        XCTAssertNil(left())
        trims.learn(try facts(nil))
        XCTAssertFalse(trims.isWaiting, "nothing is different")
        for margin in [0.05, 0.08] {
            trims.learn(try facts(margin))
            XCTAssertTrue(trims.isWaiting)
            XCTAssertNil(left())
        }
        trims.adopt()
        XCTAssertFalse(trims.isWaiting)
        XCTAssertEqual(try XCTUnwrap(left()), 0.068, accuracy: 1e-9)

        for margin in [0.05, 0.08] { trims.learn(try facts(margin)) }
        XCTAssertFalse(trims.isWaiting, "it is as before again")
        trims.follow(isOn: false)
        trims.learn(try facts(0.05))
        XCTAssertEqual(try XCTUnwrap(left()), 0.068, accuracy: 1e-9)
        trims.adopt()
        XCTAssertNil(left())
        trims.follow(isOn: true)
        trims.learn(try facts(0.06))
        XCTAssertNil(left())
        trims.adopt()
        XCTAssertEqual(try XCTUnwrap(left()), 0.048, accuracy: 1e-9)
    }

    // MARK: - From chapter to chapter

    /// What the server measured counts for the chapters beside the one being
    /// read, too, whether they are of the same volume or of the next one, or
    /// one that came to the shelf only just now. Turned to, their pages have
    /// the size they keep.
    func testAPageOfAnotherChapterComesInItsSize() async throws {
        let cut = CGSize(width: 1170, height: 2031)
        /// Turns, and looks at page `page` from then on.
        func turn(_ reading: Reading, _ intent: TapIntent, to page: Int, _ title: String,
                  _ label: String, line: UInt = #line) async throws {
            reading.session.turn(intent)
            XCTAssertEqual(reading.session.currentIdx, page, label, line: line)
            XCTAssertEqual(reading.session.chapterTitle, title, label, line: line)
            for look in ["turned to", "later"] {
                XCTAssertEqual(try reading.pixels(page).asked, cut, "\(label), \(look)", line: line)
                XCTAssertEqual(try reading.view(page).request, reading.session.pageRequest(page),
                               "\(label), \(look)", line: line)
                await settle(0.3)
            }
        }

        for inOne in [true, false] {
            // Opened at the start of the second: its facts come late.
            let label = inOne ? "one volume" : "two volumes"
            let (server, app) = launch(Self.volumes(inOne ? ["1", "2", "3", "4"] : ["1", "2"], inOne: inOne),
                                       facts: .unfinished)
            server.set("/view/S", .image(TestPicture.fields(size: Self.pageSize)))
            let folder = inOne ? "S/V" : "S"
            let reading = try await open(server, app, "\(folder)/2", keepsFacts: false)
            let first = reading.session.currentIdx
            XCTAssertEqual(reading.session.chapterTitle, "2", label)
            var isUp = await eventually(within: 20) { reading.isDrawn(first) && reading.isReady(2) }
            XCTAssertTrue(isUp, label)
            XCTAssertEqual(try reading.pixels(first).asked.height, 1755, label)
            // The page list shows a chapter that nobody has opened.
            let last = try XCTUnwrap(reading.session.work?.images.lastIndex { !$0.isSpacer })
            XCTAssertEqual(reading.session.pageTarget(last), reading.session.pageTarget(first), label)
            server.answerFacts(.complete)
            isUp = await eventually(within: 20) {
                [2, first].allSatisfy { page in
                    reading.isReady(page) && (try? reading.pixels(page).asked) == cut
                }
            }
            XCTAssertTrue(isUp, "\(label): \(reading.state(first)), before it \(reading.state(2))")
            XCTAssertEqual(reading.session.pageTarget(last), reading.session.pageTarget(first),
                           "\(label): a page of the same volume, far away")
            try await turn(reading, .previous, to: 2, "1", label)
            try await turn(reading, .next, to: first, "2", label)
        }

        // The next volume is not there when the book is opened.
        let (server, app) = launch(Self.volumes(["1", "2"]))
        server.set("/view/S", .image(TestPicture.fields(size: Self.pageSize)))
        await app.keepFacts("S/1")
        var hasCome = false
        let reading = try await open(server, app, "S/1", keepsFacts: false,
                                     isThere: { $0 == "S/1" || hasCome })
        XCTAssertEqual(reading.session.work?.chapters.count, 1)
        hasCome = true
        reading.session.turn(.next)
        let isKnown = await eventually { app.facts.facts(for: "S/2")?.book.complete == true }
        XCTAssertTrue(isKnown, "nobody has asked about the volume that has come")
        reading.session.turn(.next)
        XCTAssertEqual(reading.session.work?.chapters.count, 1)
        let next = 4
        try await turn(reading, .next, to: next, "2", "a volume that has come")
        let isAhead = await eventually(within: 20) {
            (next...next + 2).allSatisfy { page in
                reading.isReady(page) && (try? reading.pixels(page).asked) == cut
            }
        }
        XCTAssertTrue(isAhead, "\(reading.state(next + 1))")
    }

    // MARK: - Pages of unknown shape

    /// Pictures of page `page` in memory, of whatever height.
    private func drawings(of page: Int, in reading: Reading) throws -> Int {
        let url = try XCTUnwrap(reading.session.pageURL(page))
        return (1500...2000).filter {
            reading.app.pipeline.cached(ImageRequest(
                url: url, target: .exact(width: 1170, height: $0, crop: .whole))) != nil
        }.count
    }

    /// A server that tells nothing about the pages, as of an archive it has
    /// not measured. The first page gives away the shape of the others: they
    /// are made in it, and in no other.
    func testThePagesAheadFollowTheShapeOfTheFirst() async throws {
        let (server, app) = launch(facts: .none)
        let picture = TestPicture.fields(size: Self.pageSize)
        server.set("/view/Book/p00.jpg", .image(picture))
        let reading = try await open(server, app, keepsFacts: false)
        XCTAssertEqual(try reading.pixels(1).asked.height, 1671, "the shape a page is taken to have")
        let isUp = await eventually(within: 20) { reading.isDrawn(0) }
        XCTAssertTrue(isUp)
        await settle(0.1)
        server.set("/view/Book", .image(picture))
        let isAhead = await eventually(within: 20) { (1...4).allSatisfy(reading.isReady) }
        XCTAssertTrue(isAhead, "\((1...4).map(reading.isReady))")
        for page in 0...4 {
            XCTAssertEqual(reading.session.pageRequest(page)?.target,
                           .exact(width: 1170, height: 1755, crop: .whole))
            // Of the first nobody could know it.
            XCTAssertEqual(try drawings(of: page, in: reading), page == 0 ? 2 : 1, "page \(page)")
        }
    }

    /// Scans that are all cut a little differently: each says something new
    /// about the shape of those to come. That must not go on and on.
    func testPagesOfSlightlyDifferentShapesAreNotDrawnAgainAndAgain() async throws {
        let (server, app) = launch(facts: .none)
        let heights = [1500, 1511, 1489, 1520, 1494, 1507, 1483, 1516, 1502]
        for (page, height) in heights.enumerated() {
            server.set("/view/Book/" + PreviewServer.name(page), .image(TestPicture.jpeg(
                TestPicture.color(page), size: CGSize(width: 1000, height: height))))
        }
        let reading = try await open(server, app, keepsFacts: false)
        for page in 0...4 {
            if page > 0 { reading.session.turn(.next) }
            let isUp = await eventually(within: 20) { reading.isDrawn(page) && reading.isReady(page + 1) }
            XCTAssertTrue(isUp, "page \(page): \(reading.state(page))")
            XCTAssertEqual(try reading.pixels(page).asked.height,
                           (CGFloat(heights[page]) * 1.17).rounded(), "page \(page)")
        }
        for page in [3, 2, 1, 0, 1, 2, 3, 4] {
            reading.session.goTo(page: page, animated: false)
            await settle(0.1)
        }
        XCTAssertEqual(server.pageRequests.count, 9, "fetched again")
        // In the shape it was taken to have, which can change once more while
        // it is drawn, and in its own.
        let drawn = try (0...8).map { try drawings(of: $0, in: reading) }
        XCTAssertTrue(drawn.allSatisfy { $0 <= 3 }, "\(drawn)")
    }

    /// The frame of a page that has failed goes with the shape of the others
    /// and with the margins. That is no reason to ask for it again, nor is
    /// its being magnified.
    func testAFailedPageIsNotAskedForWhenItsFrameChanges() async throws {
        for isMagnified in [false, true] {
            let label = isMagnified ? "magnified" : "at its size"
            let (server, app) = launch(facts: .none)
            server.set("/view/Book/p00.jpg", .unreachable)
            let reading = try await open(server, app, keepsFacts: false)
            let hasFailed = await eventually { (try? reading.view(0))?.isShowingFailure == true }
            XCTAssertTrue(hasFailed, label)
            func asks() -> Int { server.pageRequests.filter { $0 == "/view/Book/p00.jpg" }.count }
            XCTAssertEqual(asks(), 1, label)
            if isMagnified {
                let zoom = reading.controller.zoomScrollView
                zoom.setZoomScale(3, animated: false)
                reading.controller.scrollViewDidEndZooming(zoom, with: nil, atScale: 3)
            }

            // Each of the others is of another shape.
            for page in 1...8 {
                server.set("/view/Book/" + PreviewServer.name(page), .image(TestPicture.jpeg(
                    TestPicture.color(page), size: CGSize(width: 1000, height: 1400 + 40 * page))))
            }
            var isGone = false
            let isAhead = await eventually(within: 20) {
                if (try? reading.view(0))?.isShowingFailure != true { isGone = true }
                return (1...2).allSatisfy(reading.isReady)
                    && (try? reading.pixels(0).asked) != CGSize(width: 1170, height: 1671)
            }
            XCTAssertTrue(isAhead, "\(label): \(reading.state(0))")
            XCTAssertEqual(reading.session.isZoomed, isMagnified, label)
            for isOn in [false, true] {
                reading.session.setPaper(isOn ? .white : .night)
                reading.session.setTrimsMargins(isOn)
            }
            await settle()
            let view = try reading.view(0)
            XCTAssertFalse(isGone, "\(label): it looked as if it was on its way")
            XCTAssertTrue(view.isShowingFailure, label)
            XCTAssertFalse(reading.controller.isLoadingPagesOnScreen, "\(label): the others have to wait")
            XCTAssertEqual(asks(), 1, "\(label): asked for again")
            XCTAssertEqual(view.request, reading.session.pageRequest(0), label)

            // When it does come, it is for the frame it has by now.
            reading.controller.resetZoom(animated: false)
            server.set("/view/Book/p00.jpg", .image(TestPicture.jpeg([90, 120, 150], size: Self.pageSize)))
            ImageRetry.shared.networkReturned()
            let isUp = await eventually(within: 20) { reading.isDrawn(0) }
            XCTAssertTrue(isUp, "\(label): \(reading.state(0))")
            XCTAssertEqual(asks(), 2, label)
        }
    }

    /// Nor is it when its margins go or come back.
    func testAFailedPageIsNotAskedForWhenItsMarginsGo() async throws {
        let (server, app) = launch()
        server.set("/view/Book/p00.jpg", .unreachable)
        let reading = try await open(server, app)
        let hasFailed = await eventually { (try? reading.view(0))?.isShowingFailure == true }
        XCTAssertTrue(hasFailed)
        func asks() -> Int { server.pageRequests.filter { $0 == "/view/Book/p00.jpg" }.count }
        assert(try reading.view(0).request?.target.crop, is: Self.sides, "failed")
        for isOn in [false, true] {
            reading.session.setTrimsMargins(isOn)
            let view = try reading.view(0)
            assert(view.request?.target.crop, is: isOn ? Self.sides : .whole, "\(isOn)")
            XCTAssertTrue(view.isShowingFailure, "\(isOn)")
            XCTAssertFalse(view.isLoading, "\(isOn)")
            await settle()
            XCTAssertEqual(asks(), 1, "\(isOn): asked for again")
        }

        server.set("/view/Book/p00.jpg", .image(TestPicture.fields(size: Self.pageSize)))
        ImageRetry.shared.networkReturned()
        let isUp = await eventually(within: 20) { reading.isDrawn(0) }
        XCTAssertTrue(isUp, reading.state(0))
        XCTAssertEqual(asks(), 2)
    }

    // MARK: - Behind the bars

    /// The page is as large as the screen lets it be, and stays that while the
    /// bars come and go with the controls.
    func testThePageFillsTheScreenBehindTheBars() async throws {
        var volume = PreviewServer.Volume("Book", pages: 1)
        volume.sizes = [0: Self.pageSize]
        let (server, app) = launch([volume])
        server.set("/view/Book", .image(TestPicture.fields(size: Self.pageSize)))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first)
        for (screen, bars) in [
            (CGSize(width: 1032, height: 1376), UIEdgeInsets(top: 32, left: 0, bottom: 20, right: 0)),
            (CGSize(width: 874, height: 402), UIEdgeInsets(top: 0, left: 62, bottom: 20, right: 62)),
        ] {
            let session = app.makeSession("Book", withPreviews: false)
            defer { session.close() }
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: screen)
            let host = UIHostingController(
                rootView: ReaderSessionView(session: session).environmentObject(ExternalDisplayStore()))
            window.rootViewController = host
            window.isHidden = false
            windows.append(window)
            window.layoutIfNeeded()
            let own = host.view.safeAreaInsets
            func page() -> PageImageView? { pageViews(of: session.pageURL(0), in: window).first }

            for insets in [bars, .zero, bars] {
                host.additionalSafeAreaInsets = UIEdgeInsets(
                    top: insets.top - own.top, left: insets.left - own.left,
                    bottom: insets.bottom - own.bottom, right: insets.right - own.right)
                window.layoutIfNeeded()
                XCTAssertEqual(host.view.safeAreaInsets, insets)
                let isUp = await eventually(within: 20) { page()?.showsOwnImage == true }
                XCTAssertTrue(isUp, "\(screen), \(insets)")
                await settle()
                XCTAssertEqual(session.viewport, screen, "\(insets)")
                let view = try XCTUnwrap(page())
                let frame = view.convert(view.bounds, to: window)
                XCTAssertEqual(frame.minY, 0, accuracy: 0.5, "\(screen), \(insets)")
                XCTAssertEqual(frame.height, screen.height, accuracy: 0.5, "\(screen), \(insets)")
                XCTAssertEqual(frame.midX, screen.width / 2, accuracy: 0.5, "\(screen), \(insets)")
            }
        }
    }

    // MARK: - Two windows

    private func pageViews(of url: URL?, in view: UIView) -> [PageImageView] {
        if let page = view as? PageImageView { return page.request?.url == url ? [page] : [] }
        return view.subviews.flatMap { pageViews(of: url, in: $0) }
    }

    /// An iPad shows two books side by side, and the switch is one for both.
    func testTheBookInTheOtherWindowFollows() async throws {
        let volumes = ["A", "B"].map { name in
            var volume = PreviewServer.Volume(name, pages: 2)
            volume.sizes = [0: Self.pageSize, 1: Self.pageSize]
            volume.trim = [0.08, 0.06, 0.08, 0.06]
            return volume
        }
        let (server, app) = launch(volumes)
        for volume in volumes {
            server.set("/view/" + volume.path, .image(TestPicture.fields(size: Self.pageSize)))
        }
        await app.keepFacts("A", "B")
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first)
        let sessions = volumes.map { app.makeSession($0.path, withPreviews: false) }
        defer { for session in sessions { session.close() } }
        for session in sessions {
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: PreviewHarness.size)
            window.rootViewController = UIHostingController(
                rootView: ReaderSessionView(session: session).environmentObject(ExternalDisplayStore()))
            window.isHidden = false
            window.layoutIfNeeded()
            windows.append(window)
        }
        /// Both books show their page with its margins, or without.
        func areUp(cut: Bool) -> Bool {
            zip(sessions, windows).allSatisfy { session, window in
                let views = pageViews(of: session.pageURL(0), in: window)
                return !views.isEmpty && views.allSatisfy {
                    $0.showsOwnImage && !$0.isLoading && $0.request == session.pageRequest(0)
                        && ($0.request?.target.crop == .whole) != cut
                }
            }
        }
        var haveFollowed = await eventually(within: 20) { areUp(cut: true) }
        XCTAssertTrue(haveFollowed, "at first")
        for (changed, isOn) in [(0, false), (1, true)] {
            sessions[changed].setTrimsMargins(isOn)
            haveFollowed = await eventually(within: 20) { areUp(cut: isOn) }
            XCTAssertTrue(haveFollowed, "switched to \(isOn) in window \(changed)")
        }

        // So it does with the direction: the second page changes sides.
        func areLaid(_ direction: ReadingDirection) -> Bool {
            zip(sessions, windows).allSatisfy { session, window in
                let places = [0, 1].map { page in
                    pageViews(of: session.pageURL(page), in: window).first.map {
                        $0.convert(CGPoint.zero, to: window).x
                    }
                }
                guard let first = places[0], let second = places[1] else { return false }
                return session.direction == direction && (first < second) == (direction == .leftToRight)
            }
        }
        XCTAssertTrue(areLaid(.rightToLeft))
        for session in sessions { session.flush() }
        let saved = app.progress.entries
        for (changed, direction) in [(0, ReadingDirection.leftToRight), (1, .rightToLeft)] {
            sessions[changed].setDirection(direction)
            haveFollowed = await eventually { areLaid(direction) }
            XCTAssertTrue(haveFollowed, "\(direction) in window \(changed)")
        }
        await settle(0.7)
        XCTAssertEqual(app.progress.entries, saved)
    }
}
