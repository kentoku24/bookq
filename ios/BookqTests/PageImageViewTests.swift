import BookqCore
import os
import UIKit
import XCTest
@testable import Bookq

/// PageImageView: what stays on screen when a load fails. A zoomed page
/// asks for a sharper decode (box × zoom); if that re-decode fails the
/// page already shown must stay up instead of turning into an empty ⚠
/// frame — only a page with nothing to show gets the failure overlay.
/// And what stands in while a page loads: the page list's thumbnail of
/// it, as a placeholder only.
@MainActor
final class PageImageViewTests: XCTestCase {
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PageImageViewTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Helpers

    private let pageURL = URL(string: "https://x.example/view/Series/vol1/p01.png")!
    /// 1× decode box: a 600×800 page decodes to 96×128 here, so a zoomed
    /// box (384 px at 2.5×) is never served from the 1× bitmap.
    private let oneX = ImageRequest.Target.fit(width: 128, height: 128)

    /// Opaque PNG of exactly `width`×`height` pixels.
    private static func makePNG(width: Int, height: Int) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let size = CGSize(width: width, height: height)
        return UIGraphicsImageRenderer(size: size, format: format).pngData { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
    }

    /// A pipeline with no network at all: the page's bytes come only from
    /// `offlineFile` (a downloaded page), while that file exists.
    private func offlinePipeline(file: URL?) -> ImagePipeline {
        let pipeline = ImagePipeline(diskRoot: root.appendingPathComponent("disk"),
                                     memoryLimitBytes: 64 * 1024 * 1024,
                                     aspectRatioFile: nil)
        pipeline.configure(ImagePipeline.Configuration(
            scope: "page-image.test|anon",
            fetch: { _, _ in throw URLError(.notConnectedToInternet) },
            offlineFile: { _ in file }))
        return pipeline
    }

    /// Polls `condition` on the main actor. The budget is generous because
    /// a loaded host can stall the test process for seconds (seen once in
    /// a full run); a passing wait returns as soon as the condition holds.
    private func waitUntil(timeout: TimeInterval = 20, _ condition: () -> Bool,
                           file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        } while Date() < deadline
        if condition() { return }
        XCTFail("condition not met within \(timeout)s", file: file, line: line)
    }

    private static func pixelSize(_ image: UIImage?) -> CGSize {
        guard let image else { return .zero }
        return CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
    }

    // MARK: - Tests

    func testFailedZoomRedecodeKeepsTheShownPage() async throws {
        let file = root.appendingPathComponent("p01.png")
        try Self.makePNG(width: 600, height: 800).write(to: file)
        let pipeline = offlinePipeline(file: file)
        let view = PageImageView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        view.setRequest(ImageRequest(url: pageURL, target: oneX), pipeline: pipeline,
                        priority: .high)
        await waitUntil { view.displayedImage != nil }
        let shown = try XCTUnwrap(view.displayedImage)
        XCTAssertEqual(Self.pixelSize(shown), CGSize(width: 96, height: 128))

        // The bytes go away (the download was removed, the network is
        // down), then the reader zooms in and asks for a sharper decode.
        try FileManager.default.removeItem(at: file)
        view.setResolutionFactor(2.5)
        await waitUntil { view.failed }

        XCTAssertTrue(view.displayedImage === shown, "the 1× page stays on screen")
        XCTAssertFalse(view.isShowingFailure, "no ⚠ over a page that is showing")
        XCTAssertEqual(view.backgroundColor, .clear, "no loading frame behind the page")

        // Back at 1× the shown decode is the right one again: no failure.
        view.setResolutionFactor(1)
        XCTAssertFalse(view.failed)
        XCTAssertTrue(view.displayedImage === shown)
        XCTAssertFalse(view.isShowingFailure)
    }

    func testZoomRedecodeReplacesThePageWhenItSucceeds() async throws {
        let file = root.appendingPathComponent("p01.png")
        try Self.makePNG(width: 600, height: 800).write(to: file)
        let pipeline = offlinePipeline(file: file)
        let view = PageImageView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        view.setRequest(ImageRequest(url: pageURL, target: oneX), pipeline: pipeline,
                        priority: .high)
        await waitUntil { view.displayedImage != nil }

        view.setResolutionFactor(2.5)
        await waitUntil { Self.pixelSize(view.displayedImage).height > 128 }
        // 384 px box at 2.5×.
        XCTAssertEqual(Self.pixelSize(view.displayedImage), CGSize(width: 288, height: 384))
        XCTAssertFalse(view.failed)
    }

    func testFailedLoadOfAnEmptyFrameShowsTheRetryOverlay() async {
        let pipeline = offlinePipeline(file: nil)
        let view = PageImageView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        view.setRequest(ImageRequest(url: pageURL, target: oneX), pipeline: pipeline,
                        priority: .high)
        await waitUntil { view.failed }
        XCTAssertNil(view.displayedImage)
        XCTAssertTrue(view.isShowingFailure)
    }

    /// A page that failed while it was off screen (the network dropped
    /// under the prefetch) is asked for again when it becomes the page
    /// being read — it kept its ⚠ although the network was back.
    func testAFailedPageLoadsAgainWhenItBecomesCurrent() async throws {
        let file = root.appendingPathComponent("p01.png")
        let view = PageImageView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        view.setRequest(ImageRequest(url: pageURL, target: oneX),
                        pipeline: offlinePipeline(file: file), priority: .normal)
        await waitUntil { view.failed }
        try Self.makePNG(width: 600, height: 800).write(to: file)
        view.setPriority(.high)
        await waitUntil(timeout: 5) { view.displayedImage != nil }
        XCTAssertFalse(view.isShowingFailure)
    }

    /// The page on screen when the network returns has no turn to wait for:
    /// it loads again by itself. One that is showing is left alone.
    func testAFailedPageLoadsAgainWhenTheNetworkReturns() async throws {
        let file = root.appendingPathComponent("p01.png")
        let view = PageImageView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        view.setRequest(ImageRequest(url: pageURL, target: oneX),
                        pipeline: offlinePipeline(file: file), priority: .high)
        await waitUntil { view.failed }
        try Self.makePNG(width: 600, height: 800).write(to: file)
        ImageRetry.shared.networkReturned()
        await waitUntil(timeout: 5) { view.displayedImage != nil }
        let shown = view.displayedImage
        XCTAssertFalse(view.isShowingFailure)
        ImageRetry.shared.networkReturned()
        XCTAssertTrue(view.displayedImage === shown)
    }

    /// The request went out before the network came back and fails only
    /// after: the signal has passed by then, so the page is asked for once
    /// more. Not without end: a page that fails makes the app look for the
    /// server, and that signal comes while the next request is under way.
    func testAPageOnItsWayWhenTheNetworkReturnsIsAskedForAgain() async throws {
        let server = Server()
        let gates = (0..<4).map { _ in AsyncGate() }
        let png = Self.makePNG(width: 600, height: 800)
        let pipeline = pipeline(server) { n in
            if n > gates.count { return png }
            await gates[n - 1].wait()
            throw URLError(.networkConnectionLost)
        }
        let view = PageImageView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        view.setRequest(ImageRequest(url: pageURL, target: oneX), pipeline: pipeline,
                        priority: .high)
        // Also the second time, when it is loaded for a signal that came
        // after the failure was shown.
        for first in [1, 3] {
            await waitUntil { server.pages.withLock { $0 } == first }
            ImageRetry.shared.networkReturned()
            gates[first - 1].resume()
            await waitUntil { server.pages.withLock { $0 } == first + 1 }
            XCTAssertFalse(view.isShowingFailure, "\(first)")
            ImageRetry.shared.networkReturned()
            gates[first].resume()
            await waitUntil { view.isShowingFailure || server.pages.withLock { $0 } > first + 1 }
            XCTAssertTrue(view.isShowingFailure, "\(first)")
            XCTAssertFalse(view.isLoading, "\(first)")
            XCTAssertEqual(server.pages.withLock { $0 }, first + 1)

            ImageRetry.shared.networkReturned()
        }
        await waitUntil { view.displayedImage != nil }
        XCTAssertFalse(view.isShowingFailure)
        XCTAssertEqual(server.pages.withLock { $0 }, 5)
    }

    /// A signal that came for one page does not count for the next one in
    /// the same view.
    func testTheNetworkCameBackForThePageThatWasOnItsWay() async throws {
        let server = Server()
        let first = AsyncGate(), second = AsyncGate()
        let pipeline = pipeline(server) { n in
            await (n == 1 ? first : second).wait()
            throw URLError(.networkConnectionLost)
        }
        let view = PageImageView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        view.setRequest(ImageRequest(url: pageURL, target: oneX), pipeline: pipeline,
                        priority: .high)
        await waitUntil { server.pages.withLock { $0 } == 1 }
        ImageRetry.shared.networkReturned()
        let next = URL(string: "https://x.example/view/Series/vol1/p02.png")!
        view.setRequest(ImageRequest(url: next, target: oneX), pipeline: pipeline,
                        priority: .high)
        await waitUntil { server.pages.withLock { $0 } == 2 }
        first.resume()
        second.resume()
        await waitUntil { view.isShowingFailure }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(server.pages.withLock { $0 }, 2)
    }

    /// A finger that magnifies a failed page, or lets go of it, does not ask
    /// for it. When something does, it comes in the detail wanted by then.
    func testAFailedPageIsNotAskedForWhenItIsMagnified() async throws {
        let file = root.appendingPathComponent("p01.png")
        let view = PageImageView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        view.setRequest(ImageRequest(url: pageURL, target: oneX),
                        pipeline: offlinePipeline(file: file), priority: .high)
        await waitUntil { view.failed }
        try Self.makePNG(width: 600, height: 800).write(to: file)
        for factor: CGFloat in [2.5, 1, 2.5] {
            view.setResolutionFactor(factor)
            XCTAssertFalse(view.isLoading, "\(factor)")
            XCTAssertTrue(view.isShowingFailure, "\(factor)")
        }
        ImageRetry.shared.networkReturned()
        await waitUntil(timeout: 5) { view.displayedImage != nil }
        // 384 px box at 2.5×.
        XCTAssertEqual(Self.pixelSize(view.displayedImage), CGSize(width: 288, height: 384))
    }

    /// A page whose bytes from the server do not decode: it is asked for
    /// once more by itself; loading it again (the reader's prefetch on the
    /// next landing) then fails on the cached copy without downloading it
    /// again, but 再読み込み asks the server once more.
    func testRetryAsksTheServerAgainForBytesThatDidNotDecode() async throws {
        let server = Server()
        let pipeline = pipeline(server: server, thumb: Self.makePNG(width: 4, height: 4),
                                page: try ImagePipelineTests.headerOnlyJPEG())
        let request = ImageRequest(url: pageURL, target: oneX)
        let view = PageImageView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        view.setRequest(request, pipeline: pipeline, priority: .high)
        await waitUntil { view.failed }
        XCTAssertTrue(view.isShowingFailure)
        await pipeline.drainBackgroundWorkForTesting()
        _ = try? await pipeline.image(request, priority: .low)
        XCTAssertEqual(server.pages.withLock { $0 }, 2, "a second load downloaded the page again")

        view.retry()
        await waitUntil { view.failed }
        XCTAssertEqual(server.pages.withLock { $0 }, 3, "再読み込み did not ask the server again")
        await pipeline.drainBackgroundWorkForTesting()
        _ = try? await pipeline.image(request, priority: .low)
        XCTAssertEqual(server.pages.withLock { $0 }, 3)
    }

    // MARK: - Pages that do not load

    /// Counts the requests for `pageURL` and answers the n-th (from 1) with
    /// `answer(n)`.
    private func pipeline(_ server: Server,
                          answer: @escaping @Sendable (Int) async throws -> Data) -> ImagePipeline {
        let pipeline = ImagePipeline(diskRoot: root.appendingPathComponent("disk"),
                                     memoryLimitBytes: 64 * 1024 * 1024,
                                     aspectRatioFile: nil)
        configure(pipeline, scope: "page-image.test|anon", server, answer: answer)
        return pipeline
    }

    private func configure(_ pipeline: ImagePipeline, scope: String, _ server: Server,
                           answer: @escaping @Sendable (Int) async throws -> Data) {
        pipeline.configure(ImagePipeline.Configuration(
            scope: scope,
            fetch: { _, _ in
                let n = server.pages.withLock { count -> Int in
                    count += 1
                    return count
                }
                return .data(try await answer(n), etag: nil)
            }))
    }

    /// The server or the account changes under a load, which begins anew
    /// each time — but not without end. A page given up like that says so: a
    /// spinner nobody will ever stop would leave the reader waiting.
    func testAPageCalledOffTimeAndAgainIsNotLeftLoading() async throws {
        let server = Server()
        let png = Self.makePNG(width: 600, height: 800)
        let parked = AsyncGate()
        defer { parked.resume() }
        let pipeline = pipeline(server) { n in
            if n <= 4 { await parked.wait() }
            return png
        }
        let view = PageImageView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        view.setRequest(ImageRequest(url: pageURL, target: oneX), pipeline: pipeline,
                        priority: .high)
        for n in 1...4 {
            await waitUntil { server.pages.withLock { $0 } == n }
            XCTAssertTrue(view.isLoading, "\(n)")
            configure(pipeline, scope: "page-image.test|\(n)", server) { n in
                if n <= 4 { await parked.wait() }
                return png
            }
        }
        await waitUntil { !view.isLoading }
        XCTAssertNil(view.displayedImage)
        XCTAssertFalse(view.hasSpinner, "it waits for a page that nobody loads")
        XCTAssertEqual(view.failure, .temporary)
        XCTAssertTrue(view.isShowingFailure)
        XCTAssertEqual(server.pages.withLock { $0 }, 4)

        view.retry()
        await waitUntil { view.showsOwnImage }
        XCTAssertFalse(view.isShowingFailure)
    }

    /// What the failure overlay says, top to bottom; nil while it is down.
    private func overlay(_ view: PageImageView) -> [String?]? {
        guard view.isShowingFailure else { return nil }
        return [view.failureNumber.text, view.failureMessage.text,
                view.retryButton.configuration?.title]
    }

    func testAnUnreadablePageSaysSoAfterTwoAsks() async {
        let server = Server()
        let gate = AsyncGate()
        let pipeline = pipeline(server) { n in
            if n == 2 { await gate.wait() }
            throw APIError.status(404)
        }
        let view = PageImageView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        view.pageNumber = 2
        view.setRequest(ImageRequest(url: pageURL, target: oneX), pipeline: pipeline,
                        priority: .high)
        // The first answer is in, the second is on its way.
        await waitUntil { server.pages.withLock { $0 } == 2 }
        XCTAssertNil(overlay(view), "said so after one answer")
        gate.resume()
        await waitUntil { view.failed }
        XCTAssertEqual(overlay(view), ["2", "このページは開けません", "再読み込み"])
        XCTAssertEqual(view.failure, .unreadable)
        XCTAssertEqual(server.pages.withLock { $0 }, 2)

        // Narrower than the words (half a spread): they wrap inside it.
        view.frame.size.width = 90
        view.layoutIfNeeded()
        let words = view.failureMessage.convert(view.failureMessage.bounds, to: view)
        XCTAssertTrue(view.bounds.contains(words), "\(words)")
    }

    /// Hardly any page fails, but every one that comes in is laid out.
    func testAPageCarriesNoWordsUntilItFails() async {
        let server = Server()
        let pipeline = pipeline(server) { _ in throw APIError.status(404) }
        let view = PageImageView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        view.frameColor = .white
        view.layoutIfNeeded()
        XCTAssertFalse(view.retryButton.isDescendant(of: view))

        view.setRequest(ImageRequest(url: pageURL, target: oneX), pipeline: pipeline,
                        priority: .high)
        await waitUntil { view.failed }
        view.layoutIfNeeded()
        XCTAssertTrue(view.retryButton.isDescendant(of: view))
        XCTAssertEqual(view.failureMessage.textColor, .black, "the colour from before the failure")
        let words = view.failureMessage.convert(view.failureMessage.bounds, to: view)
        XCTAssertEqual(words.midX, 150, accuracy: 1)
        XCTAssertGreaterThan(words.width, 0)
    }

    func testAPageFixedByTheSecondAskIsShown() async {
        let server = Server()
        let png = Self.makePNG(width: 60, height: 80)
        let pipeline = pipeline(server) { n in
            if n == 1 { throw APIError.status(404) }
            return png
        }
        let view = PageImageView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        var changes = 0
        view.onFailureChange = { changes += 1 }
        view.setRequest(ImageRequest(url: pageURL, target: oneX), pipeline: pipeline,
                        priority: .high)
        await waitUntil { view.showsOwnImage || view.failed }
        XCTAssertTrue(view.showsOwnImage)
        XCTAssertEqual(changes, 0, "the failure was shown on the way")
        XCTAssertEqual(server.pages.withLock { $0 }, 2)
    }

    /// Bytes that do not look like a picture are not kept on the device, so
    /// nothing but the count stops them from being downloaded again.
    func testAnUnreadablePageIsNotAskedForAgain() async {
        let answers: [(String, @Sendable (Int) async throws -> Data)] = [
            ("404", { _ in throw APIError.status(404) }),
            ("not an image", { _ in Data("not an image".utf8) }),
        ]
        for (name, answer) in answers {
            let server = Server()
            let pipeline = pipeline(server, answer: answer)
            let request = ImageRequest(url: pageURL, target: oneX)
            let view = PageImageView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
            view.setRequest(request, pipeline: pipeline, priority: .high)
            await waitUntil { view.failed }
            func expectNoMore(_ what: String) async {
                await pipeline.drainBackgroundWorkForTesting()
                XCTAssertEqual(server.pages.withLock { $0 }, 2, "\(name): \(what)")
            }
            await expectNoMore("the first two")

            _ = try? await pipeline.image(request, priority: .low)
            await expectNoMore("the prefetch")
            let other = PageImageView(frame: view.frame)
            other.setRequest(request, pipeline: pipeline, priority: .high)
            await waitUntil { other.failed }
            XCTAssertEqual(other.failure, .unreadable, name)
            await expectNoMore("turned back to")
            view.setRequest(ImageRequest(url: pageURL, target: .fit(width: 256, height: 128)),
                            pipeline: pipeline, priority: .high)
            await waitUntil { view.failed }
            await expectNoMore("rotated")
            view.setRequest(ImageRequest(url: pageURL, target: oneX, tone: .night),
                            pipeline: pipeline, priority: .high)
            await waitUntil { view.failed }
            await expectNoMore("another paper")
            view.setPriority(.normal)
            view.setPriority(.high)
            await settle()
            await expectNoMore("current again")
            ImageRetry.shared.networkReturned()
            await settle()
            await expectNoMore("the network is back")
            await settle(1)
            await expectNoMore("a second later")
            XCTAssertTrue(view.isShowingFailure, name)
        }
    }

    /// The automatic paper changes with the screen's brightness, also while
    /// a page is on its way.
    func testAnotherPaperMidLoadIsNotAnotherAsk() async {
        let server = Server()
        let gate = AsyncGate()
        let pipeline = pipeline(server) { n in
            if n == 1 { await gate.wait() }
            throw APIError.status(404)
        }
        let view = PageImageView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        view.setRequest(ImageRequest(url: pageURL, target: oneX), pipeline: pipeline,
                        priority: .high)
        await waitUntil { server.pages.withLock { $0 } == 1 }
        for tone in [Tone.cream, .night] {
            view.setRequest(ImageRequest(url: pageURL, target: oneX, tone: tone),
                            pipeline: pipeline, priority: .high)
            await settle(0.05)
            XCTAssertEqual(server.pages.withLock { $0 }, 1, "level \(tone.level)")
        }
        gate.resume()
        await waitUntil { view.failed }
        XCTAssertEqual(view.failure, .unreadable)
        XCTAssertEqual(server.pages.withLock { $0 }, 2)
    }

    /// The words stand on the reader's background, which white paper gives
    /// its own colour.
    func testTheFailureCanBeReadOnEveryPaper() throws {
        func luminance(_ colour: UIColor) -> CGFloat {
            var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
            XCTAssertTrue(colour.getRed(&red, green: &green, blue: &blue, alpha: &alpha))
            XCTAssertEqual(alpha, 1)
            func linear(_ c: CGFloat) -> CGFloat {
                c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
        }
        let view = PageImageView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        for background in ReaderBackground.allCases {
            for level in Tone.levels {
                let canvas = background.uiColor(on: Tone(level: level))
                view.frameColor = ReaderPagerController.frameColor(for: canvas)
                let ground = luminance(view.frameColor)
                for word in [view.failureNumber.textColor, view.failureMessage.textColor,
                             view.retryButton.configuration?.baseForegroundColor] {
                    let ink = luminance(try XCTUnwrap(word))
                    let contrast = (max(ink, ground) + 0.05) / (min(ink, ground) + 0.05)
                    XCTAssertGreaterThanOrEqual(contrast, 4.5, "\(background), level \(level)")
                }
            }
        }
    }

    func testATemporaryFailureNamesThePage() async {
        let answers: [(String, @Sendable (Int) async throws -> Data)] = [
            ("no answer", { _ in throw URLError(.notConnectedToInternet) }),
            ("503", { _ in throw APIError.status(503) }),
        ]
        for (name, answer) in answers {
            let server = Server()
            let pipeline = pipeline(server, answer: answer)
            let view = PageImageView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
            view.pageNumber = 2
            view.setRequest(ImageRequest(url: pageURL, target: oneX), pipeline: pipeline,
                            priority: .high)
            await waitUntil { view.failed }
            await settle()
            XCTAssertEqual(overlay(view), ["2", "このページは読み込めませんでした", "再読み込み"], name)
            XCTAssertEqual(view.failure, .temporary, name)
            XCTAssertEqual(server.pages.withLock { $0 }, 1, name)
        }
    }

    // MARK: - Placeholder thumbnails

    /// The page list's thumbnail of `pageURL` (`/thumb/…?w=400`).
    private let thumbURL = URL(string: "https://x.example/thumb/Series/vol1/p01.png?w=400")!
    /// The box the page list decoded it at: a 300×400 thumbnail → 120×160.
    private let thumbBox = ImageRequest.Target.fit(width: 160, height: 160)

    /// Counts requests per route; thumbnails answer with `thumb`, pages
    /// with `page` (or fail when `page` is nil).
    private final class Server: Sendable {
        let thumbs = OSAllocatedUnfairLock(initialState: 0)
        let pages = OSAllocatedUnfairLock(initialState: 0)
    }

    private func pipeline(server: Server, thumb: Data, page: Data?) -> ImagePipeline {
        let pipeline = ImagePipeline(diskRoot: root.appendingPathComponent("disk"),
                                     memoryLimitBytes: 64 * 1024 * 1024,
                                     aspectRatioFile: nil)
        pipeline.configure(ImagePipeline.Configuration(
            scope: "page-image.test|anon",
            fetch: { url, _ in
                if url.path.hasPrefix("/thumb/") {
                    server.thumbs.withLock { $0 += 1 }
                    return .data(thumb, etag: nil)
                }
                server.pages.withLock { $0 += 1 }
                guard let page else { throw APIError.status(404) }
                return .data(page, etag: nil)
            }))
        return pipeline
    }

    /// Main-actor box for what `onAspectRatio` reported.
    private final class Ratios {
        var values: [CGFloat] = []
    }

    /// A jump lands on a page whose thumbnail the page list just drew: the
    /// thumbnail is up in the same pass, before any fetch. It is a
    /// placeholder — no aspect ratio, not "shown" — until the page's own
    /// decode replaces it. No thumbnail is fetched for this.
    func testPageListThumbnailStandsInUntilThePageArrives() async throws {
        let server = Server()
        let pipeline = pipeline(server: server, thumb: Self.makePNG(width: 300, height: 400),
                                page: Self.makePNG(width: 600, height: 800))
        _ = try await pipeline.image(ImageRequest(url: thumbURL, target: thumbBox))
        let ratios = Ratios()
        let view = PageImageView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        view.onAspectRatio = { ratios.values.append($0) }
        view.setRequest(ImageRequest(url: pageURL, target: oneX), pipeline: pipeline,
                        priority: .high)

        XCTAssertTrue(view.showsPlaceholder, "no thumbnail on the jump")
        XCTAssertEqual(Self.pixelSize(view.displayedImage), CGSize(width: 120, height: 160))
        XCTAssertFalse(view.showsOwnImage)
        XCTAssertEqual(view.backgroundColor, .clear)
        XCTAssertTrue(ratios.values.isEmpty, "a thumbnail reported the page's shape")

        await waitUntil { view.showsOwnImage }
        XCTAssertFalse(view.showsPlaceholder)
        XCTAssertEqual(Self.pixelSize(view.displayedImage), CGSize(width: 96, height: 128))
        XCTAssertEqual(ratios.values, [0.75])
        XCTAssertEqual(server.thumbs.withLock { $0 }, 1, "the jump fetched a thumbnail")
        XCTAssertEqual(server.pages.withLock { $0 }, 1)
    }

    /// Zooming while the placeholder is up decides on the page's own
    /// request: the zoomed box is what loads, and only the page's decode
    /// reports a shape.
    func testZoomOverAPlaceholderLoadsThePageAtTheZoomedBox() async throws {
        let server = Server()
        let pipeline = pipeline(server: server, thumb: Self.makePNG(width: 300, height: 400),
                                page: Self.makePNG(width: 600, height: 800))
        _ = try await pipeline.image(ImageRequest(url: thumbURL, target: thumbBox))
        let ratios = Ratios()
        let view = PageImageView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        view.onAspectRatio = { ratios.values.append($0) }
        view.setRequest(ImageRequest(url: pageURL, target: oneX), pipeline: pipeline,
                        priority: .high)
        XCTAssertTrue(view.showsPlaceholder)
        view.setResolutionFactor(2.5)
        XCTAssertTrue(view.showsPlaceholder, "the zoom dropped the placeholder")

        await waitUntil { view.showsOwnImage }
        // 384 px box at 2.5×.
        XCTAssertEqual(Self.pixelSize(view.displayedImage), CGSize(width: 288, height: 384))
        XCTAssertEqual(ratios.values, [0.75])
    }

    /// A thumbnail is not the page: when the page fails, the frame
    /// empties and gets ⚠ + 再読み込み.
    func testFailedPageBehindAPlaceholderShowsTheRetryOverlay() async throws {
        let server = Server()
        let pipeline = pipeline(server: server, thumb: Self.makePNG(width: 300, height: 400),
                                page: nil)
        _ = try await pipeline.image(ImageRequest(url: thumbURL, target: thumbBox))
        let view = PageImageView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        view.setRequest(ImageRequest(url: pageURL, target: oneX), pipeline: pipeline,
                        priority: .high)
        XCTAssertTrue(view.showsPlaceholder)
        await waitUntil { view.failed }
        XCTAssertNil(view.displayedImage)
        XCTAssertFalse(view.showsPlaceholder)
        XCTAssertTrue(view.isShowingFailure)
    }

    /// A smaller decode of the page's own bytes beats a thumbnail: it is
    /// the page, so it is not a placeholder.
    func testOwnSmallerDecodeBeatsAThumbnail() async throws {
        let server = Server()
        let pipeline = pipeline(server: server, thumb: Self.makePNG(width: 300, height: 400),
                                page: Self.makePNG(width: 600, height: 800))
        _ = try await pipeline.image(ImageRequest(url: thumbURL, target: thumbBox))
        _ = try await pipeline.image(ImageRequest(url: pageURL,
                                                  target: .fit(width: 64, height: 64)))
        let view = PageImageView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        view.setRequest(ImageRequest(url: pageURL, target: oneX), pipeline: pipeline,
                        priority: .high)
        XCTAssertFalse(view.showsPlaceholder)
        XCTAssertEqual(Self.pixelSize(view.displayedImage), CGSize(width: 48, height: 64))
    }

    /// Only the same page's thumbnail stands in — not a neighbour's, and
    /// not the other Unicode spelling of its name (another file on the
    /// server).
    func testOnlyTheSamePagesThumbnailStandsIn() async throws {
        let server = Server()
        let pipeline = pipeline(server: server, thumb: Self.makePNG(width: 300, height: 400),
                                page: Self.makePNG(width: 600, height: 800))
        let neighbour = try XCTUnwrap(URL(string: "https://x.example/thumb/Series/vol1/p02.png?w=400"))
        let nfd = "\u{30AB}\u{3099}.png"   // カ + combining dakuten
        let nfc = "\u{30AC}.png"           // ガ
        let nfdThumb = try XCTUnwrap(URL(string: "https://x.example/thumb/Series/"
                                         + ImageURL.encodePath(nfd) + "?w=400"))
        let nfcPage = try XCTUnwrap(URL(string: "https://x.example/view/Series/"
                                        + ImageURL.encodePath(nfc)))
        _ = try await pipeline.image(ImageRequest(url: neighbour, target: thumbBox))
        _ = try await pipeline.image(ImageRequest(url: nfdThumb, target: thumbBox))

        for url in [pageURL, nfcPage] {
            let view = PageImageView(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
            view.setRequest(ImageRequest(url: url, target: oneX), pipeline: pipeline,
                            priority: .high)
            XCTAssertNil(view.displayedImage, "\(url): another page's thumbnail stood in")
            XCTAssertFalse(view.showsPlaceholder)
            view.prepareForReuse()
        }
    }
}
