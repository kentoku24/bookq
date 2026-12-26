import BookqCore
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

    override func setUp() async throws {
        StubURLProtocol.reset()
        device = PreviewHarness.makeDevice()
    }

    override func tearDown() async throws {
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
        let server = PreviewServer([volume])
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

    /// Opens the book. Facts that are complete are on the device by then.
    private func open(_ server: PreviewServer, _ app: PreviewHarness, withPreviews: Bool = false,
                      originalImages: Bool = false, keepsFacts: Bool = true, scale: CGFloat = 3,
                      external: ExternalDisplayStore? = nil) async throws -> Reading {
        if keepsFacts { await app.keepFacts("Book") }
        let (session, controller) = try await app.openReader(
            "Book", withPreviews: withPreviews, scale: scale, originalImages: originalImages,
            external: external)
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

            // Two beside each other, and the last one alone at their size.
            reading.resize(to: Self.landscape)
            XCTAssertEqual(reading.session.work?.spreads.last, [8])
            fit = ReaderWork.spreadFit(ars: [2.0 / 3, 2.0 / 3], gap: 1.0 / 3,
                                       in: Self.landscape)
            XCTAssertEqual(fit.height, 390, label)
            let size = CGSize(width: 780, height: 1170)
            let areUp = await eventually(within: 20) { reading.isDrawn(0) && reading.isDrawn(1) }
            XCTAssertTrue(areUp, label)
            for page in [0, 1] {
                try assertToThePixel(page, in: reading, size, "\(label), page \(page)")
                assert(reading.session.pageRequest(page)?.target.crop, is: .whole, label)
            }
            let alone = try XCTUnwrap(reading.session.placement(ofSpread: 4, in: Self.landscape))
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
        for (isSpread, pages) in [(false, [2, 3, 4]), (true, [2, 3])] {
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
        // Beside page 3, both without the paper above and below.
        try await check("on its side", CGSize(width: 863, height: 1170),
                        PageCrop(x: 0, y: 0.048, width: 1, height: 0.904)) {
            reading.resize(to: Self.landscape)
        }
        XCTAssertEqual(session.work?.spreads[session.currentSpread], [2, 3])

        // Where a pair fills the width, the page left over at the end is as
        // large as if it had a partner.
        let wide = CGSize(width: 1366, height: 1024)
        let scales = try [1, 4].map { spread in
            let page = try XCTUnwrap(session.placement(ofSpread: spread, in: wide)?.pages.first)
            return page.frame.height / page.crop.height
        }
        XCTAssertEqual(session.work?.spreads[4], [8])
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
}
