import UIKit
import XCTest
@testable import Bookq

/// PageImageView: what stays on screen when a load fails. A zoomed page
/// asks for a sharper decode (box × zoom); if that re-decode fails the
/// page already shown must stay up instead of turning into an empty ⚠
/// frame — only a page with nothing to show gets the failure overlay.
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
}
