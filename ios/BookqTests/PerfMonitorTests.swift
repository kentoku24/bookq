import BookqCore
import UIKit
import XCTest
@testable import Bookq

/// The opt-in perf monitor: its switch, and the reader hooks that open and
/// close its spans. The pairing and percentile rules themselves are
/// `BookqCore.PerfRecorder` (`PerfMetricsTests`); here a real session and
/// pager drive a monitor that is ticked by hand.
@MainActor
final class PerfMonitorTests: XCTestCase {
    nonisolated private static let scope = "perf-monitor.test|anon"
    private static let size = CGSize(width: 390, height: 844)

    private var suiteName = ""
    private var defaults: UserDefaults!
    private var prefs: ReaderPreferences!
    private var progress: ReadingProgressStore!
    private var offline: OfflineStore!
    private var pipeline: ImagePipeline!
    private var gate: PageGate!
    private var root: URL!
    private var monitor: PerfMonitor!
    private var opened: [(ReaderSession, ReaderPagerController)] = []

    override func setUp() async throws {
        StubURLProtocol.reset()
        suiteName = "PerfMonitorTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        prefs = ReaderPreferences(defaults: defaults)
        Self.clearProgress()
        progress = ReadingProgressStore(scopeProvider: { Self.scope })
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("PerfMonitorTests-\(UUID().uuidString)", isDirectory: true)
        offline = OfflineStore(apiProvider: { nil }, root: root.appendingPathComponent("offline"))
        gate = PageGate()
        pipeline = ImagePipeline(diskRoot: root.appendingPathComponent("images"),
                                 memoryLimitBytes: 64 * 1024 * 1024, aspectRatioFile: nil)
        let gate = self.gate!
        let png = Self.makePNG()
        pipeline.configure(ImagePipeline.Configuration(
            scope: Self.scope,
            fetch: { url, _ in
                // A page arrives only once the test opens its gate.
                while !gate.isOpen(url.lastPathComponent) {
                    try await Task.sleep(nanoseconds: 5_000_000)
                }
                return .data(png, etag: nil)
            }))
        monitor = PerfMonitor()
        PerfMonitor.shared = monitor
    }

    override func tearDown() async throws {
        PerfMonitor.shared = nil
        gate.openAll()
        for (session, controller) in opened {
            controller.teardown()
            session.close()
        }
        opened = []
        defaults.removePersistentDomain(forName: suiteName)
        // After the closes above: each one saves the book's position.
        Self.clearProgress()
        try? FileManager.default.removeItem(at: root)
        StubURLProtocol.reset()
    }

    /// The reading position this class leaves behind: every close saves
    /// it (v2), and a book reopened at another page materializes other
    /// spreads than the tests wait for. v1 too, which a fresh store would
    /// migrate.
    private static func clearProgress() {
        UserDefaults.standard.removeObject(forKey: ReadingProgressStore.v1StorageKey(scope: scope))
        UserDefaults.standard.removeObject(forKey: ReadingProgressStore.storageKey(scope: scope))
    }

    // MARK: - Switch

    /// Only its own flag turns measurement on; the credential, reset and
    /// server hooks of the UI tests never do (and it never turns them on:
    /// nothing in `AppModel` reads `PerfSwitch`).
    func testSwitchReadsOnlyItsOwnFlag() {
        func on(_ arguments: [String], _ environment: [String: String] = [:]) -> Bool {
            PerfSwitch.isEnabled(arguments: ["Bookq"] + arguments, environment: environment)
        }
        XCTAssertFalse(on([]))
        XCTAssertFalse(on(["-testToken", "t", "-uitestReset", "-serverURL", "http://127.0.0.1:8080"],
                          ["BOOKQ_TEST_TOKEN": "t", "BOOKQ_UI_TEST_RESET": "1"]))
        XCTAssertTrue(on(["-perfMonitor"]))
        XCTAssertTrue(on(["-perfMonitor", "YES"]))
        XCTAssertTrue(on(["-perfMonitor", "-serverURL", "http://127.0.0.1:8080"]))
        XCTAssertFalse(on(["-perfMonitor", "NO"]))
        XCTAssertFalse(on(["-perfMonitor", "0"]))
        XCTAssertTrue(on([], ["BOOKQ_PERF_MONITOR": "1"]))
        XCTAssertFalse(on([], ["BOOKQ_PERF_MONITOR": "0"]))
        XCTAssertFalse(on([], ["BOOKQ_PERF_MONITOR": ""]))
    }

    /// The test host is a normal launch: no monitor exists until a test
    /// installs one, so every hook is a nil check.
    func testNormalLaunchIsUnmeasured() {
        XCTAssertFalse(PerfSwitch.isEnabled)
    }

    // MARK: - Reader

    /// Open → the first spread's page lands; a cold turn waits for its page;
    /// a warm turn is done at the next frame; a turn still waiting when the
    /// reader closes is dropped, not counted.
    func testReaderSpansFollowWhatIsOnScreen() async throws {
        monitor.readerOpenBegan(at: CACurrentMediaTime())
        let (session, controller) = try await openReader()
        XCTAssertTrue(monitor.recorder.isAwaiting(.readerOpen, key: "open"),
                      "no page yet: the open waits")

        gate.open("p00.png")
        await waitUntil { controller.perfSpreadLoaded(0) }
        tick()
        XCTAssertEqual(monitor.recorder.total(.readerOpen), 1, "open ends with page 0 on screen")

        // Cold: page 1 has not arrived when the turn starts.
        session.turn(.next)
        XCTAssertEqual(session.currentSpread, 1)
        XCTAssertTrue(monitor.recorder.isAwaiting(.pageTurn, key: "turn"))
        tick()
        XCTAssertEqual(monitor.recorder.total(.pageTurn), 0, "a frame alone does not end it")
        gate.open("p01.png")
        await waitUntil { !self.monitor.recorder.isAwaiting(.pageTurn, key: "turn") }
        tick()
        XCTAssertEqual(monitor.recorder.summary(.pageTurn, variant: .cold).count, 1)

        // Warm: page 2 is already up in its (off-screen) view.
        gate.open("p02.png")
        await waitUntil { controller.perfSpreadLoaded(2) }
        session.turn(.next)
        XCTAssertFalse(monitor.recorder.isAwaiting(.pageTurn, key: "turn"),
                       "on screen at once: ready for the next frame")
        tick()
        XCTAssertEqual(monitor.recorder.summary(.pageTurn, variant: .warm).count, 1)

        // A jump elsewhere supersedes a waiting turn; closing drops the next.
        session.turn(.next)
        XCTAssertTrue(monitor.recorder.isAwaiting(.pageTurn, key: "turn"))
        session.goTo(page: 6, animated: false)
        XCTAssertEqual(monitor.recorder.dropped(.pageTurn)[.superseded], 1)
        session.turn(.next)
        XCTAssertTrue(monitor.recorder.isAwaiting(.pageTurn, key: "turn"))
        session.close()
        XCTAssertEqual(monitor.recorder.dropped(.pageTurn)[.closed], 1)
        XCTAssertEqual(monitor.recorder.total(.pageTurn), 2)
    }

    /// Reopening a work whose first page is still in memory: the page is
    /// drawn while the strip is built, and no later callback looks again —
    /// so the open must end at the next frame, not at the first turn (or
    /// a neighbour's late page), nor time out after 15 s.
    func testOpenWithItsPageInMemoryEndsAtTheNextFrame() async throws {
        let (first, firstController) = try await openReader()
        gate.open("p00.png")
        await waitUntil { firstController.perfSpreadLoaded(0) }
        firstController.teardown()
        first.close()

        monitor.readerOpenBegan(at: CACurrentMediaTime())
        let (session, controller) = try await openReader()
        XCTAssertEqual(session.currentSpread, 0)
        XCTAssertTrue(controller.perfSpreadLoaded(0), "warm: page 0 came from memory")
        XCTAssertFalse(monitor.recorder.isAwaiting(.readerOpen, key: "open"),
                       "on screen in the layout that built the strip")
        tick()
        XCTAssertEqual(monitor.recorder.total(.readerOpen), 1)
        XCTAssertEqual(monitor.recorder.droppedTotal(.readerOpen), 0)
    }

    /// Drawing the summary would cost the turn frames of its own.
    func testTheHUDWaitsForThePageToLand() {
        let hud = PerfHUD()
        monitor.hud = hud
        defer { monitor.hud = nil }
        monitor.stripMoved()
        tick()
        XCTAssertNil(hud.summary)
        monitor.stripRested()
        tick()
        XCTAssertNotNil(hud.summary)
    }

    /// A turn at the last spread goes nowhere: nothing is measured.
    func testTurnThatDoesNotMoveIsNotMeasured() async throws {
        let (session, _) = try await openReader()
        session.goTo(page: 8, animated: false)
        session.turn(.next)
        XCTAssertFalse(monitor.recorder.isAwaiting(.pageTurn, key: "turn"))
        XCTAssertEqual(monitor.recorder.droppedTotal(.pageTurn), 0)
    }

    // MARK: - Helpers

    /// A 9-page book, laid out but not in a window (turns jump without
    /// animation, so each test step is deterministic).
    private func openReader() async throws -> (ReaderSession, ReaderPagerController) {
        let tree = [TreeNode(name: "Book", type: "folder", children: (0..<9).map {
            TreeNode(name: String(format: "p%02d.png", $0), type: "image")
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
        await session.load(viewport: Self.size)
        XCTAssertEqual(session.loadState, .ready)
        controller.view.frame = CGRect(origin: .zero, size: Self.size)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        return (session, controller)
    }

    /// One display frame "now".
    private func tick() {
        let now = CACurrentMediaTime()
        monitor.tick(timestamp: now, targetTimestamp: now + 1.0 / 120)
    }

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

    private static func makePNG() -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let size = CGSize(width: 70, height: 100)
        return UIGraphicsImageRenderer(size: size, format: format).pngData { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
    }
}

/// Which page names the fake server answers yet.
private final class PageGate: @unchecked Sendable {
    private let lock = NSLock()
    private var names: Set<String> = []
    private var all = false

    func isOpen(_ name: String) -> Bool {
        lock.withLock { all || names.contains(name) }
    }

    func open(_ name: String) {
        lock.withLock { _ = names.insert(name) }
    }

    func openAll() {
        lock.withLock { all = true }
    }
}
