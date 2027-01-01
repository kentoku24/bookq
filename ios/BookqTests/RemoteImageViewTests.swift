import os
import SwiftUI
import XCTest
@testable import Bookq

/// `RemoteImageView`: what it shows, and tells, when a load does not end
/// with a picture. It draws from the app's own pipeline.
@MainActor
final class RemoteImageViewTests: XCTestCase {
    private let url = URL(string: "https://remote-image.test/view/Series/vol1/p01.png")!
    private var window: UIWindow?
    private var spoken: SpokenControls?

    override func tearDown() async throws {
        spoken?.end()
        window?.isHidden = true
        window = nil
        await ImagePipeline.shared.clearDiskCache()
        ImagePipeline.shared.reset()
    }

    /// The server or the account changes under a load, which begins anew
    /// each time — but not without end. A picture given up like that says
    /// so: the quiet frame of a load nobody runs would leave the reader
    /// waiting, with nothing to press.
    func testAPictureCalledOffTimeAndAgainIsNotLeftLoading() async throws {
        let spoken = try SpokenControls()
        self.spoken = spoken
        let asks = OSAllocatedUnfairLock(initialState: 0)
        let picture = UIGraphicsImageRenderer(size: CGSize(width: 60, height: 80)).pngData {
            UIColor.systemTeal.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: 60, height: 80))
        }
        let run = UUID().uuidString
        func signIn(_ account: Int) {
            ImagePipeline.shared.configure(.init(scope: "\(run)|\(account)", fetch: { _, _ in
                let ask = asks.withLock { $0 += 1; return $0 }
                // Silent until the load is called off.
                if ask <= 3 { try await Task.sleep(nanoseconds: 600_000_000_000) }
                return .data(picture, etag: nil)
            }))
        }
        var loaded = 0
        var failures: [ImagePipelineError?] = []
        signIn(0)
        let window = try show(RemoteImageView(
            url: url, contentMode: .fit, retryable: true,
            onImageLoaded: { _ in loaded += 1 },
            onLoadFailed: { failures.append($0 as? ImagePipelineError) }))
        func retryButton() -> SpokenElement? {
            spoken.controls(in: window).first { $0.label == "再読み込み" }
        }

        for ask in 1...3 {
            let isAsked = await eventually(within: 20) { asks.withLock { $0 } == ask }
            XCTAssertTrue(isAsked, "ask \(ask)")
            XCTAssertEqual(failures, [], "given up after \(ask - 1)")
            XCTAssertNil(retryButton(), "ask \(ask)")
            signIn(ask)
        }
        let isOver = await eventually(within: 20) { !failures.isEmpty && retryButton() != nil }
        XCTAssertTrue(isOver, "it waits for a picture that nobody loads")
        XCTAssertEqual(failures, [.cancelled])
        XCTAssertEqual(asks.withLock { $0 }, 3)
        XCTAssertEqual(loaded, 0)

        spoken.use(try XCTUnwrap(retryButton()))
        let isShown = await eventually(within: 20) { loaded == 1 && retryButton() == nil }
        XCTAssertTrue(isShown, "asked \(asks.withLock { $0 }) times")
        XCTAssertEqual(failures.count, 1)
    }

    // MARK: - Helpers

    private func show(_ view: RemoteImageView) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: view.frame(width: 300, height: 400))
        window.makeKeyAndVisible()
        self.window = window
        return window
    }
}
