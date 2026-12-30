import BookqCore
import SwiftUI
import UIKit
import XCTest
@testable import Bookq

/// The card that says why there are no pages, together with the panel, on
/// screens of any size: the frames are those on screen.
@MainActor
final class ReaderMessageCardTests: XCTestCase {
    private struct Screen: CustomStringConvertible {
        var size: CGSize
        var insets: UIEdgeInsets

        init(_ width: CGFloat, _ height: CGFloat, top: CGFloat = 0, bottom: CGFloat = 0, sides: CGFloat = 0) {
            size = CGSize(width: width, height: height)
            insets = UIEdgeInsets(top: top, left: sides, bottom: bottom, right: sides)
        }

        var safeArea: CGRect { CGRect(origin: .zero, size: size).inset(by: insets) }
        var description: String { "\(Int(size.width))x\(Int(size.height))" }
    }

    private static let phonesOnTheirSide = [
        Screen(874, 402, bottom: 20, sides: 62), Screen(812, 375, bottom: 21, sides: 50),
        Screen(667, 375),
    ]
    private static let roomy = [
        Screen(320, 568, top: 20), Screen(390, 844, top: 47, bottom: 34),
        Screen(1024, 1366, top: 24, bottom: 20), Screen(1366, 1024, top: 24, bottom: 20),
    ]

    private var spoken: SpokenControls!
    private var windows: [UIWindow] = []
    private var sessions: [ReaderSession] = []

    override func setUp() async throws {
        StubURLProtocol.reset()
        spoken = try SpokenControls()
    }

    override func tearDown() async throws {
        for session in sessions { session.close() }
        sessions = []
        for window in windows { window.isHidden = true }
        windows = []
        spoken.end()
        StubURLProtocol.reset()
    }

    // MARK: - Fixtures

    @MainActor
    private struct Shown {
        var session: ReaderSession
        var window: UIWindow
        /// Watches the reader until that is closed.
        var vigil: Vigil

        /// Of the element or container, in the window.
        func frame(_ identifier: String, line: UInt = #line) throws -> CGRect {
            let found = try XCTUnwrap(SpokenElement.named(identifier, in: window),
                                      "there is no \(identifier)", line: line)
            return window.convert(found.object.accessibilityFrame, from: nil)
        }
    }

    /// Opens a book that the server does not have, or one without pages.
    /// With `failure` there is no answer at all.
    private func open(isEmpty: Bool, on screen: Screen, textSize: DynamicTypeSize = .large,
                      failure: URLError.Code? = nil) async throws -> Shown {
        StubURLProtocol.failWith = failure
        StubURLProtocol.handler = { request in
            guard isEmpty, request.url?.path == "/api/v1/images" else {
                return StubURLProtocol.Response(status: 404, body: Data())
            }
            return StubURLProtocol.json(["folder": "Book", "images": [String]()])
        }
        let suite = "ReaderMessageCardTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let vigil = Vigil(idleTimer: IdleTimer(isDisabled: { false }, disable: { _ in }))
        let session = ReaderSession(
            path: "Book",
            deps: .init(api: StubURLProtocol.api(), tree: [TreeNode(name: "Book", type: "folder", children: [])],
                        progress: ReadingProgressStore(scopeProvider: { suite }),
                        offline: OfflineStore(apiProvider: { nil }, root: FileManager.default.temporaryDirectory
                            .appendingPathComponent(suite)),
                        originalImages: false, external: nil, vigil: vigil),
            prefs: ReaderPreferences(defaults: defaults))
        sessions.append(session)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: screen.size)
        let host = UIHostingController(rootView: ReaderSessionView(session: session)
            .environmentObject(ExternalDisplayStore())
            .dynamicTypeSize(textSize))
        window.rootViewController = host
        window.isHidden = false
        windows.append(window)
        window.layoutIfNeeded()
        // Those of this device make way for those of `screen`.
        let own = host.view.safeAreaInsets
        host.additionalSafeAreaInsets = UIEdgeInsets(
            top: screen.insets.top - own.top, left: screen.insets.left - own.left,
            bottom: screen.insets.bottom - own.bottom, right: screen.insets.right - own.right)
        window.layoutIfNeeded()
        XCTAssertEqual(host.view.safeAreaInsets, screen.insets, "\(screen)")
        let isUp = await eventually {
            session.loadState != .loading && SpokenElement.named("readerPanel", in: window) != nil
                && SpokenElement.named(isEmpty ? "readerEmpty" : "readerError", in: window) != nil
        }
        XCTAssertTrue(isUp, "\(screen): \(session.loadState)")
        await settle(0.4)
        return Shown(session: session, window: window, vigil: vigil)
    }

    private func names(isEmpty: Bool) -> (card: String, close: String) {
        isEmpty ? ("readerEmpty", "readerEmptyCloseBtn") : ("readerError", "readerErrorCloseBtn")
    }

    // MARK: - Tests

    /// On a phone on its side the panel leaves too little below the middle of
    /// the screen: the card moves up, and 明るさ opens in the place that is
    /// kept free for it.
    func testTheCardStaysClearOfThePanelOnAPhoneOnItsSide() async throws {
        for screen in Self.phonesOnTheirSide {
            for (isEmpty, textSize) in [(false, DynamicTypeSize.large), (false, .xxxLarge), (true, .large)] {
                let what = "\(screen), \(textSize), \(isEmpty ? "empty" : "failed")"
                let shown = try await open(isEmpty: isEmpty, on: screen, textSize: textSize)
                let card = names(isEmpty: isEmpty).card
                let panel = try shown.frame("readerPanel")
                for isLightOpen in [false, true] {
                    let what = isLightOpen ? "\(what), 明るさ" : what
                    if isLightOpen {
                        shown.session.toggleDrawer(.light)
                        let isOpen = await eventually { SpokenElement.named("readerPaper", in: shown.window) != nil }
                        XCTAssertTrue(isOpen, what)
                        await settle(0.4)
                        XCTAssertFalse(try shown.frame("readerPaper").intersects(try shown.frame(card)), what)
                    }
                    XCTAssertEqual(try shown.frame("readerPanel"), panel, what)
                    let frame = try shown.frame(card)
                    XCTAssertLessThanOrEqual(frame.maxY, panel.minY, what)
                    XCTAssertGreaterThanOrEqual(frame.minY, screen.safeArea.minY, what)
                    XCTAssertEqual(frame.midY, (screen.safeArea.minY + panel.minY) / 2, accuracy: 1, what)
                    XCTAssertEqual(frame.midX, screen.safeArea.midX, accuracy: 1, what)
                }
                shown.window.isHidden = true
            }
        }
    }

    /// Where there is room for both, and wherever the panel is hidden, the
    /// card is in the middle.
    func testTheCardIsInTheMiddleWhereThereIsRoom() async throws {
        func expectMiddle(_ shown: Shown, on screen: Screen, _ what: String) throws {
            let frame = try shown.frame("readerError")
            XCTAssertEqual(frame.midY, screen.safeArea.midY, accuracy: 1, what)
            XCTAssertEqual(frame.midX, screen.safeArea.midX, accuracy: 1, what)
        }
        for screen in Self.roomy {
            let shown = try await open(isEmpty: false, on: screen)
            try expectMiddle(shown, on: screen, "\(screen)")
            shown.window.isHidden = true
        }
        let low = Self.phonesOnTheirSide[1]
        let shown = try await open(isEmpty: false, on: low)
        shown.session.toggleChrome()
        let isGone = await eventually { SpokenElement.named("readerPanel", in: shown.window) == nil }
        XCTAssertTrue(isGone)
        await settle(0.4)
        try expectMiddle(shown, on: low, "without the panel")
    }

    /// The largest text does not fit above the panel. The card then lies over
    /// it, all of it on screen, and its words scroll above the button that
    /// closes.
    func testTheLargestTextCanBeReadAndClosed() async throws {
        for screen in Self.phonesOnTheirSide + Self.roomy.prefix(1) {
            let what = "\(screen)"
            // Its reason is longer than the four lines that smaller text gets.
            let shown = try await open(isEmpty: false, on: screen, textSize: .accessibility5,
                                       failure: .secureConnectionFailed)
            let card = try shown.frame("readerError"), close = try shown.frame("readerErrorCloseBtn")
            XCTAssertTrue(screen.safeArea.insetBy(dx: 0, dy: -0.5).contains(card), "\(what): \(card)")
            XCTAssertTrue(card.contains(close), "\(what): \(close)")
            XCTAssertGreaterThanOrEqual(close.height, 44, what)

            // All of the words are there, as high as they are in that size.
            guard case .failed(let message) = shown.session.loadState else {
                return XCTFail("\(what): \(shown.session.loadState)")
            }
            let words = try XCTUnwrap(scrollView(in: shown.window, of: card), "\(what): nothing scrolls")
            let title = size(of: Text("読み込めませんでした").font(.headline), width: words.bounds.width)
            let reason = size(of: Text(message).font(.footnote), width: words.bounds.width)
            XCTAssertGreaterThanOrEqual(words.contentSize.height, title.height + reason.height, what)
            XCTAssertGreaterThan(words.contentSize.height, words.bounds.height, what)
            // And a good part of them at a time.
            XCTAssertGreaterThan(words.bounds.height, 150, what)

            let button = try XCTUnwrap(SpokenElement.named("readerErrorCloseBtn", in: shown.window))
            XCTAssertNotNil(shown.vigil.reader, what)
            spoken.use(button)
            let isClosed = await eventually { shown.vigil.reader == nil }
            XCTAssertTrue(isClosed, what)
            shown.window.isHidden = true
        }
    }

    /// Whatever the size, the buttons say what they do: each is as wide as
    /// its name, and one line of it high.
    func testTheButtonsKeepTheirNames() async throws {
        for screen in [Self.roomy[0], Self.roomy[1], Self.phonesOnTheirSide[1]] {
            for textSize in [DynamicTypeSize.large, .xxxLarge, .accessibility1, .accessibility3, .accessibility5] {
                let shown = try await open(isEmpty: false, on: screen, textSize: textSize)
                let card = try shown.frame("readerError")
                let close = try shown.frame("readerErrorCloseBtn"), retry = try shown.frame("readerRetryBtn")
                let names = [
                    (close, size(of: Text("閉じる").font(.body.weight(.semibold)), textSize)),
                    (retry, size(of: Label("再試行", systemImage: "arrow.clockwise")
                        .font(.body.weight(.semibold)), textSize)),
                ]
                for (button, name) in names {
                    let what = "\(screen), \(textSize): \(button) for \(name)"
                    XCTAssertGreaterThanOrEqual(button.width, name.width, what)
                    XCTAssertGreaterThanOrEqual(button.height, 44, what)
                    XCTAssertLessThan(button.height, max(44, name.height) + 20, what)
                    XCTAssertTrue(card.contains(button), what)
                }
                XCTAssertFalse(close.intersects(retry), "\(screen), \(textSize)")
                shown.window.isHidden = true
            }
        }
    }

    /// What `view` takes in `textSize` when nothing limits it but `width`.
    private func size(of view: some View, _ textSize: DynamicTypeSize = .accessibility5,
                      width: CGFloat = .greatestFiniteMagnitude) -> CGSize {
        UIHostingController(rootView: view.multilineTextAlignment(.center).dynamicTypeSize(textSize))
            .sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
    }

    /// The one around the words of the card, which is narrower than that.
    private func scrollView(in view: UIView, of card: CGRect) -> UIScrollView? {
        if let found = view as? UIScrollView, found.contentSize.height > found.bounds.height,
           found.bounds.width < card.width { return found }
        return view.subviews.lazy.compactMap { self.scrollView(in: $0, of: card) }.first
    }
}
