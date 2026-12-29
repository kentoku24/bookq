import BookqCore
import os
import SwiftUI
import UIKit
import XCTest
@testable import Bookq

/// What a reader shows while the pages themselves are still on their way:
/// a real session and pager at 390 × 844 on a 9-page book whose page images
/// arrive only when the test says so.
@MainActor
final class ReaderPreviewTests: XCTestCase {
    private var device: URL!
    private var harnesses: [PreviewHarness] = []
    private var window: UIWindow?

    override func setUp() async throws {
        StubURLProtocol.reset()
        device = PreviewHarness.makeDevice()
    }

    override func tearDown() async throws {
        PerfMonitor.shared = nil
        window?.isHidden = true
        window = nil
        harnesses.forEach { $0.end() }
        for harness in harnesses where harness.pipeline === ImagePipeline.shared {
            try? FileManager.default.removeItem(
                at: ImageDiskCache(root: ImagePipeline.defaultDiskRoot, scope: harness.scope).directory)
        }
        harnesses = []
        try? FileManager.default.removeItem(at: device)
        StubURLProtocol.reset()
    }

    private func bookServer() -> PreviewServer {
        let server = PreviewServer([.init("Book", pages: 9)])
        server.start()
        return server
    }

    private func launch(_ server: PreviewServer, on device: URL? = nil,
                        pipeline: ImagePipeline? = nil) -> PreviewHarness {
        let harness = PreviewHarness(server, device: device ?? self.device, pipeline: pipeline)
        harnesses.append(harness)
        return harness
    }

    /// A page image unlike any preview.
    nonisolated private static let ownColor = [230, 230, 230]
    nonisolated private static let own = TestPicture.jpeg(ownColor, size: PreviewServer.pageSize)

    private func spinner(of view: PageImageView) -> UIActivityIndicatorView? {
        view.subviews.compactMap { $0 as? UIActivityIndicatorView }.first
    }

    /// What `view` shows, at scale 1.
    private func pixels(of view: UIView) throws -> TestPicture.Pixels {
        let image = UIGraphicsImageRenderer(bounds: view.bounds, format: TestPicture.format)
            .image { view.layer.render(in: $0.cgContext) }
        return try XCTUnwrap(TestPicture.Pixels(image))
    }

    // MARK: - Showing

    func testTheCoarsePageIsThereAtOnce() async throws {
        /// Opens the book, turns once and returns the page requests.
        func read(withPreviews: Bool) async throws -> [String] {
            let server = bookServer()
            let app = launch(server, on: device.appendingPathComponent("\(withPreviews)"))
            let (session, controller) = try await app.openReader("Book", withPreviews: withPreviews)
            if withPreviews {
                let ready = await eventually {
                    session.previewImage(ofPage: 1) != nil && session.previewImage(ofPage: 3) != nil
                }
                XCTAssertTrue(ready)
            } else {
                await settle()
            }

            // Page 1's view was there before its preview; page 3's is made by
            // this turn. Nothing else runs until both are checked.
            XCTAssertNil(app.pageView(3, session, controller))
            session.turn(.next)
            controller.view.layoutIfNeeded()
            let page = try XCTUnwrap(app.pageView(1, session, controller))
            let made = try XCTUnwrap(app.pageView(3, session, controller))
            XCTAssertEqual(made.displayedImage != nil, withPreviews)
            XCTAssertEqual(made.showsPreview, withPreviews)
            XCTAssertEqual(made.hasSpinner, !withPreviews)
            XCTAssertEqual(session.currentIdx, 1)
            XCTAssertEqual(page.displayedImage != nil, withPreviews)
            XCTAssertEqual(page.hasSpinner, !withPreviews)
            if withPreviews {
                XCTAssertTrue(page.showsPreview)
                XCTAssertEqual(page.frame.width, 390, accuracy: 0.5)
                XCTAssertEqual(page.frame.height, 565, accuracy: 0.5)
                let shown = try pixels(of: page)
                let color = TestPicture.color(1)
                for (x, y) in [(0, 0), (shown.width - 1, 0), (0, shown.height - 1),
                               (shown.width - 1, shown.height - 1),
                               (shown.width / 2, 0), (shown.width / 2, shown.height - 1)] {
                    XCTAssertTrue(shown.isAt(x, y, color, within: 6),
                                  "\(shown[x, y]) at \(x),\(y): the frame shows beside the picture")
                }
            }
            await settle()
            XCTAssertFalse(StubURLProtocol.requests.contains {
                $0.request.url?.path.hasPrefix("/thumb") == true
            })
            return server.pageRequests.sorted()
        }
        let with = try await read(withPreviews: true)
        let without = try await read(withPreviews: false)
        XCTAssertFalse(with.isEmpty)
        XCTAssertEqual(with, without, "previews change nothing about what else is asked for")
        XCTAssertFalse(with.contains { $0.hasPrefix("/thumb") })
    }

    func testLatePreviewsFillOnlyEmptyFrames() async throws {
        // On an empty frame whose spinner already turns.
        let server = bookServer()
        let pack = PreviewServer.pack(of: server.volumes[0])
        func holdPreviews() -> AsyncGate {
            let gate = AsyncGate()
            server.answerPreviews { _, _ in
                await gate.wait()
                return .init(status: 200, body: pack)
            }
            return gate
        }
        var gate = holdPreviews()
        var app = launch(server)
        var (session, controller) = try await app.openReader("Book")
        let empty = try XCTUnwrap(app.pageView(0, session, controller))
        let turns = await eventually { self.spinner(of: empty)?.isAnimating == true }
        XCTAssertTrue(turns)
        XCTAssertNil(empty.displayedImage)
        gate.resume()
        let filled = await eventually { empty.displayedImage != nil }
        XCTAssertTrue(filled)
        XCTAssertTrue(empty.showsPreview)
        XCTAssertFalse(empty.hasSpinner)
        XCTAssertEqual(spinner(of: empty)?.isAnimating, false)
        session.close()

        // On a page that is already there.
        gate = holdPreviews()
        server.set("/view/Book/p00.jpg", .image(Self.own))
        app = launch(server, on: device.appendingPathComponent("second"))
        (session, controller) = try await app.openReader("Book")
        let page = try XCTUnwrap(app.pageView(0, session, controller))
        let shown = await eventually { page.showsOwnImage }
        XCTAssertTrue(shown)
        let image = page.displayedImage
        gate.resume()
        let arrived = await eventually { session.previewImage(ofPage: 0) != nil }
        XCTAssertTrue(arrived)
        await settle()
        XCTAssertTrue(page.displayedImage === image)
        XCTAssertTrue(page.showsOwnImage)
        XCTAssertFalse(page.showsPreview)
    }

    /// For `testThePageReplacesThePreviewInPlace`. `trim`: the margins of
    /// every page, which the device knows of.
    private func checkThePageReplacesItsPreview(trim: [Double]? = nil) async throws {
        var book = PreviewServer.Volume("Book", pages: 9)
        if let trim { book.trim = trim }
        let server = PreviewServer([book])
        server.start()
        // The same drawing, small and full size.
        let small = TestPicture.fields(size: CGSize(width: 240, height: 348))
        let pack = TestPicture.pack(Array(repeating: small, count: 9))
        server.answerPreviews { _, _ in .init(status: 200, body: pack) }
        let monitor = PerfMonitor()
        PerfMonitor.shared = monitor
        defer { PerfMonitor.shared = nil }
        func tick() {
            let now = CACurrentMediaTime()
            monitor.tick(timestamp: now, targetTimestamp: now + 1.0 / 120)
        }

        let app = launch(server, on: device.appendingPathComponent("cut \(trim != nil)"))
        if trim != nil { await app.keepFacts("Book") }
        monitor.readerOpenBegan(at: CACurrentMediaTime())
        let (session, controller) = try await app.openReader("Book")
        let page = try XCTUnwrap(app.pageView(0, session, controller))
        let spread = try XCTUnwrap(page.superview as? SpreadView)
        let crop = try XCTUnwrap(page.request?.target.crop)
        XCTAssertEqual(crop == .whole, trim == nil)
        let previewed = await eventually { page.showsPreview }
        XCTAssertTrue(previewed)
        controller.view.layoutIfNeeded()
        tick()
        XCTAssertFalse(page.showsOwnImage)
        XCTAssertFalse(spread.showsAllPages)
        XCTAssertEqual(monitor.recorder.total(.readerOpen), 0, "a preview counted as the page")
        XCTAssertTrue(monitor.recorder.isAwaiting(.readerOpen, key: "open"))
        let frame = page.convert(page.bounds, to: controller.view)
        let before = try pixels(of: page)

        // Looked at the moment the page is put up, before a fade could end.
        let picture = try XCTUnwrap(page.subviews.compactMap { $0 as? UIImageView }
            .first { $0.image != nil })
        var fades: [Bool] = []
        let onAspectRatio = page.onAspectRatio
        page.onAspectRatio = { ratio in
            fades.append(picture.alpha != 1 || !(picture.layer.animationKeys() ?? []).isEmpty)
            onAspectRatio?(ratio)
        }
        server.set("/view/Book/p00.jpg",
                   .image(TestPicture.fields(size: PreviewServer.pageSize)))
        let shown = await eventually { page.showsOwnImage }
        XCTAssertTrue(shown)
        XCTAssertEqual(fades, [false], "the page faded in over its preview")
        XCTAssertTrue(spread.showsAllPages)
        tick()
        XCTAssertEqual(monitor.recorder.total(.readerOpen), 1)

        controller.view.layoutIfNeeded()
        XCTAssertEqual(page.convert(page.bounds, to: controller.view), frame)
        let after = try pixels(of: page)
        XCTAssertEqual(after.width, before.width)
        XCTAssertEqual(after.height, before.height)
        // Every point but those on a seam between two fields.
        var moved: [String] = []
        for y in stride(from: 2, to: after.height, by: 9) {
            for x in stride(from: 2, to: after.width, by: 4) {
                let column = (crop.x + crop.width * Double(x) / Double(after.width)) * 3
                let row = (crop.y + crop.height * Double(y) / Double(after.height)) * 4
                guard abs(column - column.rounded()) > 0.05 || column < 0.05 || column > 2.95,
                      abs(row - row.rounded()) > 0.05 || row < 0.05 || row > 3.95 else { continue }
                if !after.isAt(x, y, before[x, y], within: 6) {
                    moved.append("\(x),\(y): \(before[x, y]) → \(after[x, y])")
                }
            }
        }
        XCTAssertEqual(moved, [], "another part of the page is shown")
    }

    func testThePageReplacesThePreviewInPlace() async throws {
        try await checkThePageReplacesItsPreview()
        // Without its margins the page fills the frame with less of it, and so
        // does the preview.
        try await checkThePageReplacesItsPreview(trim: [0.08, 0.06, 0.08, 0.06])

        // On night paper both are printed: white is the paper's own colour.
        let night = bookServer()
        let white = [255, 255, 255], paper = [130, 113, 89]
        let blank = TestPicture.jpeg(white, size: CGSize(width: 240, height: 348))
        night.answerPreviews { _, _ in
            .init(status: 200, body: TestPicture.pack(Array(repeating: blank, count: 9)))
        }
        let reader = launch(night, on: device.appendingPathComponent("night"))
        reader.prefs.paper = .night
        let (book, pager) = try await reader.openReader("Book")
        let first = try XCTUnwrap(reader.pageView(0, book, pager))
        let isPreviewed = await eventually { first.showsPreview }
        XCTAssertTrue(isPreviewed)
        func assertPaper(_ what: String) throws {
            let shown = try pixels(of: first)
            XCTAssertTrue(shown.isAt(shown.width / 2, shown.height / 2, paper, within: 2),
                          "\(what): \(shown[shown.width / 2, shown.height / 2])")
        }
        try assertPaper("the preview")
        night.set("/view/Book/p00.jpg",
                  .image(TestPicture.jpeg(white, size: PreviewServer.pageSize)))
        let isThere = await eventually { first.showsOwnImage }
        XCTAssertTrue(isThere)
        try assertPaper("the page")

        try await checkThePiecesOfALongPageReplaceItsPreview()
    }

    // MARK: - Long strips

    /// 390 × 5850 pt on this screen, in pieces.
    nonisolated private static let stripSize = CGSize(width: 400, height: 6000)

    /// `page` of the book is a long strip, and the device knows it.
    private func launchWithStrip(at page: Int) async -> (PreviewServer, PreviewHarness) {
        var book = PreviewServer.Volume("Book", pages: 9)
        book.sizes = [page: Self.stripSize]
        let server = PreviewServer([book])
        server.start()
        let app = launch(server, on: device.appendingPathComponent(UUID().uuidString))
        await app.keepFacts("Book")
        return (server, app)
    }

    /// Points of the screen that show something else than
    /// `TestPicture.fields` has at that place of the page.
    private func misplaced(on strip: LongStripView) throws -> [String] {
        let shown = try pixels(of: strip)
        var points: [String] = []
        for y in stride(from: 0, to: shown.height, by: 7) {
            for x in stride(from: 0, to: shown.width, by: 13) {
                let column = Double(x) * 3 / 390
                let row = (strip.offset + Double(y)) * 4 / 5850
                // On a seam between two fields it may be either.
                func isSeam(_ value: Double, of count: Double) -> Bool {
                    abs(value - value.rounded()) < 0.03 && 0 < value.rounded() && value.rounded() < count
                }
                if isSeam(column, of: 3) || isSeam(row, of: 4) { continue }
                let color = TestPicture.field(column: Int(column), row: Int(row))
                if !shown.isAt(x, y, color, within: 8) { points.append("\(x),\(y): \(shown[x, y])") }
            }
        }
        return points
    }

    /// For `testThePageReplacesThePreviewInPlace`: the preview is where the
    /// page will be, and each piece takes the place of its part of it.
    private func checkThePiecesOfALongPageReplaceItsPreview() async throws {
        let (server, app) = await launchWithStrip(at: 0)
        let small = TestPicture.fields(size: CGSize(width: 240, height: 3600))
        let pack = TestPicture.pack([small] + Array(repeating: nil, count: 8))
        let gate = AsyncGate()
        server.answerPreviews { _, _ in
            await gate.wait()
            return .init(status: 200, body: pack)
        }
        let (session, controller) = try await app.openReader("Book")
        let strip = try XCTUnwrap(controller.currentStripView)
        let spread = try XCTUnwrap(controller.spreadViews[0])
        XCTAssertEqual(strip.scrollView.contentSize, CGSize(width: 390, height: 5850))
        // Down to where two fields meet.
        session.turn(.next)
        session.turn(.next)
        let offset = strip.offset
        XCTAssertGreaterThan(offset, 844)
        XCTAssertLessThan(offset, 5850 / 4)
        let turns = await eventually {
            strip.pieces.values.contains { self.spinner(of: $0)?.isAnimating == true }
        }
        XCTAssertTrue(turns)

        gate.resume()
        let previewed = await eventually { strip.showsPreview }
        XCTAssertTrue(previewed)
        XCTAssertFalse(strip.pieces.values.contains(where: \.hasSpinner))
        XCTAssertFalse(strip.showsPicture)
        XCTAssertFalse(spread.showsAllPages, "a preview counted as the page")
        XCTAssertEqual(try misplaced(on: strip), [], "the preview")

        // Looked at the moment a piece is put up, before a fade could end.
        var fades: [Bool] = []
        for piece in strip.pieces.values {
            let picture = try XCTUnwrap(piece.subviews.compactMap { $0 as? UIImageView }.first)
            let onAspectRatio = piece.onAspectRatio
            piece.onAspectRatio = { ratio in
                fades.append(picture.alpha != 1 || !(picture.layer.animationKeys() ?? []).isEmpty)
                onAspectRatio?(ratio)
            }
        }
        server.set("/view/Book/p00.jpg", .image(TestPicture.fields(size: Self.stripSize)))
        let shown = await eventually(within: 20) { strip.showsPicture }
        XCTAssertTrue(shown)
        XCTAssertFalse(fades.isEmpty)
        XCTAssertFalse(fades.contains(true), "a piece faded in over the preview")
        XCTAssertTrue(spread.showsAllPages)
        XCTAssertEqual(strip.offset, offset)
        XCTAssertEqual(strip.scrollView.contentSize, CGSize(width: 390, height: 5850))
        XCTAssertEqual(try misplaced(on: strip), [], "the page")
    }

    /// A page may have clear places. The preview, blurred and on white, must
    /// not be seen through them — nor go while a piece is still missing.
    func testNoPreviewShowsThroughALongPage() async throws {
        let (server, app) = await launchWithStrip(at: 0)
        let light = TestPicture.jpeg([225, 225, 225], size: CGSize(width: 240, height: 3600))
        let pack = TestPicture.pack([light] + Array(repeating: nil, count: 8))
        server.answerPreviews { _, _ in .init(status: 200, body: pack) }
        let (session, controller) = try await app.openReader("Book")
        let strip = try XCTUnwrap(controller.currentStripView)
        let previewed = await eventually { strip.showsPreview }
        XCTAssertTrue(previewed)
        XCTAssertTrue(try pixels(of: strip).isAt(300, 400, [225, 225, 225], within: 6))

        /// Each piece shows either itself or its part of the preview.
        var isEither: [Bool] = []
        for piece in strip.pieces.values {
            let onAspectRatio = piece.onAspectRatio
            piece.onAspectRatio = { ratio in
                isEither.append(strip.pieces.values.allSatisfy {
                    ($0.layer.contents == nil) == $0.showsOwnImage
                })
                onAspectRatio?(ratio)
            }
        }
        // A red stripe down the left side, and nothing else.
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let page = UIGraphicsImageRenderer(size: Self.stripSize, format: format).pngData { ctx in
            UIColor(red: 1, green: 0, blue: 0, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 100, height: Self.stripSize.height))
        }
        server.set("/view/Book/p00.jpg", .image(page))
        for step in 0...2 {
            if step > 0 { session.turn(.next) }
            let shown = await eventually(within: 20) { strip.showsPicture }
            XCTAssertTrue(shown)
            let seen = try pixels(of: strip)
            for y in [5, 400, 838] {
                XCTAssertTrue(seen.isAt(50, y, [255, 0, 0], within: 6), "\(step): \(seen[50, y])")
                XCTAssertTrue(seen.isAt(300, y, [0, 0, 0], within: 6), "\(step): \(seen[300, y])")
            }
        }
        XCTAssertGreaterThan(isEither.count, 1)
        XCTAssertFalse(isEither.contains(false))
    }

    /// What lies under the pieces is on the reader's paper, and goes along
    /// when that changes before the page is there.
    func testTheLongPagesPreviewIsOnThePaper() async throws {
        let (server, app) = await launchWithStrip(at: 0)
        let blank = TestPicture.jpeg([255, 255, 255], size: CGSize(width: 240, height: 3600))
        let pack = TestPicture.pack([blank] + Array(repeating: nil, count: 8))
        server.answerPreviews { _, _ in .init(status: 200, body: pack) }
        app.prefs.paper = .night
        let (session, controller) = try await app.openReader("Book")
        let strip = try XCTUnwrap(controller.currentStripView)
        let previewed = await eventually { strip.showsPreview }
        XCTAssertTrue(previewed)
        let asked = await eventually { !server.pageRequests.isEmpty }
        XCTAssertTrue(asked)

        func expect(_ colour: [Int], _ what: String) throws {
            let seen = try pixels(of: strip)
            for y in [5, 400, 838] {
                XCTAssertTrue(seen.isAt(300, y, colour, within: 2), "\(what): \(seen[300, y])")
            }
        }
        try expect([130, 113, 89], "the preview")
        for (paper, colour) in [(ReaderPaper.white, [255, 255, 255]), (.night, [130, 113, 89])] {
            session.setPaper(paper)
            XCTAssertFalse(strip.showsPicture)
            try expect(colour, "the preview, \(paper)")
            // One small picture for the whole page, and for the page list.
            let small = try XCTUnwrap(session.previewImage(ofPage: 0))
            for piece in strip.pieces.values { XCTAssertIdentical(piece.backdrop?.image, small) }
        }
        await settle()
        XCTAssertEqual(server.pageRequests, ["/view/Book/p00.jpg"], "another paper is no other page")

        server.set("/view/Book/p00.jpg", .image(TestPicture.jpeg([255, 255, 255], size: Self.stripSize)))
        let shown = await eventually(within: 20) { strip.showsPicture }
        XCTAssertTrue(shown)
        try expect([130, 113, 89], "the page")
    }

    func testAFailedLongPageKeepsItsPreview() async throws {
        let (server, app) = await launchWithStrip(at: 0)
        let light = TestPicture.jpeg([225, 225, 225], size: CGSize(width: 240, height: 3600))
        let pack = TestPicture.pack([light] + Array(repeating: nil, count: 8))
        server.answerPreviews { _, _ in .init(status: 200, body: pack) }
        let (_, controller) = try await app.openReader("Book")
        let strip = try XCTUnwrap(controller.currentStripView)
        let previewed = await eventually { strip.showsPreview }
        XCTAssertTrue(previewed)

        server.set("/view/Book/p00.jpg", .image(Data("not a picture".utf8)))
        let failed = await eventually { strip.failureNote != nil }
        XCTAssertTrue(failed)
        XCTAssertEqual(strip.failureNote, "1 ページ目 このページは開けません")
        XCTAssertEqual(server.pageRequests.filter { $0 == "/view/Book/p00.jpg" }.count, 2)
        XCTAssertTrue(strip.showsPreview)
        let telling = strip.pieces.values.filter { $0.tellsFailure && $0.isShowingFailure }
        XCTAssertEqual(telling.count, 1)
        let piece = try XCTUnwrap(telling.first)
        piece.layoutIfNeeded()
        let words = piece.failureMessage.convert(piece.failureMessage.bounds, to: strip)
        XCTAssertTrue(strip.bounds.contains(words))
        let shown = try pixels(of: strip)
        for x in [words.minX - 6, words.maxX + 6] {
            let ground = shown[Int(x), Int(words.midY)]
            XCTAssertLessThan(ground.max() ?? 255, 80, "light words on a light picture")
        }
        for y in [10, 834] {
            XCTAssertTrue(shown.isAt(10, y, [225, 225, 225], within: 6), "the picture is gone")
        }
    }

    /// The server's facts can be of an older picture than the one that was
    /// decoded here.
    func testASizeDecodedHereOutweighsTheServers() async throws {
        let (_, app) = await launchWithStrip(at: 0)
        app.pipeline.recordPixelSize(
            PreviewServer.pageSize,
            for: app.api.pageURL(folder: "Book", name: "p00.jpg", original: false),
            generation: app.pipeline.aspectRatioGeneration)
        let (session, controller) = try await app.openReader("Book")
        XCTAssertNotNil(app.facts.facts(for: "Book"))
        XCTAssertNil(controller.currentStripView)
        XCTAssertEqual(session.work?.longStrips, [])
    }

    /// The page on screen comes first, also in pieces and while it is asked
    /// for a second time.
    func testOtherPagesWaitForTheLongPageOnScreen() async throws {
        let first = "/view/Book/p00.jpg"
        let picture = TestPicture.fields(size: Self.stripSize)
        for (answer, asks) in [(PreviewServer.PageAnswer.image(picture), 1), (.status(500), 1),
                               (.status(404), 2),
                               // The pieces out of sight are still being
                               // decoded when those on screen have failed.
                               (.image(Data("not a picture".utf8)), 2)] {
            let (server, app) = await launchWithStrip(at: 0)
            let (session, controller) = try await app.openReader("Book")
            let asked = await eventually { !server.pageRequests.isEmpty }
            XCTAssertTrue(asked)
            // Further down it is still the same page.
            session.turn(.next)
            XCTAssertGreaterThan(try XCTUnwrap(controller.currentStripView).offset, 0)
            await settle(0.4)
            XCTAssertEqual(server.pageRequests, [first], "a page nobody sees yet was asked for")

            server.set(first, answer)
            let others = await eventually(within: 20) {
                Set(server.pageRequests).isSuperset(of: (0..<5).map { "/view/Book/p0\($0).jpg" })
            }
            XCTAssertTrue(others, "nothing followed the page on screen: \(server.pageRequests)")
            XCTAssertEqual(server.pageRequests.prefix(asks).filter { $0 == first }.count, asks,
                           "\(server.pageRequests)")
            XCTAssertEqual(server.pageRequests.filter { $0 == first }.count, asks)
            session.close()
        }
    }

    /// A page out of reach has failed for now. The pieces that a step adds
    /// out of sight must hold back neither other pages nor themselves.
    func testALongPageOutOfReachHoldsNothingBack() async throws {
        let (server, app) = await launchWithStrip(at: 0)
        server.set("/view/Book/p00.jpg", .status(500))
        let (session, controller) = try await app.openReader("Book")
        // On a screen the steps slide.
        let window = UIWindow(frame: CGRect(origin: .zero, size: PreviewHarness.size))
        window.rootViewController = controller
        window.isHidden = false
        self.window = window
        window.layoutIfNeeded()
        let strip = try XCTUnwrap(controller.currentStripView)
        let failed = await eventually { strip.failureNote != nil }
        XCTAssertTrue(failed)
        for step in 1...4 {
            session.turn(.next)
            // Past its end, where more pieces come.
            await settle(0.6)
            let hasEnded = await eventually {
                !strip.pieces.values.contains(where: \.isAwaitingPage)
            }
            XCTAssertTrue(hasEnded, "after \(step) steps some piece waits for ever")
            XCTAssertFalse(strip.isAwaitingPage)
        }
        XCTAssertEqual(session.currentIdx, 0)

        let url = try XCTUnwrap(session.pageURL(8))
        XCTAssertFalse(server.pageRequests.contains(url.path))
        let pipeline = app.pipeline
        let other = Task {
            try await pipeline.image(
                ImageRequest(url: url, target: .fit(width: 384, height: 384)), priority: .normal)
        }
        let isAsked = await eventually { server.pageRequests.contains(url.path) }
        XCTAssertTrue(isAsked, "other pages are still held back")
        other.cancel()
    }

    func testClosingTheBookDropsThePiecesOfALongPage() async throws {
        // Beside the page on screen: its pieces were held back.
        var (server, app) = await launchWithStrip(at: 1)
        var (session, controller) = try await app.openReader("Book")
        let beside = try XCTUnwrap(controller.spreadViews[1]?.stripView)
        XCTAssertTrue(beside.isAwaitingPage)
        await settle()
        session.close()
        XCTAssertFalse(beside.isAwaitingPage)
        await settle(1)
        XCTAssertEqual(server.pageRequests, ["/view/Book/p00.jpg"],
                       "pieces that were held back went out as the book closed")

        // On screen: they go with the screen, and are not asked for again.
        (server, app) = await launchWithStrip(at: 0)
        (session, controller) = try await app.openReader("Book")
        let strip = try XCTUnwrap(controller.currentStripView)
        let asked = await eventually { !server.pageRequests.isEmpty }
        XCTAssertTrue(asked)
        session.close()
        controller.teardown()
        XCTAssertFalse(strip.isAwaitingPage)
        XCTAssertTrue(strip.pieces.isEmpty)
        server.set("/view", .status(404))
        await settle(1)
        XCTAssertEqual(server.pageRequests, ["/view/Book/p00.jpg"])
    }

    // MARK: - Reading

    func testReadingGoesOnOverPreviews() async throws {
        let server = bookServer()
        let app = launch(server)
        let (session, controller) = try await app.openReader("Book")
        let ready = await eventually { session.previewImage(ofPage: 2) != nil }
        XCTAssertTrue(ready)
        for (intent, page) in [(TapIntent.next, 1), (.next, 2), (.previous, 1)] {
            session.turn(intent)
            controller.view.layoutIfNeeded()
            XCTAssertEqual(session.currentIdx, page)
            XCTAssertEqual(app.pageView(page, session, controller)?.showsPreview, true)
        }
        XCTAssertEqual(session.counterText, "2 / 9")
        let saved = await eventually { app.progress.entries["Book"]?.page == 1 }
        XCTAssertTrue(saved, "the position is saved without a page having arrived")
    }

    func testOtherPagesWaitForThePageOnScreen() async throws {
        let first = "/view/Book/p00.jpg"
        for answer in [PreviewServer.PageAnswer.image(Self.own), .status(500)] {
            let server = bookServer()
            let app = launch(server, on: device.appendingPathComponent(UUID().uuidString))
            let (session, _) = try await app.openReader("Book")
            let asked = await eventually { !server.pageRequests.isEmpty }
            XCTAssertTrue(asked)
            await settle(0.4)
            XCTAssertEqual(server.pageRequests, [first], "a page nobody sees yet was asked for")

            // The page list's thumbnails do not wait.
            let thumb = try XCTUnwrap(session.thumbnailURL(ofPage: 5, width: 400))
            server.set("/thumb", .image(Self.own))
            let pipeline = app.pipeline
            let listed = Task {
                try await pipeline.image(
                    ImageRequest(url: thumb, target: .fit(width: 384, height: 384)), priority: .normal)
            }
            let thumbAsked = await eventually { server.pageRequests == [first, thumb.path] }
            XCTAssertTrue(thumbAsked, "the thumbnail waited too: \(server.pageRequests)")
            listed.cancel()

            server.set(first, answer)
            let others = await eventually {
                Set(server.pageRequests).isSuperset(of: (0..<5).map { "/view/Book/p0\($0).jpg" })
            }
            XCTAssertTrue(others, "nothing followed the page on screen: \(server.pageRequests)")
            session.close()
        }
    }

    func testPreviewsNeverHoldUpThePage() async throws {
        let answers: [(String, PreviewServer.PreviewAnswer)] = [
            ("never answers", { _, _ in
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                return .init(status: 404, body: Data())
            }),
            ("still making them", { _, _ in
                .init(status: 202, body: Data(), headers: ["Retry-After": "2"])
            }),
            ("has none", { _, _ in .init(status: 404, body: Data()) }),
        ]
        for (name, answer) in answers {
            let server = bookServer()
            server.answerPreviews(answer)
            server.set("/view/Book/p00.jpg", .image(Self.own))
            let app = launch(server, on: device.appendingPathComponent(UUID().uuidString))
            let (session, controller) = try await app.openReader("Book")
            let page = try XCTUnwrap(app.pageView(0, session, controller))
            let shown = await eventually { page.showsOwnImage }
            XCTAssertTrue(shown, name)
            XCTAssertEqual(server.pageRequests.first, "/view/Book/p00.jpg", name)
            let asked = await eventually { !server.previewRequests("Book").isEmpty }
            XCTAssertTrue(asked, name)
            XCTAssertNil(session.previewImage(ofPage: 0), name)
            session.close()
        }
    }

    func testAFailedPageKeepsItsPreview() async throws {
        // The page fails under a preview that is already up.
        let server = bookServer()
        let earlier = launch(server)
        let (reading, pager) = try await earlier.openReader("Book")
        let first = try XCTUnwrap(earlier.pageView(0, reading, pager))
        let previewed = await eventually { first.showsPreview }
        XCTAssertTrue(previewed)
        XCTAssertFalse(first.isShowingFailure)
        let preview = first.displayedImage
        server.set("/view/Book/p00.jpg", .status(500))
        let refused = await eventually { first.isShowingFailure }
        XCTAssertTrue(refused)
        XCTAssertEqual(first.failureNote, "1 ページ目 このページは読み込めませんでした")
        XCTAssertTrue(first.showsPreview)
        XCTAssertTrue(first.displayedImage === preview)
        XCTAssertNotNil(earlier.keptPack("Book"))
        earlier.end()

        // The next launch, without a network: the page may fail before the
        // kept copy is read.
        StubURLProtocol.failWith = .notConnectedToInternet
        server.set("/view/Book/p00.jpg", .unreachable)
        server.set("/view", .unreachable)
        let app = launch(server)
        let (session, controller) = try await app.openReader("Book")
        let page = try XCTUnwrap(app.pageView(0, session, controller))
        let failed = await eventually { page.isShowingFailure && page.displayedImage != nil }
        XCTAssertTrue(failed)
        XCTAssertTrue(page.showsPreview)
        XCTAssertFalse(page.hasSpinner)
        let color = try XCTUnwrap(TestPicture.middle(of: page.displayedImage))
        XCTAssertTrue(zip(color, TestPicture.color(0)).allSatisfy { abs($0 - $1) <= 3 })

        StubURLProtocol.failWith = nil
        server.set("/view/Book/p00.jpg", .image(Self.own))
        ImageRetry.shared.networkReturned()
        let shown = await eventually { page.showsOwnImage }
        XCTAssertTrue(shown)
        XCTAssertFalse(page.isShowingFailure)
        XCTAssertFalse(page.showsPreview)
    }

    /// The words are made for the reader's own dark ground; the picture
    /// under them can be as light as they are.
    func testTheReasonIsReadableOverAPreview() async throws {
        let server = bookServer()
        let light = TestPicture.jpeg([225, 225, 225], size: CGSize(width: 240, height: 348))
        let pack = TestPicture.pack(Array(repeating: light, count: 9))
        server.answerPreviews { _, _ in .init(status: 200, body: pack) }
        let app = launch(server)
        let (session, controller) = try await app.openReader("Book")
        let page = try XCTUnwrap(app.pageView(0, session, controller))
        let previewed = await eventually { page.showsPreview }
        XCTAssertTrue(previewed)
        let first = "/view/Book/p00.jpg"
        XCTAssertEqual(server.pageRequests, [first])

        server.set(first, .image(Data("not a picture".utf8)))
        let failed = await eventually { page.isShowingFailure }
        XCTAssertTrue(failed)
        XCTAssertTrue(page.showsPreview)
        XCTAssertEqual(page.failureNote, "1 ページ目 このページは開けません")
        XCTAssertEqual(page.failureMessage.text, "このページは開けません")
        XCTAssertEqual(server.pageRequests.filter { $0 == first }.count, 2)

        page.layoutIfNeeded()
        let words = page.failureMessage.convert(page.failureMessage.bounds, to: page)
        XCTAssertTrue(page.bounds.contains(words))
        let shown = try pixels(of: page)
        for x in [words.minX - 6, words.maxX + 6] {
            let ground = shown[Int(x), Int(words.midY)]
            XCTAssertLessThan(ground.max() ?? 255, 80, "light words on a light picture")
        }
        XCTAssertTrue(shown.isAt(10, 10, [225, 225, 225], within: 6), "the picture is gone")
    }

    /// Waiting for the page on screen, and being given up while waiting, says
    /// nothing about a page: only two requests may fail before the reader
    /// has to ask.
    func testPagesHeldBackAreNotCountedAsFailed() async throws {
        let server = bookServer()
        let app = launch(server)
        await app.keepFacts("Book")
        let pipeline = app.pipeline
        let url = app.api.pageURL(folder: "Book", name: "p05.jpg", original: false)
        let request = ImageRequest(url: url, target: .fit(width: 390, height: 844))
        server.set(url.path, .image(Self.own))
        var hold: ImagePipeline.PageHold? = pipeline.holdOtherPages()
        for _ in 0..<3 {
            let waiting = Task { try await pipeline.image(request, priority: .normal) }
            await settle(0.05)
            waiting.cancel()
            _ = await waiting.result
            // Longer than a fetch outlives its last waiter.
            await settle(0.3)
        }
        XCTAssertNotNil(hold)
        XCTAssertEqual(server.pageRequests, [])
        hold = nil
        let image = try await pipeline.image(request, priority: .normal)
        XCTAssertGreaterThan(image.image.size.width, 0)
        XCTAssertEqual(server.pageRequests, [url.path])
    }

    /// The kept pack was made while the server could not read the page; the
    /// one that replaces it has the picture.
    func testAPictureTheKeptPackLackedIsShown() async throws {
        let server = bookServer()
        let whole = PreviewServer.pack(of: server.volumes[0])
        let partial = TestPicture.pack((0..<9).map {
            $0 == 0 ? nil : TestPicture.jpeg(TestPicture.color($0), size: CGSize(width: 240, height: 348))
        })
        server.answerPreviews { _, _ in
            .init(status: 200, body: partial, headers: ["ETag": "\"partial\""])
        }
        let earlier = launch(server)
        await earlier.keepFacts("Book")
        await earlier.keepPack("Book")
        earlier.end()

        let gate = AsyncGate()
        server.answerPreviews { _, _ in
            await gate.wait()
            return .init(status: 200, body: whole, headers: ["ETag": "\"whole\""])
        }
        let app = launch(server)
        let (session, controller) = try await app.openReader("Book")
        let ready = await eventually { session.previewImage(ofPage: 1) != nil }
        XCTAssertTrue(ready, "the kept pack is used")
        let page = try XCTUnwrap(app.pageView(0, session, controller))
        XCTAssertNil(page.displayedImage)
        gate.resume()
        let filled = await eventually { page.showsPreview }
        XCTAssertTrue(filled)
        XCTAssertFalse(page.hasSpinner)
    }

    /// More pages than are kept decoded at once.
    private func longBook() -> (server: PreviewServer, pack: Data) {
        let server = PreviewServer([.init("Book", pages: 90)])
        server.start()
        let small = TestPicture.jpeg([90, 90, 90], size: CGSize(width: 24, height: 35))
        return (server, TestPicture.pack(Array(repeating: small, count: 90)))
    }

    /// A long page list scrolled while the server still makes the pictures.
    func testAScrolledListDoesNotCrowdOutThePageOnScreen() async throws {
        let (server, pack) = longBook()
        server.answerPreviews { _, asked in
            asked == 1 ? .init(status: 202, body: Data(), headers: ["Retry-After": "2"])
                : .init(status: 200, body: pack)
        }
        let app = launch(server)
        let (session, controller) = try await app.openReader("Book")
        let waits = await eventually { app.clock.sleeping == 1 }
        XCTAssertTrue(waits)
        for page in 0..<90 { session.thumbnailAppeared(ofPage: page) }
        for page in 0..<90 { session.thumbnailDisappeared(ofPage: page) }
        let page = try XCTUnwrap(app.pageView(0, session, controller))
        XCTAssertNil(page.displayedImage)
        // Looked at after each batch: what is made too much is let go of
        // again.
        let near = session.prefetchPages
        var made: Set<Int> = []
        let watch = app.previews.changes.sink {
            made.formUnion((0..<90).filter { session.previewImage(ofPage: $0) != nil })
        }
        defer { watch.cancel() }
        app.clock.advance(by: 2)
        let filled = await eventually { page.showsPreview && made.isSuperset(of: near) }
        XCTAssertTrue(filled)
        await settle()
        XCTAssertEqual(made.subtracting(near), [], "made for pages that are gone")
    }

    /// A page list longer than what is kept decoded pushes out the pictures
    /// of the pages being read. Their views are made anew by each of these,
    /// and must not stay empty.
    func testPagesLaidOutAnewAfterALongListHaveTheirPreviews() async throws {
        let (server, pack) = longBook()
        server.answerPreviews { _, _ in .init(status: 200, body: pack) }
        let landscape = CGSize(width: 844, height: 390)

        func check(_ name: String, page: Int = 0, inPairs: Bool = false,
                   _ layOutAnew: (ReaderSession, ReaderPagerController) -> Void) async throws {
            let app = launch(server, on: device.appendingPathComponent(UUID().uuidString))
            let (session, controller) = try await app.openReader("Book")
            session.prefs.landscapeSpread = inPairs
            session.prefs.landscapePeek = true
            resize(session, controller, to: landscape)
            func isShown() -> Bool {
                controller.view.layoutIfNeeded()
                return app.pageView(page, session, controller)?.showsPreview == true
            }
            let before = await eventually { isShown() }
            XCTAssertTrue(before, name)

            // The latest first, so 31 comes last.
            let list = 30..<90
            XCTAssertGreaterThan(list.count, PreviewStore.maxDecoded)
            for listed in list { session.thumbnailAppeared(ofPage: listed) }
            let all = await eventually { session.previewImage(ofPage: 31) != nil }
            XCTAssertTrue(all, name)
            XCTAssertNil(session.previewImage(ofPage: page), "\(name): still decoded")
            for listed in list { session.thumbnailDisappeared(ofPage: listed) }
            XCTAssertTrue(isShown(), "\(name): lost with the list")

            let old = app.pageView(page, session, controller)?.displayedImage
            layOutAnew(session, controller)
            let after = await eventually {
                isShown() && app.pageView(page, session, controller)?.displayedImage !== old
            }
            XCTAssertTrue(after, "\(name): an empty frame, or not laid out anew")
            app.end()
        }

        try await check("direction") { session, _ in session.setDirection(.leftToRight) }
        try await check("peek") { session, _ in session.setLandscapePeek(false) }
        try await check("pairs") { session, _ in session.setLandscapeSpread(true) }
        try await check("other pairs", inPairs: true) { session, _ in
            session.evidence.pins = [0: .together]
            session.regroup()
        }
        try await check("rotation") { session, controller in
            self.resize(session, controller, to: PreviewHarness.size)
        }
        // The page being read turns out to be a double page: the strip is
        // fitted to it, and its neighbour is still on its way.
        let double = TestPicture.jpeg(Self.ownColor, size: CGSize(width: 1130, height: 780))
        try await check("the page's own shape", page: 1) { _, _ in
            server.set("/view/Book/p00.jpg", .image(double))
        }
    }

    private func resize(_ session: ReaderSession, _ controller: ReaderPagerController,
                        to size: CGSize) {
        session.viewportChanged(size)
        controller.view.frame = CGRect(origin: .zero, size: size)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
    }

    func testClosingTheBookSendsNothing() async throws {
        let server = bookServer()
        let app = launch(server)
        let (session, _) = try await app.openReader("Book")
        let asked = await eventually { !server.pageRequests.isEmpty }
        XCTAssertTrue(asked)
        await settle()
        XCTAssertEqual(server.pageRequests, ["/view/Book/p00.jpg"])
        session.close()
        await settle(1)
        XCTAssertEqual(server.pageRequests, ["/view/Book/p00.jpg"],
                       "pages that were held back went out as the book closed")

        // The hold went with the book.
        let url = try XCTUnwrap(session.pageURL(5))
        server.set("/view", .image(Self.own))
        let pipeline = app.pipeline
        let later = Task {
            try await pipeline.image(
                ImageRequest(url: url, target: .fit(width: 384, height: 384)), priority: .low)
        }
        let sent = await eventually { server.pageRequests.contains(url.path) }
        XCTAssertTrue(sent)
        later.cancel()
    }

    // MARK: - The page list and the scrubber

    /// Draws `view` in a window as it is on screen.
    private func show(_ view: some View) {
        let host = UIHostingController(rootView: view)
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let bounds = CGRect(origin: .zero, size: PreviewHarness.size)
        let window = window ?? scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: bounds)
        window.frame = bounds
        window.rootViewController = host
        window.makeKeyAndVisible()
        self.window = window
    }

    private func windowPixels() throws -> TestPicture.Pixels {
        let view = try XCTUnwrap(window?.rootViewController?.view)
        view.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: view.bounds, format: TestPicture.format)
            .image { _ in _ = view.drawHierarchy(in: view.bounds, afterScreenUpdates: true) }
        return try XCTUnwrap(TestPicture.Pixels(image))
    }

    /// Where a picture `color` is shown, once it is and has stopped moving.
    private func frame(of color: TestPicture.RGB) async throws -> CGRect? {
        var last: CGRect?
        for _ in 0..<60 {
            let found = try windowPixels().bounds(of: color).map {
                CGRect(x: $0.x.lowerBound, y: $0.y.lowerBound, width: $0.x.count, height: $0.y.count)
            }
            if let found, found == last { return found }
            last = found
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        return nil
    }

    /// A picture's frame of `size` around where its colour was found: the
    /// outermost pixels are blended with what is around it.
    private func pictureFrame(_ size: CGSize, around found: CGRect) -> CGRect {
        CGRect(x: found.midX - size.width / 2, y: found.midY - size.height / 2,
               width: size.width, height: size.height)
    }

    /// Every pixel of `frame` but its outer 4 pt is `color`.
    private func isFilled(_ frame: CGRect, with color: TestPicture.RGB) throws -> Bool {
        let shown = try windowPixels()
        let inner = frame.insetBy(dx: 4, dy: 4)
        return (Int(inner.minY)..<Int(inner.maxY)).allSatisfy { y in
            (Int(inner.minX)..<Int(inner.maxX)).allSatisfy { shown.isAt($0, y, color) }
        }
    }

    /// A preview comes on white. It is shown on the reader's paper, as the
    /// page after it will be, and goes along when the paper changes — also
    /// where the page never comes.
    func testPreviewsAreShownOnThePaper() async throws {
        func printed(_ page: Int, on tone: Tone) -> TestPicture.RGB {
            let color = TestPicture.color(page), tables = tone.tables
            return [Int(tables.red[color[0]]), Int(tables.green[color[1]]),
                    Int(tables.blue[color[2]])]
        }
        let server = bookServer()
        let app = launch(server, pipeline: .shared)
        app.prefs.paper = .night
        let (session, controller) = try await app.openReader("Book")
        let page = try XCTUnwrap(app.pageView(0, session, controller))
        let previewed = await eventually { page.showsPreview }
        XCTAssertTrue(previewed)
        func assertPage(isOn tone: Tone, line: UInt = #line) throws {
            XCTAssertTrue(page.showsPreview, line: line)
            let color = try XCTUnwrap(TestPicture.middle(of: page.displayedImage), line: line)
            let wanted = printed(0, on: tone)
            XCTAssertTrue(zip(color, wanted).allSatisfy { abs($0 - $1) <= 3 },
                          "\(color) is not \(wanted)", line: line)
        }
        try assertPage(isOn: .night)
        session.setPaper(.cream)
        controller.view.layoutIfNeeded()
        try assertPage(isOn: .cream)

        server.set("/view/Book/p00.jpg", .status(500))
        let failed = await eventually { page.isShowingFailure }
        XCTAssertTrue(failed)
        session.setPaper(.night)
        controller.view.layoutIfNeeded()
        try assertPage(isOn: .night)

        let known = await eventually { session.knownAspectRatio(ofPage: 4) != nil }
        XCTAssertTrue(known, "no page sizes")
        session.overviewPresented = true
        show(OverviewView(session: session))
        for paper in [ReaderPaper.night, .cream] {
            session.setPaper(paper)
            let listed = try await frame(of: printed(4, on: Tone(paper, brightness: 1)))
            XCTAssertNotNil(listed, "the page list, \(paper)")
        }
        show(ReaderScrubberBubble(session: session, value: 3))
        let bubbled = try await frame(of: printed(3, on: .cream))
        XCTAssertNotNil(bubbled, "the bubble")
    }

    /// So are the volumes read on into, be they there from the start or not:
    /// what is loaded ahead of them, and their previews.
    func testTheNextVolumeIsOnThePaper() async throws {
        let server = PreviewServer([.init("S/a", pages: 1), .init("S/b", pages: 1), .init("S/c", pages: 3)])
        server.start()
        server.set("/view/S/", .image(Self.own))
        let app = launch(server)
        app.prefs.paper = .night
        var hasCome = false
        let (session, _) = try await app.openReader("S/a") { $0 != "S/c" || hasCome }
        func url(_ volume: String, _ page: Int) -> URL {
            app.api.pageURL(folder: "S/\(volume)", name: PreviewServer.name(page), original: false)
        }
        func isAhead(_ url: URL, on tone: Tone) async -> Bool {
            let isThere = await eventually { app.pipeline.cachedAnySize(for: url, on: tone) != nil }
            return isThere && Tone.levels.allSatisfy {
                $0 == tone.level || app.pipeline.cachedAnySize(for: url, on: Tone(level: $0)) == nil
            }
        }
        let isNextAhead = await isAhead(url("b", 0), on: .night)
        XCTAssertTrue(isNextAhead)
        session.turn(.next)
        hasCome = true
        session.turn(.next)
        XCTAssertEqual(session.chapterTitle, "c")
        let isLastAhead = await isAhead(url("c", 1), on: .night)
        XCTAssertTrue(isLastAhead)

        let second = session.currentIdx + 1
        let isPreviewed = await eventually { session.previewImage(ofPage: second) != nil }
        XCTAssertTrue(isPreviewed)
        for (paper, tone) in [(ReaderPaper.night, Tone.night), (.cream, .cream)] {
            session.setPaper(paper)
            let tables = tone.tables, plain = TestPicture.color(1)
            let printed = [tables.red[plain[0]], tables.green[plain[1]], tables.blue[plain[2]]].map(Int.init)
            let color = try XCTUnwrap(TestPicture.middle(of: session.previewImage(ofPage: second)))
            XCTAssertTrue(zip(color, printed).allSatisfy { abs($0 - $1) <= 3 }, "\(color) is not \(printed)")
        }
        XCTAssertEqual(server.pageRequests.count, Set(server.pageRequests).count, "fetched again")
    }

    /// A thumbnail that the page list has printed is of no use on another
    /// paper: the preview takes its place, at once or as soon as it is there.
    func testAPreviewReplacesAThumbnailOnTheOldPaper() async throws {
        for isReady in [true, false] {
            let server = bookServer()
            let pack = PreviewServer.pack(of: server.volumes[0]), gate = AsyncGate()
            server.answerPreviews { _, _ in
                await gate.wait()
                return .init(status: 200, body: pack)
            }
            server.set("/thumb", .image(Self.own))
            let app = launch(server, on: device.appendingPathComponent("\(isReady)"))
            app.prefs.paper = .night
            _ = try await app.pipeline.image(ImageRequest(
                url: app.api.thumbURL(folder: "Book", name: "p00.jpg", w: 400),
                target: .fit(width: 384, height: 384), tone: .night))
            let (session, controller) = try await app.openReader("Book")
            let page = try XCTUnwrap(app.pageView(0, session, controller))
            func isShowing(_ color: TestPicture.RGB, on tone: Tone) -> Bool {
                let tables = tone.tables
                let wanted = [tables.red[color[0]], tables.green[color[1]], tables.blue[color[2]]]
                return TestPicture.middle(of: page.displayedImage).map {
                    zip($0, wanted).allSatisfy { abs($0 - Int($1)) <= 3 }
                } == true
            }
            if isReady {
                gate.resume()
                let ready = await eventually { session.previewImage(ofPage: 0) != nil }
                XCTAssertTrue(ready)
            }
            XCTAssertTrue(page.showsPlaceholder)
            XCTAssertFalse(page.showsPreview, "the thumbnail is the sharper one")
            XCTAssertTrue(isShowing(Self.ownColor, on: .night))

            session.setPaper(.cream)
            controller.view.layoutIfNeeded()
            XCTAssertNotNil(page.displayedImage, "an empty frame")
            if !isReady { gate.resume() }
            let followed = isReady ? isShowing(TestPicture.color(0), on: .cream)
                : await eventually { isShowing(TestPicture.color(0), on: .cream) }
            XCTAssertTrue(followed, "left on the old paper (\(isReady))")
            XCTAssertTrue(page.showsPreview)
            XCTAssertFalse(page.hasSpinner)
            session.close()
        }
    }

    /// A printed preview takes as much memory as the white one. It goes with
    /// it, and before it when memory runs short.
    func testAPrintedPreviewIsNotKeptForItself() async throws {
        let app = launch(bookServer())
        app.prefs.paper = .night
        let (session, _) = try await app.openReader("Book")
        let small = TestPicture.jpeg([255, 255, 255], size: CGSize(width: 240, height: 348))
        weak var printed: UIImage?
        try autoreleasepool {
            let white = try XCTUnwrap(UIImage(data: small))
            printed = session.onPaper(white)
            XCTAssertNotNil(printed)
            XCTAssertTrue(session.onPaper(white) === printed, "made again")
        }
        XCTAssertNil(printed, "outlives the picture it was made from")

        let white = try XCTUnwrap(UIImage(data: small))
        autoreleasepool {
            printed = session.onPaper(white)
            XCTAssertNotNil(printed)
            NotificationCenter.default.post(
                name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        }
        XCTAssertNil(printed, "kept in spite of the memory warning")
        let again = try XCTUnwrap(TestPicture.middle(of: session.onPaper(white)))
        XCTAssertTrue(zip(again, [130, 113, 89]).allSatisfy { abs($0 - $1) <= 2 }, "\(again)")
    }

    /// Two windows show the same volume, and the one that printed the preview
    /// is closed first: the other lets go of it all the same.
    func testAPreviewPrintedInAnotherWindowIsLetGoOf() throws {
        let small = TestPicture.jpeg([255, 255, 255], size: CGSize(width: 240, height: 348))
        let white = try XCTUnwrap(UIImage(data: small))
        let here = PaperPrints()
        weak var printed: UIImage?
        autoreleasepool {
            var there: PaperPrints? = PaperPrints()
            printed = there?.print(of: white, on: .night)
            XCTAssertNotNil(printed)
            XCTAssertTrue(here.print(of: white, on: .night) === printed, "made again")
            there = nil
            NotificationCenter.default.post(
                name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        }
        XCTAssertNil(printed, "kept in spite of the memory warning")
    }

    /// The same once a long page list has pushed the preview on screen out
    /// of the store: it is made again, on the new paper.
    func testAPreviewLetGoOfFollowsThePaper() async throws {
        let (server, pack) = longBook()
        server.answerPreviews { _, _ in .init(status: 200, body: pack) }
        let app = launch(server)
        app.prefs.paper = .cream
        let (session, controller) = try await app.openReader("Book")
        let page = try XCTUnwrap(app.pageView(0, session, controller))
        func isShown(on tone: Tone) -> Bool {
            let tables = tone.tables
            let wanted = [tables.red[90], tables.green[90], tables.blue[90]].map(Int.init)
            return page.showsPreview && TestPicture.middle(of: page.displayedImage).map {
                zip($0, wanted).allSatisfy { abs($0 - $1) <= 3 }
            } == true
        }
        let previewed = await eventually { isShown(on: .cream) }
        XCTAssertTrue(previewed)
        // The latest first, so 31 comes last.
        for listed in 30..<90 { session.thumbnailAppeared(ofPage: listed) }
        let all = await eventually { session.previewImage(ofPage: 31) != nil }
        XCTAssertTrue(all)
        XCTAssertNil(session.previewImage(ofPage: 0), "still decoded")
        for listed in 30..<90 { session.thumbnailDisappeared(ofPage: listed) }

        session.setPaper(.night)
        controller.view.layoutIfNeeded()
        XCTAssertTrue(page.showsPreview, "an empty frame")
        let followed = await eventually { isShown(on: .night) }
        XCTAssertTrue(followed, "left on the old paper")
    }

    /// The value the scrubber's thumb is at.
    @Observable @MainActor
    fileprivate final class Scrubbing {
        var value: Int
        init(_ value: Int) { self.value = value }
    }

    fileprivate struct ScrubbedBubble: View {
        let session: ReaderSession
        let scrubbing: Scrubbing

        var body: some View { ReaderScrubberBubble(session: session, value: scrubbing.value) }
    }

    /// The scrubber passes a page while the server still makes the pictures.
    func testNothingIsMadeForAThumbnailThatIsGone() async throws {
        let server = bookServer()
        let pack = PreviewServer.pack(of: server.volumes[0])
        server.answerPreviews { _, asked in
            asked == 1 ? .init(status: 202, body: Data(), headers: ["Retry-After": "2"])
                : .init(status: 200, body: pack)
        }
        let app = launch(server, pipeline: .shared)
        let (session, _) = try await app.openReader("Book")
        let waits = await eventually { app.clock.sleeping == 1 }
        XCTAssertTrue(waits)
        let scrubbing = Scrubbing(8)
        show(ScrubbedBubble(session: session, scrubbing: scrubbing))
        await settle()
        scrubbing.value = 6
        await settle()
        app.clock.advance(by: 2)
        let ready = await eventually { session.previewImage(ofPage: 6) != nil }
        XCTAssertTrue(ready, "the page the bubble shows")
        await settle()
        XCTAssertNil(session.previewImage(ofPage: 8), "made for a page that is gone")
    }

    func testThePageListStartsWithPreviews() async throws {
        let server = bookServer()
        let ratio = PreviewServer.pageSize.width / PreviewServer.pageSize.height
        // Three columns 10 pt apart between margins of 16 pt.
        let cell = CGSize(width: (390 - 32 - 20) / 3, height: (390 - 32 - 20) / 3 / ratio)
        let bubble = CGSize(width: 116 * ratio, height: 116)
        // Not one of those prepared for the page being read (0…4): only the
        // thumbnail itself asks for its preview.
        let page = 8
        /// Previews and the empty frame, in each of the two places.
        var frames: [(name: String, frame: CGRect)] = []

        func check(_ name: String, size: CGSize) async throws {
            let preview = TestPicture.color(page)
            let found = try await frame(of: preview)
            let colored = try XCTUnwrap(found, "\(name): no preview")
            XCTAssertEqual(colored.width, size.width, accuracy: 4, name)
            XCTAssertEqual(colored.height, size.height, accuracy: 4, name)
            let frame = pictureFrame(size, around: colored)
            XCTAssertTrue(try isFilled(frame, with: preview), "\(name): something is drawn over it")
            frames.append((name, frame))

            server.set("/thumb", .image(Self.own))
            var changed = false
            for _ in 0..<50 where !changed {
                try await Task.sleep(nanoseconds: 100_000_000)
                changed = try isFilled(frame, with: Self.ownColor)
            }
            XCTAssertTrue(changed, "\(name): the thumbnail did not replace the preview")
            server.set("/thumb", .held)
        }

        /// A reader on the pipeline `RemoteImageView` draws from.
        func reader(withPreviews: Bool) async throws -> (PreviewHarness, ReaderSession) {
            let app = launch(server, on: device.appendingPathComponent(UUID().uuidString),
                             pipeline: .shared)
            let (session, _) = try await app.openReader("Book", withPreviews: withPreviews)
            let known = await eventually { session.knownAspectRatio(ofPage: page) != nil }
            XCTAssertTrue(known, "no page sizes")
            XCTAssertFalse(session.prefetchPages.contains(page))
            session.overviewPresented = true
            return (app, session)
        }

        var (app, session) = try await reader(withPreviews: true)
        show(OverviewView(session: session))
        try await check("the page list", size: cell)
        app.end()
        (app, session) = try await reader(withPreviews: true)
        show(ReaderScrubberBubble(session: session, value: page))
        try await check("the bubble", size: bubble)
        app.end()

        (app, session) = try await reader(withPreviews: false)
        for (name, frame) in frames {
            if name == "the page list" {
                show(OverviewView(session: session))
            } else {
                show(ReaderScrubberBubble(session: session, value: page))
            }
            try await Task.sleep(nanoseconds: 700_000_000)
            let shown = try windowPixels()
            let (x, y) = (Int(frame.minX + frame.width / 4), Int(frame.minY + frame.height / 4))
            // `RemoteImageView`'s empty frame: white at 0.16.
            XCTAssertTrue(shown.isAt(x, y, [41, 41, 41]), "\(name): \(shown[x, y])")
        }
        app.end()
    }
}
