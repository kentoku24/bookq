import BookqCore
import os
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
        // A shade goes with its window, and the next test counts them.
        let scene = try appScene()
        let gone = await eventually { self.shades(in: scene).count == 1 }
        XCTAssertTrue(gone, "a shade is still over the app")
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

    /// A 9-page book on page 1; `Lib/Series` has three chapters (`ch0` to
    /// `ch2`) of three pages each.
    /// `isThere`: which chapters the shelf has by now, to read on into.
    private func openBook(_ vigil: Vigil, fromStart: Bool = true, path: String = "Book",
                          notes: ReaderNotesStore? = nil,
                          fetch: (@Sendable (URL, String?) async throws -> ImageFetchResult)? = nil,
                          isThere: ((String) -> Bool)? = nil) async -> ReaderSession {
        func folder(_ name: String, pages: Int) -> TreeNode {
            TreeNode(name: name, type: "folder", children: (0..<pages).map {
                TreeNode(name: String(format: "p%02d.jpg", $0), type: "image")
            })
        }
        let tree = [folder("Book", pages: 9),
                    TreeNode(name: "Lib", type: "folder", children: [
                        TreeNode(name: "Series", type: "folder",
                                 children: (0..<3).map { folder("ch\($0)", pages: 3) })])]
        let pipeline = ImagePipeline(diskRoot: root.appendingPathComponent("images"),
                                     memoryLimitBytes: 8 * 1024 * 1024, aspectRatioFile: nil)
        if let fetch {
            pipeline.configure(ImagePipeline.Configuration(scope: Self.scope, fetch: fetch))
        }
        let session = ReaderSession(
            path: path,
            deps: .init(api: StubURLProtocol.api(), tree: tree, progress: progress,
                        offline: OfflineStore(apiProvider: { nil },
                                              root: root.appendingPathComponent("offline")),
                        originalImages: false, external: nil, pipeline: pipeline,
                        brightness: { 1 }, vigil: vigil, notes: notes,
                        readingOrder: { path in
                            isThere.map { ReadingOrder(for: path, in: tree, isVisible: $0) }
                        }),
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
        session.goTo(page: 8, animated: false)
        try await check("the end face", vigil) { session.turn(.next) }
        XCTAssertTrue(session.endReached)
        try await check("back from it", vigil) { session.turn(.previous) }
        XCTAssertFalse(session.endReached)
        session.turn(.next)
        try await check("a finger that takes it off", vigil) {
            session.engineWillBeginDragging()
            session.engineDidChangeSpread(7, userInitiated: true)
            session.engineDidSettle(on: 7)
        }
        XCTAssertFalse(session.endReached)
        session.close()

        var hasCome = false
        let volumes = await openBook(vigil, path: "Lib/Series/ch1",
                                     isThere: { $0 != "Lib/Series/ch2" || hasCome })
        volumes.goToChapterEnd()
        XCTAssertEqual(volumes.counterText, "3 / 3")
        hasCome = true
        try await check("a volume that has come", vigil) { volumes.turn(.next) }
        XCTAssertEqual(volumes.chapterTitle, "ch2")

        // Nobody reads: nothing goes dark, and the switch is left alone.
        volumes.close()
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
        session.close()

        // Into another volume, too; and pages that are only grouped anew.
        progress.mergeRemote(path: "Lib/Series/ch0", page: 1, total: 3, ts: 1000)
        let volumes = await openBook(vigil, fromStart: false, path: "Lib/Series/ch0",
                                     isThere: { _ in true })
        await pass(300, until: vigil)
        progress.mergeRemote(path: "Lib/Series/ch1", page: 1, total: 3, ts: 2000)
        XCTAssertEqual(volumes.chapterTitle, "ch1")
        volumes.pageDidLoad(0, aspectRatio: 0.3)
        let isRegrouped = await eventually { volumes.work?.longStrips == [0] }
        XCTAssertTrue(isRegrouped)
        XCTAssertTrue(vigil.isAsleep, "nobody was there")
        XCTAssertEqual(clock.sleeping, 0, "the wait started over")
    }

    /// What it only offers waits for a tap, and in the dark for two.
    func testTheFirstTapOnAnOfferOnlyWakes() async throws {
        let vigil = makeVigil()
        let session = await openBook(vigil, fromStart: false)
        progress.mergeRemote(path: "Book", page: 4, total: 9, ts: 1000)
        XCTAssertEqual(session.currentIdx, 4)
        await pass(300, until: vigil)
        progress.mergeRemote(path: "Book", page: 6, total: 9, ts: 2000)
        XCTAssertEqual(session.elsewhere?.place.page, 6)
        XCTAssertTrue(vigil.isAsleep, "the offer woke the screen")

        session.followElsewhere()
        XCTAssertFalse(vigil.isAsleep)
        XCTAssertEqual(session.currentIdx, 4, "what woke the screen followed the offer, too")
        XCTAssertNotNil(session.elsewhere, "the offer is gone")
        session.followElsewhere()
        XCTAssertEqual(session.currentIdx, 6)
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

    /// The same on the end face, which has commands of its own, and for the
    /// keys, which the pager still takes under it.
    func testTheFirstCommandOnTheEndFaceOnlyWakes() async throws {
        prefs.pageTurnAnimation = false
        let vigil = makeVigil()
        let session = await openBook(vigil)
        let pager = ReaderPagerController(session: session, onClose: { XCTFail("closed") })
        pager.loadViewIfNeeded()
        defer { pager.teardown() }
        func reachTheEnd() {
            session.goTo(page: 8, animated: false)
            session.turn(.next)
            XCTAssertTrue(session.endReached)
        }
        reachTheEnd()
        let window = UIWindow(windowScene: try appScene())
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = UIHostingController(rootView: ReaderEndLayer(session: session))
        window.isHidden = false
        windows.append(window)
        func face() -> UIView? {
            func find(_ view: UIView) -> UIView? {
                view.accessibilityIdentifier == "readerEndFace" ? view
                    : view.subviews.lazy.compactMap(find).first
            }
            return find(window)
        }
        func isUp() async { _ = await eventually { face() != nil } }

        // Each with what it is there for: back, or the controls.
        let commands: [(String, isBack: Bool, () throws -> Void)] = [
            ("decrement", true, { face()?.accessibilityDecrement() }),
            ("three fingers", true, { _ = face()?.accessibilityScroll(.right) }),
            ("escape", true, { _ = face()?.accessibilityPerformEscape() }),
            ("chrome", false, {
                let action = try XCTUnwrap(face()?.accessibilityCustomActions?.first)
                _ = action.actionHandler?(action)
            }),
            ("right arrow", true, { try self.press(UIKeyCommand.inputRightArrow, on: pager) }),
            ("Home", true, { try self.press(UIKeyCommand.inputHome, on: pager) }),
            ("return", false, { try self.press("\r", on: pager) }),
        ]
        for (name, isBack, command) in commands {
            reachTheEnd()
            await isUp()
            let chrome = session.chromeVisible
            await pass(300, until: vigil)
            try command()
            XCTAssertFalse(vigil.isAsleep, name)
            XCTAssertTrue(session.endReached, "\(name) did more than wake")
            XCTAssertEqual(session.chromeVisible, chrome, name)
            try command()
            XCTAssertEqual(session.endReached, !isBack, name)
            if !isBack { XCTAssertEqual(session.chromeVisible, !chrome, name) }
        }

        reachTheEnd()
        await isUp()
        // Long enough for a turn to lead on from it (`TapBurstGuard`).
        await settle(0.6)
        let onward: [(String, () throws -> Void)] = [
            ("left arrow", { try self.press(UIKeyCommand.inputLeftArrow, on: pager) }),
            ("increment", { face()?.accessibilityIncrement() }),
        ]
        for (name, command) in onward {
            await pass(300, until: vigil)
            try command()
            XCTAssertFalse(vigil.isAsleep, name)
            XCTAssertFalse(session.wantsToClose, "\(name) did more than wake")
        }
        face()?.accessibilityIncrement()
        XCTAssertTrue(session.wantsToClose)
    }

    /// The same for 「再読み込み」, on a page that failed.
    func testTheFirstReloadOnlyWakes() async throws {
        let asked = OSAllocatedUnfairLock(initialState: 0)
        let vigil = makeVigil()
        let session = await openBook(vigil) { url, _ in
            if url.lastPathComponent == "p00.jpg" { asked.withLock { $0 += 1 } }
            throw APIError.status(500)
        }
        let pager = ReaderPagerController(session: session, onClose: {})
        defer { pager.teardown() }
        pager.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        pager.view.layoutIfNeeded()
        let reload = try XCTUnwrap(pager.pagerScrollView.accessibilityCustomActions?
            .first { $0.name == "再読み込み" })
        let hasFailed = await eventually {
            pager.pagerScrollView.accessibilityValue?.contains("読み込めませんでした") == true
        }
        XCTAssertTrue(hasFailed, pager.pagerScrollView.accessibilityValue ?? "no value")
        let before = asked.withLock { $0 }
        XCTAssertGreaterThan(before, 0)

        await pass(300, until: vigil)
        _ = reload.actionHandler?(reload)
        XCTAssertFalse(vigil.isAsleep)
        await settle()
        XCTAssertEqual(asked.withLock { $0 }, before, "what woke the screen asked for the page, too")
        _ = reload.actionHandler?(reload)
        let isAsked = await eventually { asked.withLock { $0 } > before }
        XCTAssertTrue(isAsked)
    }

    /// All that VoiceOver can work beside the page: the panel, the page list,
    /// the end face, the card, the settings, and what a control of theirs
    /// opens. One added to them is tried here as well.
    func testTheFirstCommandOnAnyControlOnlyWakes() async throws {
        let spoken = try SpokenControls()
        defer { spoken.end() }
        let vigil = makeVigil()
        let notes = ReaderNotesStore(scopeProvider: { Self.scope })
        defer { UserDefaults.standard.removeObject(forKey: ReaderNotesStore.storageKey(scope: Self.scope)) }
        let session = await openBook(vigil, path: "Lib/Series/ch1", notes: notes)
        let external = ExternalDisplayStore()
        external.markAccessoryPresented()
        var taps: [String] = []
        func tap(_ name: String) -> () -> Void { { taps.append(name) } }
        func reachTheEnd() {
            session.goTo(page: session.work!.images.count - 1, animated: false)
            session.turn(.next)
        }
        reachTheEnd()
        let ending = try XCTUnwrap(session.ending?.lines.joined(separator: "。"))

        /// As it is before each command on `screen`.
        func reset(_ screen: String) {
            taps = []
            session.goTo(page: 4, animated: false)
            if screen == "end face" { reachTheEnd() } else if !session.chromeVisible { session.toggleChrome() }
            session.overviewPresented = screen == "page list"
            session.settingsPresented = screen == "settings"
            if let drawer = session.openDrawer { session.toggleDrawer(drawer) }
            if session.isSpreadBookmarked { session.toggleBookmark() }
            external.userEnabled = true
            session.setPaper(.white)
            session.setShade(0.5)
            session.setDirection(.rightToLeft)
            session.setBackground(.black)
            session.setLandscapeSpread(screen == "panel, two pages")
            if session.hasPairCorrections { session.undoPairCorrections() }
            session.setLandscapePeek(true)
            session.setTrimsMargins(true)
            prefs.tapForwardLeft = true
            prefs.pageTurnAnimation = true
            prefs.haptics = true
        }
        /// Everything a control can change.
        func state() -> [String] {
            taps + ["\(session.currentIdx)", "\(session.endReached)", "\(session.wantsToClose)",
                    "\(session.overviewPresented)",
                    "\(session.settingsPresented)", "\(session.openDrawer as Any)",
                    "\(session.isSpreadBookmarked)", "\(external.userEnabled)",
                    "\(prefs.paper)", "\(prefs.shade)", "\(prefs.direction)",
                    "\(prefs.background)", "\(prefs.landscapeSpread)", "\(session.work?.spreads ?? [])",
                    "\(prefs.landscapePeek)", "\(prefs.trimsMargins)",
                    "\(prefs.tapForwardLeft)", "\(prefs.pageTurnAnimation)", "\(prefs.haptics)"]
        }

        let portrait = CGSize(width: 390, height: 844), landscape = CGSize(width: 844, height: 390)
        /// `opened`: those that another one has to bring up.
        let screens: [(name: String, size: CGSize, view: AnyView, controls: Set<String>,
                       opened: Set<String>)] = [
            ("panel", portrait,
             AnyView(ReaderChrome(session: session, onClose: tap("close"))),
             ["閉じる", "ページ一覧", "しおり", "外部ディスプレイに表示", "明るさ", "読書設定",
              "前の章", "次の章", "ページ位置"],
             ["自動", "白", "生成り", "夜", "さらに暗く"]),
            ("panel, landscape", landscape,
             AnyView(ReaderChrome(session: session, onClose: tap("close"))), ["見開き表示"], ["夜"]),
            ("panel, two pages", landscape,
             AnyView(ReaderChrome(session: session, onClose: tap("close"))),
             ["見開き表示", "見開きの組み"],
             ["夜", "1ページだけ", "2ページだけ", "2ページと3ページを組む",
              "この巻の直しをすべて取り消す"]),
            ("page list", portrait, AnyView(OverviewView(session: session)),
             ["しおりだけ", "閉じる", "1 ページ", "3 ページ"], []),
            ("end face", portrait, AnyView(ReaderEndLayer(session: session)), [ending], []),
            ("failure", portrait,
             AnyView(ReaderMessageCard(systemImage: "xmark", symbolColor: .red, title: "", message: nil,
                                       closeIdentifier: "close", onClose: tap("close"),
                                       retry: tap("retry"))),
             ["閉じる", "再試行"], []),
            // Rows that are out of sight do not exist: high enough for all.
            ("settings", CGSize(width: 390, height: 1100), AnyView(ReaderSettingsSheet(session: session)),
             ["完了", "左から右", "左タップで次へ", "見開き表示", "単ページで前後のページを見せる",
              "ページめくりのアニメーション", "触覚フィードバック", "余白を詰める", "グレー"], []),
        ]
        for screen in screens {
            session.viewportChanged(screen.size)
            reset(screen.name)
            let window = UIWindow(windowScene: try appScene())
            window.frame = CGRect(origin: .zero, size: screen.size)
            // Without what fades: it can be found until it is gone.
            window.rootViewController = UIHostingController(
                rootView: screen.view.environmentObject(external).environment(vigil)
                    .transaction {
                        $0.animation = nil
                        $0.disablesAnimations = true
                    })
            window.isHidden = false
            windows.append(window)
            func controls() -> [SpokenElement] { spoken.controls(in: window) }
            let isUp = await eventually {
                screen.controls.isSubset(of: controls().compactMap(\.label))
            }
            XCTAssertTrue(isUp, "\(screen.name): \(controls().map(\.label))")
            // A card takes no tap at first (`TapBurstGuard`).
            await settle(0.6)

            func names() -> [String] { controls().compactMap { $0.identifier ?? $0.label } }
            /// With what the controls say of themselves.
            func all() -> [String] {
                state() + controls().map {
                    "\($0.label ?? "") \($0.object.accessibilityValue ?? "") \($0.traits.rawValue)"
                }
            }
            // Each by the way to it: the controls that bring it up, and itself.
            var ways = names().map { [$0] }
            var known = Set(names()), tried = Set<String>()
            while !ways.isEmpty {
                let way = ways.removeFirst()
                let what = "\(screen.name): \(way.joined(separator: ", "))"
                func control(_ name: String) throws -> SpokenElement {
                    try XCTUnwrap(controls().first { ($0.identifier ?? $0.label) == name }, what)
                }
                reset(screen.name)
                // The end face goes on only after a pause (`TapBurstGuard`).
                await settle(screen.name == "end face" ? 0.6 : 0.05)
                for opener in way.dropLast() {
                    spoken.use(try control(opener))
                    await settle(0.05)
                }
                let name = try XCTUnwrap(way.last)
                let isSelected = try control(name).traits.contains(.selected)
                tried.insert(try control(name).label ?? "")
                let before = all()
                await pass(300, until: vigil)
                spoken.use(try control(name))
                XCTAssertFalse(vigil.isAsleep, "\(what) does not wake")
                await settle(0.05)
                XCTAssertEqual(all(), before, "\(what) did more than wake")

                // Awake, it does what it is there for.
                spoken.use(try control(name))
                if !isSelected {
                    let acted = await eventually { all() != before }
                    XCTAssertTrue(acted, "\(what) does nothing")
                }
                await settle(0.05)
                ways += names().filter { known.insert($0).inserted }.map { way + [$0] }
            }
            XCTAssertEqual(screen.controls.union(screen.opened).subtracting(tried), [], screen.name)
            window.isHidden = true
        }
        try await checkTheFirstEscapeOnlyWakes(session, vigil, external, spoken)
    }

    /// VoiceOver's escape, in the reader itself, on all that lies over the
    /// page and goes away with it.
    private func checkTheFirstEscapeOnlyWakes(_ session: ReaderSession, _ vigil: Vigil,
                                              _ external: ExternalDisplayStore,
                                              _ spoken: SpokenControls) async throws {
        let window = UIWindow(windowScene: try appScene())
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let host = UIHostingController(rootView: ReaderSessionView(session: session)
            .environmentObject(external).environment(vigil))
        window.rootViewController = host
        window.isHidden = false
        windows.append(window)
        session.overviewPresented = false
        session.settingsPresented = false
        let last = try XCTUnwrap(session.work?.images.indices.last)
        session.goTo(page: last, animated: false)
        session.turn(.next)
        let ending = try XCTUnwrap(session.ending?.lines.joined(separator: "。"))

        let layers: [(name: String, control: String, open: () -> Void, isOpen: () -> Bool)] = [
            ("end face", ending, {
                session.goTo(page: last, animated: false)
                session.turn(.next)
            }, { session.endReached }),
            ("page list", "しおりだけ", { session.overviewPresented = true },
             { session.overviewPresented }),
            ("settings", "完了", { session.settingsPresented = true },
             { session.settingsPresented && host.presentedViewController?.isBeingDismissed == false }),
        ]
        for layer in layers {
            func control() -> SpokenElement? {
                spoken.controls(in: window).first { $0.label == layer.control }
            }
            layer.open()
            let isUp = await eventually { layer.isOpen() && control() != nil }
            XCTAssertTrue(isUp, "\(layer.name): \(spoken.controls(in: window).map(\.label))")
            // A sheet that still comes up cannot be sent away.
            await settle(0.6)
            await pass(300, until: vigil)
            spoken.escape(from: try XCTUnwrap(control(), layer.name))
            XCTAssertFalse(vigil.isAsleep, "\(layer.name): escape does not wake")
            await settle()
            guard layer.isOpen(), let again = control() else {
                XCTFail("\(layer.name): what woke the screen closed it, too")
                continue
            }
            spoken.escape(from: again)
            let isGone = await eventually { !layer.isOpen() && control() == nil }
            XCTAssertTrue(isGone, "\(layer.name): escape does not close it")
        }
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
        let dark = await eventually { abs((shade.rootViewController?.view.alpha ?? 0) - 0.7) < 0.001 }
        XCTAssertTrue(dark, "the shade does not follow the slider")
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

    /// Without the zoom from a tile (Reduce Motion, the book opened at
    /// launch, no tile to grow from) the reader is a plain cover. It is
    /// watched all the same, even where the shelf is taken out of the window
    /// below it, as UIKit does under a full screen of its own.
    func testAReaderThatTakesTheShelfAwayIsWatchedToo() async throws {
        let scene = try appScene()
        let before = shades(in: scene)
        let shade = ReaderPreferences.shared.shade
        defer { ReaderPreferences.shared.shade = shade }
        ReaderPreferences.shared.shade = 0
        let opener = Opener()
        let window = UIWindow(windowScene: scene)
        let shelf = UIHostingController(rootView: Shelf(opener: opener))
        window.rootViewController = shelf
        window.makeKeyAndVisible()
        windows.append(window)
        func shadesHere() -> [ShadeWindow] {
            shades(in: scene).filter { one in !before.contains { $0 === one } }
        }
        func watchers() -> [UIGestureRecognizer] {
            window.gestureRecognizers?.filter { $0 is TouchWatcher } ?? []
        }
        let came = await eventually { shadesHere().count == 1 && watchers().count == 1 }
        XCTAssertTrue(came)
        let first = try XCTUnwrap(shadesHere().first)

        func check(_ what: String) async throws {
            XCTAssertEqual(watchers().count, 1, "\(what): touches are not seen")
            XCTAssertEqual(shadesHere().count, 1, "\(what): nothing to darken with")
            XCTAssertTrue(shadesHere().first === first, what)
            // The reader has the slider, and the shade has to follow it.
            for (value, darkness) in [(1.0, 0.7), (0.0, 0.0)] {
                ReaderPreferences.shared.shade = value
                let followed = await eventually {
                    abs((first.rootViewController?.view.alpha ?? -1) - darkness) < 0.01
                }
                XCTAssertTrue(followed, "\(what): the shade does not follow the slider")
            }
        }
        try await check("shelf")

        opener.isOpen = true
        let covered = await eventually { opener.vigil != nil && shelf.presentedViewController != nil }
        XCTAssertTrue(covered)
        await settle(1)
        XCTAssertTrue(opener.vigil === first.vigil, "the reader has another vigil than the shade")
        try await check("a cover without the zoom")
        opener.isOpen = false
        let uncovered = await eventually { shelf.presentedViewController == nil }
        XCTAssertTrue(uncovered)
        try await check("back from it")

        let reader = UIViewController()
        reader.modalPresentationStyle = .fullScreen
        shelf.present(reader, animated: false)
        let taken = await eventually { shelf.view.window == nil }
        XCTAssertTrue(taken, "the shelf is still in the window")
        // SwiftUI goes on updating the shelf for a moment, and then no more.
        await settle(0.5)
        try await check("the shelf is out of the window")
        shelf.dismiss(animated: false)
        let back = await eventually { shelf.view.window === window }
        XCTAssertTrue(back)
        try await check("back in the window")

        // With the window goes what was on it.
        window.isHidden = true
        window.rootViewController = nil
    }

    @Observable
    final class Opener {
        var isOpen = false
        /// What the reader finds in its environment.
        var vigil: Vigil?
    }

    private struct Shelf: View {
        @Bindable var opener: Opener

        var body: some View {
            Color.gray
                .fullScreenCover(isPresented: $opener.isOpen) { Reader(opener: opener) }
                .modifier(WindowVigil())
        }

        struct Reader: View {
            let opener: Opener
            @Environment(Vigil.self) private var vigil: Vigil?

            var body: some View { Color.black.onAppear { opener.vigil = vigil } }
        }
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
        // With a turn it goes later than the chrome (`followBars`).
        session.toggleChrome()
        let isBack = await eventually { !statusBar.isStatusBarHidden }
        XCTAssertTrue(isBack)
        session.turn(.next)
        XCTAssertFalse(session.chromeVisible)
        XCTAssertFalse(root.prefersStatusBarHidden)
        XCTAssertFalse(root.prefersHomeIndicatorAutoHidden)
        let gone = await eventually { statusBar.isStatusBarHidden }
        XCTAssertTrue(gone, "the status bar stayed after the turn")
        XCTAssertTrue(root.prefersStatusBarHidden)
        XCTAssertTrue(root.prefersHomeIndicatorAutoHidden)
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

    /// The shared reader itself asks for both, and lets go of both.
    func testACutPairHidesTheSystemsBars() async throws {
        PairBench.stubHTTP()
        let bench = await PairBench.open()
        defer { bench.tearDown() }
        try await bench.startReading(as: .follower)
        let vigil = makeVigil()
        bench.show(under: vigil)
        await settle()
        XCTAssertFalse(vigil.hidesStatusBar)
        XCTAssertFalse(vigil.hidesHomeIndicator)

        for _ in 0..<2 {
            await bench.cut()
            let black = await eventually { vigil.hidesStatusBar && vigil.hidesHomeIndicator }
            XCTAssertTrue(black, "the system's bars stay on the black screen")
            // The page that is gone has nothing to say any more.
            await settle(0.5)
            XCTAssertTrue(vigil.hidesStatusBar)
            XCTAssertTrue(vigil.hidesHomeIndicator)

            await bench.pass(1)
            try await bench.acceptResume()
            let back = await eventually { !vigil.hidesStatusBar && !vigil.hidesHomeIndicator }
            XCTAssertTrue(back, "the bars did not come back with the page")
            await settle(0.5)
            XCTAssertFalse(vigil.hidesStatusBar)
            XCTAssertFalse(vigil.hidesHomeIndicator)
        }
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
