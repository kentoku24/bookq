import BookqCore
import os
import SwiftUI
import XCTest
@testable import Bookq

/// The covers on the shelf after a pull: a work whose files were replaced
/// keeps its URL, so nothing but asking the server tells.
@MainActor
final class CoverRecheckTests: XCTestCase {
    private var window: UIWindow?

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        await ImagePipeline.shared.clearDiskCache()
        ImagePipeline.shared.reset()
    }

    private static func plain(_ color: UIColor, width: CGFloat = 80) -> Data {
        let size = CGSize(width: width, height: width * 1.5)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }

    private enum Colour { case red, blue, other }

    /// What is in the middle of the window.
    private func middle() throws -> Colour {
        let view = try XCTUnwrap(window?.rootViewController?.view)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        let spot = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        let picture = UIGraphicsImageRenderer(bounds: spot, format: format).image { _ in
            _ = view.drawHierarchy(in: view.bounds, afterScreenUpdates: true)
        }
        var rgba = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(
            data: &rgba, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(try XCTUnwrap(picture.cgImage), in: CGRect(x: 0, y: 0, width: 1, height: 1))
        if rgba[0] > 150, rgba[2] < 100 { return .red }
        return rgba[2] > 150 && rgba[0] < 100 ? .blue : .other
    }

    private func show(_ url: URL) throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(
            rootView: RemoteImageView(url: url).frame(width: 200, height: 300))
        window.makeKeyAndVisible()
        self.window = window
    }

    /// The answers that are written down now are older than the next question.
    private func ask() async {
        await ImagePipeline.shared.drainBackgroundWorkForTesting()
        await ImagePipeline.shared.askAgain()
        ImageRetry.shared.askAgain()
    }

    func testTheCoverOnTheShelfIsReplacedInPlace() async throws {
        let url = try XCTUnwrap(URL(string: "https://covers.test/thumb/S/1.png?w=400"))
        // The new one takes a while to decode: long enough to see a gap.
        let red = Self.plain(.red), blue = Self.plain(.blue, width: 3000)
        let server = OSAllocatedUnfairLock(initialState: (isNew: false, asked: [String?]()))
        ImagePipeline.shared.configure(.init(scope: "covers-\(UUID().uuidString)", fetch: { _, etag in
            server.withLock {
                $0.asked.append(etag)
                let current = $0.isNew ? "\"new\"" : "\"old\""
                return etag == current ? .notModified : .data($0.isNew ? blue : red, etag: current)
            }
        }))
        try show(url)
        let isUp = await eventually(within: 20) { (try? middle()) == .red }
        XCTAssertTrue(isUp)

        // Nothing changed: it is asked about and stays.
        await ask()
        let isAsked = await eventually(within: 20) { server.withLock { $0.asked } == [nil, "\"old\""] }
        XCTAssertTrue(isAsked, "\(server.withLock { $0.asked })")
        XCTAssertEqual(try middle(), .red)

        server.withLock { $0.isNew = true }
        await ask()
        var seen: [Colour] = []
        let isNew = await eventually(within: 20) {
            if let colour = try? middle(), seen.last != colour { seen.append(colour) }
            return seen.last == .blue
        }
        XCTAssertTrue(isNew, "the old cover stayed")
        XCTAssertEqual(seen.filter { $0 == .other }, [], "the cover went before the new one was here")
    }

    /// A shelf that was not on screen when its cover was replaced.
    func testACoverThatComesBackIsTheNewOne() async throws {
        let url = try XCTUnwrap(URL(string: "https://covers.test/thumb/S/2.png?w=400"))
        let red = Self.plain(.red), blue = Self.plain(.blue)
        let isNew = OSAllocatedUnfairLock(initialState: false)
        ImagePipeline.shared.configure(.init(scope: "covers-\(UUID().uuidString)", fetch: { _, _ in
            isNew.withLock { $0 } ? .data(blue, etag: "\"new\"") : .data(red, etag: "\"old\"")
        }))
        try show(url)
        let isUp = await eventually(within: 20) { (try? middle()) == .red }
        XCTAssertTrue(isUp)
        let window = try XCTUnwrap(window)
        let shelf = try XCTUnwrap(window.rootViewController)
        window.rootViewController = UIViewController()
        await settle()

        isNew.withLock { $0 = true }
        await ImagePipeline.shared.drainBackgroundWorkForTesting()
        await ImagePipeline.shared.askAgain()
        await ImagePipeline.shared.recheck(url)
        await ImagePipeline.shared.drainBackgroundWorkForTesting()
        window.rootViewController = shelf
        let isBack = await eventually(within: 20) { (try? middle()) == .blue }
        XCTAssertTrue(isBack, "the old cover came back")
    }
}
