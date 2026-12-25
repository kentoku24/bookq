import BookqCore
import os
import UIKit
import XCTest
@testable import Bookq

/// A jump from the page list lands on the page the reader picked — at
/// once, coarse, from the thumbnail the page list had just drawn — while
/// the page's own bytes are still on their way. The whole engine is used:
/// the session builds the page and thumbnail URLs, the pager lays the
/// spread out, and the page view finds the thumbnail as the same page.
@MainActor
final class ReaderJumpPlaceholderTests: XCTestCase {
    nonisolated private static let scope = "reader-jump.test|anon"
    nonisolated private static let untilCancelled: UInt64 = 60_000_000_000

    private var suiteName = ""
    private var defaults: UserDefaults!
    private var prefs: ReaderPreferences!
    private var progress: ReadingProgressStore!
    private var offline: OfflineStore!
    private var pipeline: ImagePipeline!
    private var root: URL!
    private var opened: [(ReaderSession, ReaderPagerController)] = []

    /// Requests per route the pipeline sent.
    private final class Server: Sendable {
        let thumbs = OSAllocatedUnfairLock(initialState: 0)
        let pages = OSAllocatedUnfairLock(initialState: 0)
    }

    private let server = Server()

    override func setUp() async throws {
        StubURLProtocol.reset()
        suiteName = "ReaderJumpPlaceholderTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        prefs = ReaderPreferences(defaults: defaults)
        UserDefaults.standard.removeObject(forKey: ReadingProgressStore.storageKey(scope: Self.scope))
        progress = ReadingProgressStore(scopeProvider: { Self.scope })
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReaderJumpPlaceholderTests-\(UUID().uuidString)",
                                    isDirectory: true)
        offline = OfflineStore(apiProvider: { nil }, root: root.appendingPathComponent("offline"))
        pipeline = ImagePipeline(diskRoot: root.appendingPathComponent("images"),
                                 memoryLimitBytes: 64 * 1024 * 1024, aspectRatioFile: nil)
        // Thumbnails answer at once; page bytes never arrive (a slow link),
        // so whatever a page shows came from memory.
        let thumb = Self.makePNG(width: 300, height: 400)
        let server = self.server
        pipeline.configure(ImagePipeline.Configuration(
            scope: Self.scope,
            fetch: { url, _ in
                if url.path.hasPrefix("/thumb/") {
                    server.thumbs.withLock { $0 += 1 }
                    return .data(thumb, etag: nil)
                }
                server.pages.withLock { $0 += 1 }
                try await Task.sleep(nanoseconds: Self.untilCancelled)
                throw CancellationError()
            }))
    }

    override func tearDown() async throws {
        for (session, controller) in opened {
            controller.teardown()
            session.close()
        }
        opened = []
        pipeline.reset()
        defaults.removePersistentDomain(forName: suiteName)
        UserDefaults.standard.removeObject(forKey: ReadingProgressStore.storageKey(scope: Self.scope))
        try? FileManager.default.removeItem(at: root)
        StubURLProtocol.reset()
    }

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

    /// A 9-page single-chapter book laid out in portrait, on page 1.
    private func openReader() async throws -> (ReaderSession, ReaderPagerController) {
        let size = CGSize(width: 390, height: 844)
        let tree = [TreeNode(name: "Book", type: "folder", children: (0..<9).map {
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
        controller.loadViewIfNeeded()
        await session.load(viewport: size)
        XCTAssertEqual(session.loadState, .ready)
        controller.view.frame = CGRect(origin: .zero, size: size)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        return (session, controller)
    }

    /// The page view showing global page `idx`, if laid out.
    private func pageView(showing idx: Int, session: ReaderSession,
                          in controller: ReaderPagerController) -> PageImageView? {
        guard let url = session.pageURL(idx) else { return nil }
        return controller.pagerScrollView.subviews
            .compactMap { $0 as? SpreadView }
            .flatMap { $0.subviews.compactMap { $0 as? PageImageView } }
            .first { $0.request?.url == url }
    }

    func testOverviewJumpShowsThePagesThumbnailAtOnce() async throws {
        prefs.paper = .white
        let (session, controller) = try await openReader()
        // The page list drew page 8's cell (`OverviewView`: /thumb?w=400).
        let thumbURL = try XCTUnwrap(session.thumbnailURL(ofPage: 7, width: 400))
        _ = try await pipeline.image(ImageRequest(url: thumbURL,
                                                  target: .fit(width: 384, height: 384)))
        XCTAssertEqual(server.thumbs.withLock { $0 }, 1)

        session.goTo(page: 7, animated: false)
        controller.view.layoutIfNeeded()

        let landed = try XCTUnwrap(pageView(showing: 7, session: session, in: controller),
                                   "the jump did not lay page 8 out")
        XCTAssertTrue(landed.showsPlaceholder, "the jump landed on an empty frame")
        XCTAssertEqual(landed.displayedImage.map { $0.size.width * $0.scale }, 288)
        XCTAssertFalse(controller.perfSpreadLoaded(session.currentSpread),
                       "a thumbnail counted as the page being shown")
        XCTAssertEqual(server.thumbs.withLock { $0 }, 1, "the jump fetched a thumbnail")

        // A page whose thumbnail nobody drew lands on the quiet frame.
        session.goTo(page: 4, animated: false)
        controller.view.layoutIfNeeded()
        let plain = try XCTUnwrap(pageView(showing: 4, session: session, in: controller))
        XCTAssertNil(plain.displayedImage)
        XCTAssertFalse(plain.showsPlaceholder)
    }
}
