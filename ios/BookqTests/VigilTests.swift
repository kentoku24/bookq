import BookqCore
import SwiftUI
import UIKit
import XCTest
@testable import Bookq

/// The vigil over a reader who may have fallen asleep, and the shade that
/// darkens the app. Time only passes when a test says so.
@MainActor
final class VigilTests: XCTestCase {
    nonisolated private static let scope = "vigil.test|anon"

    /// The device's idle switch and what was asked of the shade.
    @MainActor private final class Device {
        var idleTimerDisabled = false
        var shades: [(darkness: Double, seconds: TimeInterval)] = []
        private(set) lazy var idleTimer = IdleTimer(
            isDisabled: { [unowned self] in idleTimerDisabled },
            disable: { [unowned self] in idleTimerDisabled = $0 })
    }

    private var suiteName = ""
    private var defaults: UserDefaults!
    private var prefs: ReaderPreferences!
    private var progress: ReadingProgressStore!
    private var root: URL!
    private var clock: ManualClock!
    private var device: Device!
    private var sessions: [ReaderSession] = []
    private var windows: [UIWindow] = []

    override func setUp() async throws {
        StubURLProtocol.reset()
        suiteName = "VigilTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        prefs = ReaderPreferences(defaults: defaults)
        UserDefaults.standard.removeObject(forKey: ReadingProgressStore.storageKey(scope: Self.scope))
        progress = ReadingProgressStore(scopeProvider: { Self.scope })
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent(suiteName, isDirectory: true)
        clock = ManualClock()
        device = Device()
    }

    override func tearDown() async throws {
        for session in sessions { session.close() }
        sessions = []
        for window in windows {
            window.isHidden = true
            window.rootViewController = nil
        }
        windows = []
        defaults.removePersistentDomain(forName: suiteName)
        UserDefaults.standard.removeObject(forKey: ReadingProgressStore.storageKey(scope: Self.scope))
        try? FileManager.default.removeItem(at: root)
        StubURLProtocol.reset()
    }

    // MARK: - Helpers

    /// The vigil of one window; all of them share the device.
    private func makeVigil() -> Vigil {
        let clock = clock!, device = device!
        return Vigil(prefs: prefs,
                     patience: 300,
                     sleep: { try await clock.sleep($0) },
                     idleTimer: device.idleTimer,
                     darken: { device.shades.append(($0, $1)) })
    }

    /// A 9-page book on page 1.
    private func openBook(_ vigil: Vigil, fromStart: Bool = true) async -> ReaderSession {
        let tree = [TreeNode(name: "Book", type: "folder", children: (0..<9).map {
            TreeNode(name: String(format: "p%02d.jpg", $0), type: "image")
        })]
        let session = ReaderSession(
            path: "Book",
            deps: .init(api: StubURLProtocol.api(), tree: tree, progress: progress,
                        offline: OfflineStore(apiProvider: { nil },
                                              root: root.appendingPathComponent("offline")),
                        originalImages: false, external: nil,
                        pipeline: ImagePipeline(diskRoot: root.appendingPathComponent("images"),
                                                memoryLimitBytes: 8 * 1024 * 1024,
                                                aspectRatioFile: nil),
                        brightness: { 1 }, vigil: vigil),
            prefs: prefs, startFromBeginning: fromStart)
        sessions.append(session)
        await session.load(viewport: CGSize(width: 390, height: 844))
        session.activate()
        return session
    }

    /// Lets `seconds` pass once `waits` vigils are waiting: each has one wait
    /// at a time, and none while asleep or without a reader.
    private func pass(_ seconds: TimeInterval, waits: Int = 1, file: StaticString = #filePath,
                      line: UInt = #line) async {
        let waiting = await eventually { self.clock.sleeping == waits }
        XCTAssertTrue(waiting, "\(clock.sleeping) waits, not \(waits)", file: file, line: line)
        clock.advance(by: seconds)
        await settle(0.05)
    }

    /// The same, and the vigil falls asleep over it.
    private func pass(_ seconds: TimeInterval, waits: Int = 1, until vigil: Vigil,
                      _ message: String = "still awake", file: StaticString = #filePath,
                      line: UInt = #line) async {
        XCTAssertFalse(vigil.isAsleep, message, file: file, line: line)
        await pass(seconds, waits: waits, file: file, line: line)
        let slept = await eventually { vigil.isAsleep }
        XCTAssertTrue(slept, message, file: file, line: line)
    }

    private func shades(in scene: UIWindowScene) -> [ShadeWindow] {
        scene.windows.compactMap { $0 as? ShadeWindow }
    }

    private func appScene() throws -> UIWindowScene {
        try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    }

    // MARK: - Falling asleep

    func testSleepsAfterThreeHundredSeconds() async throws {
        let vigil = makeVigil()
        _ = await openBook(vigil)
        XCTAssertTrue(device.idleTimerDisabled)
        await pass(299.9)
        XCTAssertFalse(vigil.isAsleep)
        XCTAssertEqual(vigil.darkness, 0)
        XCTAssertTrue(device.shades.isEmpty)
        XCTAssertTrue(device.idleTimerDisabled)

        await pass(0.1, until: vigil)
        XCTAssertEqual(device.shades.count, 1)
        XCTAssertEqual(device.shades.first?.darkness, 0.86)
        XCTAssertEqual(device.shades.first?.seconds, 4)
        XCTAssertFalse(device.idleTimerDisabled)
        // It goes dark once, however long nobody comes.
        await pass(3000, waits: 0)
        XCTAssertEqual(device.shades.count, 1)
        // Unless a test asks for less, that is how long the app waits.
        XCTAssertEqual(Vigil.defaultPatience, 300)
    }

    func testAnythingTheReaderDoesStartsTheWaitOver() async throws {
        // The app's own window has its watcher, and only that window.
        let watched = try appScene().windows.filter {
            $0.gestureRecognizers?.contains { $0 is TouchWatcher } == true
        }
        XCTAssertEqual(watched.count, 1)
        XCTAssertEqual(watched.first?.gestureRecognizers?.filter { $0 is TouchWatcher }.count, 1)

        /// 200 seconds, then `act`, and 300 more from there.
        func check(_ name: String, _ vigil: Vigil, _ act: () throws -> Void) async throws {
            await pass(200)
            try act()
            await pass(299.9)
            XCTAssertFalse(vigil.isAsleep, "\(name): asleep too early")
            XCTAssertTrue(device.idleTimerDisabled, name)
            await pass(0.1, until: vigil, "\(name): still awake")
            vigil.touched()
        }

        let vigil = makeVigil()
        let session = await openBook(vigil)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.addGestureRecognizer(TouchWatcher(vigil: vigil))
        try await check("touch", vigil) {
            let watcher = try XCTUnwrap(window.gestureRecognizers?.lazy
                .compactMap { $0 as? TouchWatcher }.first)
            watcher.touchesBegan([UITouch()], with: UIEvent())
        }
        try await check("turn", vigil) { session.turn(.next) }
        XCTAssertEqual(session.currentIdx, 1)
        let pager = ReaderPagerController(session: session, onClose: {})
        pager.loadViewIfNeeded()
        defer { pager.teardown() }
        try await check("key", vigil) { try press(UIKeyCommand.inputLeftArrow, on: pager) }
        XCTAssertEqual(session.currentIdx, 2)

        // Nobody reads: nothing goes dark, and the switch is left alone.
        session.close()
        device.shades = []
        vigil.touched()
        await pass(1000, waits: 0)
        XCTAssertFalse(vigil.isAsleep)
        XCTAssertTrue(device.shades.isEmpty)
        XCTAssertFalse(device.idleTimerDisabled)
    }

    /// The page another device turned to comes up by itself: nobody is
    /// awake here for that. The way back from it is a tap.
    func testFollowingAnotherDeviceDoesNotWakeTheScreen() async throws {
        let vigil = makeVigil()
        let session = await openBook(vigil, fromStart: false)
        await pass(300, until: vigil)
        progress.mergeRemote(path: "Book", page: 4, total: 9, ts: 1000)
        XCTAssertEqual(session.currentIdx, 4)
        XCTAssertTrue(vigil.isAsleep, "the other device woke the screen")
        session.goBack()
        XCTAssertFalse(vigil.isAsleep)
        XCTAssertEqual(session.currentIdx, 4, "what woke the screen turned back, too")
        session.goBack()
        XCTAssertEqual(session.currentIdx, 0)
    }

    private func press(_ input: String, on pager: ReaderPagerController) throws {
        let command = try XCTUnwrap(pager.keyCommands?.first {
            $0.input == input && $0.modifierFlags.isEmpty
        })
        pager.perform(try XCTUnwrap(command.action))
    }

    // MARK: - Waking

    func testOnlyTheFirstTouchWakes() async throws {
        prefs.shade = 0.5
        let vigil = makeVigil()
        let session = await openBook(vigil)
        await pass(300, until: vigil)
        device.shades = []

        XCTAssertTrue(vigil.touched())
        XCTAssertFalse(vigil.isAsleep)
        XCTAssertEqual(device.shades.count, 1)
        XCTAssertEqual(try XCTUnwrap(device.shades.first).darkness, 0.35, accuracy: 1e-9)
        XCTAssertEqual(device.shades.first?.seconds, 0.25)
        XCTAssertTrue(device.idleTimerDisabled)
        XCTAssertFalse(vigil.touched())
        XCTAssertEqual(device.shades.count, 1)

        // The first key does nothing else either; the next one works.
        let pager = ReaderPagerController(session: session, onClose: { XCTFail("closed") })
        pager.loadViewIfNeeded()
        defer { pager.teardown() }
        for key in [UIKeyCommand.inputLeftArrow, UIKeyCommand.inputEnd, UIKeyCommand.inputHome,
                    "g", "\r", UIKeyCommand.inputEscape] {
            let chrome = session.chromeVisible
            await pass(300, until: vigil)
            try press(key, on: pager)
            XCTAssertFalse(vigil.isAsleep)
            XCTAssertEqual(session.currentIdx, 0, "\(key.debugDescription) turned the page")
            XCTAssertFalse(session.overviewPresented)
            XCTAssertEqual(session.chromeVisible, chrome)
        }
        try press(UIKeyCommand.inputLeftArrow, on: pager)
        XCTAssertEqual(session.currentIdx, 1)
    }

    /// VoiceOver turns pages without touching the screen: the first of its
    /// commands only wakes, too.
    func testTheFirstVoiceOverCommandOnlyWakes() async throws {
        let vigil = makeVigil()
        let session = await openBook(vigil)
        let pager = ReaderPagerController(session: session, onClose: {})
        pager.loadViewIfNeeded()
        defer { pager.teardown() }
        let element = pager.pagerScrollView
        func action(_ name: String) throws -> () -> Void {
            let action = try XCTUnwrap(element.accessibilityCustomActions?.first { $0.name == name })
            return { _ = action.actionHandler?(action) }
        }
        let commands: [(String, () -> Void)] = [
            ("increment", { element.accessibilityIncrement() }),
            ("decrement", { element.accessibilityDecrement() }),
            ("three fingers", { _ = element.accessibilityScroll(.right) }),
            ("chrome", try action("メニューの表示切替")),
            ("page list", try action("ページ一覧")),
        ]
        session.goTo(page: 3, animated: false)
        for (name, command) in commands {
            let chrome = session.chromeVisible
            await pass(300, until: vigil)
            command()
            XCTAssertFalse(vigil.isAsleep, name)
            XCTAssertEqual(session.currentIdx, 3, "\(name) turned the page")
            XCTAssertEqual(session.chromeVisible, chrome, name)
            XCTAssertFalse(session.overviewPresented, name)
        }
        element.accessibilityIncrement()
        XCTAssertEqual(session.currentIdx, 4)
    }

    func testTheShadeTakesTouchesOnlyWhileAsleep() async throws {
        let scene = try appScene()
        let one = await eventually { self.shades(in: scene).count == 1 }
        XCTAssertTrue(one, "one shade per scene")
        let app = try XCTUnwrap(scene.windows.first { !($0 is ShadeWindow) })
        let vigil = makeVigil()
        let shade = ShadeWindow(in: scene, vigil: vigil)
        windows.append(shade)
        let middle = CGPoint(x: shade.bounds.midX, y: shade.bounds.midY)
        XCTAssertGreaterThan(shade.windowLevel, .statusBar)
        XCTAssertFalse(shade.isHidden)
        XCTAssertFalse(shade.canBecomeKey)
        XCTAssertEqual(shade.bounds.size, app.bounds.size)

        _ = await openBook(vigil)
        prefs.shade = 1
        vigil.shadeChanged()
        XCTAssertEqual(try XCTUnwrap(shade.rootViewController?.view.alpha), 0.7, accuracy: 0.001)
        XCTAssertEqual(shade.rootViewController?.view.backgroundColor, .black)
        XCTAssertFalse(shade.isUserInteractionEnabled)
        XCTAssertNil(shade.hitTest(middle, with: nil))

        await pass(300, until: vigil)
        XCTAssertEqual(try XCTUnwrap(shade.rootViewController?.view.alpha), 0.86, accuracy: 0.001)
        XCTAssertTrue(shade.isUserInteractionEnabled)
        XCTAssertTrue(shade.hitTest(middle, with: nil) === shade)

        let first = UITouch(), second = UITouch()
        shade.touchesBegan([first, second], with: nil)
        XCTAssertFalse(vigil.isAsleep)
        XCTAssertEqual(try XCTUnwrap(shade.rootViewController?.view.alpha), 0.7, accuracy: 0.001)
        XCTAssertTrue(shade.isUserInteractionEnabled)
        shade.touchesEnded([first], with: nil)
        XCTAssertTrue(shade.isUserInteractionEnabled, "one finger is still down")
        shade.touchesEnded([second], with: nil)
        XCTAssertFalse(shade.isUserInteractionEnabled)
        XCTAssertNil(shade.hitTest(middle, with: nil))
    }

    /// An alert has a window of its own above the reader. The dark lies over
    /// it like over everything, whichever of the two came first, and what
    /// ends the dark does not answer it.
    func testAnAlertWaitsUnderTheShade() async throws {
        let scene = try appScene()
        let theApps = scene.keyWindow
        defer { theApps?.makeKey() }
        let home = UIWindow(windowScene: scene)
        windows.append(home)
        for darkFirst in [false, true] {
            let what = darkFirst ? "came in the dark" : "was there before"
            let vigil = makeVigil()
            let shade = ShadeWindow(in: scene, vigil: vigil)
            windows.append(shade)
            let session = await openBook(vigil)
            let pager = ReaderPagerController(session: session, onClose: { XCTFail("closed") })
            defer { pager.teardown() }
            home.rootViewController = pager
            home.makeKeyAndVisible()
            XCTAssertTrue(pager.becomeFirstResponder())

            let visibility = VisibilityStore(apiProvider: { nil })
            visibility.showAll = true
            let prompt = VisibilityPrompt(visibility: visibility, apiProvider: { nil })
            let anchor = VisibilityAlert.Anchor(prompt, vigil: vigil)
            home.addSubview(anchor)
            func ask() async throws -> UIWindow {
                prompt.ask("Book", hides: true)
                let asked = await eventually { prompt.shown != nil }
                XCTAssertTrue(asked, what)
                return try XCTUnwrap(scene.windows.first { $0.windowLevel == .alert && !$0.isHidden })
            }
            let alert: UIWindow
            if darkFirst {
                await pass(300, until: vigil)
                alert = try await ask()
            } else {
                alert = try await ask()
                XCTAssertTrue(alert.isKeyWindow)
                XCTAssertEqual(alert.gestureRecognizers?.contains { $0 is TouchWatcher }, true)
                await pass(300, until: vigil)
            }
            XCTAssertGreaterThan(shade.windowLevel, alert.windowLevel)
            let middle = CGPoint(x: shade.bounds.midX, y: shade.bounds.midY)
            let atHome = await eventually { home.isKeyWindow }
            XCTAssertTrue(atHome, "\(what): the first key would answer the alert")

            // A key first, then a touch: each ends the dark and no more.
            for byTouch in [false, true] {
                if byTouch {
                    await pass(300, until: vigil)
                    let again = await eventually { home.isKeyWindow }
                    XCTAssertTrue(again, what)
                    XCTAssertTrue(shade.hitTest(middle, with: nil) === shade, what)
                    let finger = UITouch()
                    shade.touchesBegan([finger], with: nil)
                    shade.touchesEnded([finger], with: nil)
                } else {
                    try press(UIKeyCommand.inputEscape, on: pager)
                }
                XCTAssertFalse(vigil.isAsleep, what)
                XCTAssertNotNil(prompt.shown, "\(what): the alert was answered")
                XCTAssertNil(shade.hitTest(middle, with: nil), "\(what): the alert cannot be touched")
                let back = await eventually { alert.isKeyWindow }
                XCTAssertTrue(back, "\(what): the alert does not get the keys")
            }

            prompt.close(try XCTUnwrap(prompt.shown))
            XCTAssertTrue(home.isKeyWindow, what)
            anchor.end()
            anchor.removeFromSuperview()
            let gone = await eventually { alert.isHidden }
            XCTAssertTrue(gone, what)
            session.close()
            shade.isHidden = true
        }
    }

    // MARK: - Beginning and end

    func testClosingAndComingBackToTheFront() async throws {
        prefs.shade = 0.5
        for before in [false, true] {
            for asleep in [false, true] {
                device.idleTimerDisabled = before
                device.shades = []
                let vigil = makeVigil()
                let session = await openBook(vigil)
                XCTAssertTrue(device.idleTimerDisabled)
                if asleep { await pass(300, until: vigil) }
                XCTAssertEqual(vigil.isAsleep, asleep)
                session.close()
                XCTAssertEqual(device.idleTimerDisabled, before)
                XCTAssertFalse(vigil.isAsleep)
                XCTAssertEqual(vigil.darkness, 0.35, accuracy: 1e-9)
                if asleep {
                    XCTAssertEqual(try XCTUnwrap(device.shades.last).darkness, 0.35, accuracy: 1e-9)
                }
                await pass(1000, waits: 0)
                XCTAssertFalse(vigil.isAsleep, "went on after the end")
                XCTAssertEqual(device.idleTimerDisabled, before)
            }
        }

        let vigil = makeVigil()
        let session = await openBook(vigil)
        await pass(250)
        vigil.sceneChanged(to: .inactive)
        vigil.sceneChanged(to: .background)
        await pass(1000, waits: 0)
        XCTAssertFalse(vigil.isAsleep, "fell asleep in the background")
        vigil.sceneChanged(to: .active)
        await pass(299.9)
        XCTAssertFalse(vigil.isAsleep)
        await pass(0.1, until: vigil)
        // Away while asleep: awake again in front.
        vigil.sceneChanged(to: .background)
        vigil.sceneChanged(to: .active)
        XCTAssertFalse(vigil.isAsleep)

        // The next book is open before the last one has closed.
        device.idleTimerDisabled = true
        let next = await openBook(vigil)
        session.close()
        XCTAssertTrue(vigil.reader === next)
        await pass(300, until: vigil)
    }

    /// Two books side by side (iPad): what ends in one window goes on in the
    /// other.
    func testEveryWindowHasItsOwnVigil() async throws {
        for before in [false, true] {
            for closes in [true, false] {
                let what = "before \(before), closes \(closes)"
                device.idleTimerDisabled = before
                let left = makeVigil(), right = makeVigil()
                let gone = await openBook(left), read = await openBook(right)
                let shades = try [left, right].map { ShadeWindow(in: try appScene(), vigil: $0) }
                defer { for shade in shades { shade.isHidden = true } }
                let bars = try shades.map { try XCTUnwrap($0.rootViewController) }
                await pass(200, waits: 2)

                // One is closed, or its window leaves the screen.
                if closes { gone.close() } else { left.sceneChanged(to: .background) }
                XCTAssertTrue(right.reader === read, what)
                XCTAssertTrue(device.idleTimerDisabled, "\(what): the screen may go off over a book")
                read.toggleChrome()
                XCTAssertEqual(bars[1].prefersStatusBarHidden, !read.chromeVisible, what)
                XCTAssertNotEqual(bars[0].prefersStatusBarHidden, bars[1].prefersStatusBarHidden, what)
                await pass(99.9)
                XCTAssertFalse(right.isAsleep, what)
                await pass(0.1, until: right, "\(what): the other book is watched no more")
                XCTAssertFalse(left.isAsleep, what)
                XCTAssertFalse(device.idleTimerDisabled, "\(what): nobody is awake")

                right.touched()
                XCTAssertTrue(device.idleTimerDisabled, what)
                read.close()
                XCTAssertEqual(device.idleTimerDisabled, before, what)
                gone.close()
                XCTAssertEqual(device.idleTimerDisabled, before, what)
            }
        }

        // One asleep, the other not: somebody still reads.
        let left = makeVigil(), right = makeVigil()
        _ = await openBook(left)
        _ = await openBook(right)
        await pass(200, waits: 2)
        right.touched()
        await pass(100, waits: 2, until: left)
        XCTAssertFalse(right.isAsleep)
        XCTAssertTrue(device.idleTimerDisabled)
        await pass(200, until: right)
        XCTAssertFalse(device.idleTimerDisabled)
    }

    func testTheAppsWindowsDoNotShareAVigil() async throws {
        let scene = try appScene()
        let before = shades(in: scene).count
        for _ in 0..<2 {
            let window = UIWindow(windowScene: scene)
            window.rootViewController = UIHostingController(rootView: Color.clear.modifier(WindowVigil()))
            window.isHidden = false
            window.layoutIfNeeded()
            windows.append(window)
        }
        let came = await eventually { self.shades(in: scene).count == before + 2 }
        XCTAssertTrue(came)
        let all = shades(in: scene)
        XCTAssertEqual(Set(all.map { ObjectIdentifier($0.vigil) }).count, all.count)

        // 「さらに暗く」 is one setting for all of them.
        let shade = ReaderPreferences.shared.shade
        defer { ReaderPreferences.shared.shade = shade }
        ReaderPreferences.shared.shade = 1
        let dark = await eventually {
            all.allSatisfy { ($0.rootViewController?.view.alpha ?? 0) > 0.69 }
        }
        XCTAssertTrue(dark, "a window did not follow the slider")
    }

    func testTheOldKeepScreenOnValueIsIgnored() async throws {
        defaults.set(false, forKey: "bookq.reader.keepScreenOn")
        prefs = ReaderPreferences(defaults: defaults)
        _ = await openBook(makeVigil())
        XCTAssertTrue(device.idleTimerDisabled)
    }

    // MARK: - Status bar

    func testTheShadeFollowsTheReadersStatusBar() async throws {
        let scene = try appScene()
        let app = try XCTUnwrap(scene.windows.first { !($0 is ShadeWindow) && $0.isKeyWindow }
            ?? scene.windows.first { !($0 is ShadeWindow) })
        let shade = try XCTUnwrap(shades(in: scene).first)
        let root = try XCTUnwrap(shade.rootViewController)
        let statusBar = try XCTUnwrap(scene.statusBarManager)

        // The shelf.
        XCTAssertFalse(root.prefersStatusBarHidden)
        XCTAssertFalse(root.prefersHomeIndicatorAutoHidden)
        let shown = await eventually { !statusBar.isStatusBarHidden }
        XCTAssertTrue(shown)

        // The app's own shade and vigil: what the system makes of them.
        let session = await openBook(shade.vigil)
        XCTAssertTrue(shade.vigil.reader === session)
        for visible in [false, true, false] {
            session.toggleChrome()
            XCTAssertEqual(session.chromeVisible, visible)
            XCTAssertEqual(root.prefersStatusBarHidden, !visible)
            XCTAssertEqual(root.prefersHomeIndicatorAutoHidden, !visible)
            let followed = await eventually { statusBar.isStatusBarHidden == !visible }
            XCTAssertTrue(followed, "the status bar did not follow the chrome (\(visible))")
        }
        // Its glyphs are to be read on the canvas.
        XCTAssertEqual(root.preferredStatusBarStyle, .lightContent)
        session.setBackground(.white)
        XCTAssertEqual(root.preferredStatusBarStyle, .darkContent)
        session.close()
        XCTAssertFalse(root.prefersStatusBarHidden)
        XCTAssertFalse(root.prefersHomeIndicatorAutoHidden)
        XCTAssertEqual(root.preferredStatusBarStyle, .lightContent)
        let back = await eventually { !statusBar.isStatusBarHidden }
        XCTAssertTrue(back)

        // A full screen without a reader of its own (a pair's) still hides
        // the bar with its chrome.
        let chrome = Chrome()
        let screen = UIHostingController(rootView: FullScreen(chrome: chrome).environment(shade.vigil))
        screen.modalPresentationStyle = .fullScreen
        let presenter = try XCTUnwrap(app.rootViewController)
        presenter.present(screen, animated: false)
        for visible in [true, false, true, false] {
            chrome.isVisible = visible
            let followed = await eventually { statusBar.isStatusBarHidden == !visible }
            XCTAssertTrue(followed, "the bar of a full screen (\(visible))")
            XCTAssertFalse(root.prefersHomeIndicatorAutoHidden, "only where it is asked for")
        }
        // The black screen of a pair that is cut shows neither.
        chrome.isBlack = true
        let black = await eventually {
            root.prefersHomeIndicatorAutoHidden && statusBar.isStatusBarHidden
        }
        XCTAssertTrue(black, "the system's bars stay on the black screen")
        presenter.dismiss(animated: false)
        let returned = await eventually { !statusBar.isStatusBarHidden }
        XCTAssertTrue(returned, "no bar on the shelf after the full screen")
        XCTAssertFalse(root.prefersHomeIndicatorAutoHidden)
    }

    @Observable
    final class Chrome {
        var isVisible = true
        var isBlack = false
    }

    private struct FullScreen: View {
        let chrome: Chrome
        var body: some View {
            Color.black.statusBarHiddenUnderShade(chrome.isBlack || !chrome.isVisible,
                                                  homeIndicatorToo: chrome.isBlack)
        }
    }
}
