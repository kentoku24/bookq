import XCTest

/// The opt-in perf monitor in the running app: launched with
/// `-perfMonitor`, it opens a work, turns pages (taps forward, taps back,
/// then swipes), and reads the HUD's machine-readable summary (`perfHUD`,
/// `PerfReport.compact`).
///
/// In CI (the 3-page fixture) it is a smoke test: the monitor must have
/// measured the open and the turns it was given. It asserts no timing —
/// a shared runner's milliseconds mean nothing. Pointed at a library that
/// looks like manga, the same test is the measurement run; the summary is
/// printed as `PERF_SUMMARY …` and attached to the result:
///
/// ```
/// TEST_RUNNER_BOOKQ_PERF_DRILL='長編' \
/// TEST_RUNNER_BOOKQ_PERF_WORK='長編/第1巻' \
/// TEST_RUNNER_BOOKQ_PERF_TURNS=20 TEST_RUNNER_BOOKQ_PERF_SWIPES=10 \
///   xcodebuild test … -only-testing:BookqUITests/PerfUITests
/// ```
///
/// It goes `TURNS` forward, half of that back, then `SWIPES` forward:
/// keep the total inside the work, or the inputs past its end land on
/// the end card instead of turning.
@MainActor
final class PerfUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
        if let bundleID = Self.setting("BOOKQ_PERF_APP_BUNDLE_ID") {
            // ios-perf-turns.sh builds the resetting measurement variant
            // under its own bundle identifier/container. Launch that app
            // explicitly: a simulator used for ordinary development can
            // have dev.bookq.reader installed beside it.
            app = XCUIApplication(bundleIdentifier: bundleID)
        } else {
            app = XCUIApplication()
        }
        UITestSupport.launch(app, extraArguments: ["-perfMonitor"])
    }

    private static func setting(_ key: String) -> String? {
        let value = ProcessInfo.processInfo.environment[key]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }

    func testReadingIsMeasured() throws {
        let drill = Self.setting("BOOKQ_PERF_DRILL") ?? "Series"
        let work = Self.setting("BOOKQ_PERF_WORK") ?? "Series/vol1"
        let turns = Self.setting("BOOKQ_PERF_TURNS").flatMap(Int.init) ?? 2
        let swipes = Self.setting("BOOKQ_PERF_SWIPES").flatMap(Int.init) ?? 1
        let interval = Self.setting("BOOKQ_PERF_INTERVAL").flatMap(Double.init) ?? 0.4

        let hud = app.staticTexts["perfHUD"]
        app.assertExists(hud, within: 30, "perf HUD missing: -perfMonitor did not start it")

        // Browse → the work: the open is timed from this tap.
        reveal(app.buttons["tile:\(drill)"]).tap()
        reveal(app.buttons["tile:\(work)"]).tap()
        app.assertExists(app.staticTexts["readerCounter"], within: 60, "reader never opened")
        pause(1)

        // Forward with the left zone, back with the right (manga order),
        // then forward again by swiping (finger to the right).
        for _ in 0..<turns {
            tap(atX: 0.15)
            pause(interval)
        }
        for _ in 0..<(turns / 2) {
            tap(atX: 0.85)
            pause(interval)
        }
        let pager = app.descendants(matching: .any).matching(identifier: "readerPager").firstMatch
        for _ in 0..<swipes {
            pager.swipeRight()
            pause(interval)
        }
        // Every input is either a sample or a counted drop; the 3-page
        // fixture's end may swallow a forward input, so ask for one less.
        let expected = turns + turns / 2 + swipes
        func counted(_ summary: String) -> Int {
            let groups = Self.parse(summary)
            return (Int(groups["turn"]?["n"] ?? "") ?? 0) + (Int(groups["turn"]?["drop"] ?? "") ?? 0)
        }
        // The HUD refreshes twice a second and the last spans close on the
        // app's main thread, which a loaded runner can hold up for many
        // seconds: read until the summary has the open and every input (or
        // 20 s pass). The read that ends the wait is the one asserted on.
        var summary = ""
        let deadline = Date().addingTimeInterval(20)
        repeat {
            pause(0.5)
            summary = (hud.value as? String) ?? ""
        } while (Self.parse(summary)["open"]?["n"] != "1" || counted(summary) < max(expected - 1, 1))
            && Date() < deadline
        print("PERF_SUMMARY \(summary)")
        // Where the inputs left the reader (the centre tap shows the
        // chrome; it is not a turn).
        tap(atX: 0.5)
        let counter = app.staticTexts["readerCounter"]
        let page = counter.waitForExistence(timeout: 5) ? counter.label : "?"
        print("PERF_PAGE \(page)")
        XCTContext.runActivity(named: "perf summary") { activity in
            let attachment = XCTAttachment(string: summary + "\npage " + page)
            attachment.lifetime = .keepAlways
            activity.add(attachment)
        }
        let groups = Self.parse(summary)
        XCTAssertEqual(groups["open"]?["n"], "1", "the open was not measured: \(summary)")
        let measured = Int(groups["turn"]?["n"] ?? "") ?? 0
        XCTAssertGreaterThanOrEqual(counted(summary), max(expected - 1, 1),
                                    "turns not measured: \(summary)")
        XCTAssertGreaterThan(measured, 0, "no turn completed: \(summary)")
    }

    /// C10 measurement for `scripts/ios-perf-turns.sh`: three runs of the
    /// deterministic fixture's 長編/第1巻 (24 pages), 21 taps 0.5 s apart
    /// (14 forward, 7 back), then a centre tap to show the counter.
    /// Skipped unless `BOOKQ_PERF_TURN_HITCHES` is set by the script.
    func testTurnHitchesAreMeasured() async throws {
        guard Self.setting("BOOKQ_PERF_TURN_HITCHES") != nil else {
            throw XCTSkip("BOOKQ_PERF_TURN_HITCHES is not set")
        }
        XCUIDevice.shared.orientation = .portrait
        addTeardownBlock { XCUIDevice.shared.orientation = .portrait }
        for run in 1...3 {
            app.terminate()
            try await Server.forget()
            UITestSupport.launch(app, extraArguments: ["-perfMonitor"])

            reveal(app.buttons["tile:長編"]).tap()
            reveal(app.buttons["tile:長編/第1巻"]).tap()
            let counter = app.staticTexts["readerCounter"]
            app.assertExists(counter, within: 60, "reader never opened")
            let opened = Date().addingTimeInterval(15)
            while counter.label != "1 / 24", Date() < opened { pause(0.1) }
            XCTAssertEqual(counter.label, "1 / 24", "opened on \(counter.label)")
            pause(1)

            for _ in 0..<14 {
                tap(atX: 0.15)
                pause(0.5)
            }
            for _ in 0..<7 {
                tap(atX: 0.85)
                pause(0.5)
            }
            tap(atX: 0.5)

            app.assertExists(counter, within: 15, "chrome did not show after the centre tap")
            let hud = app.staticTexts["perfHUD"]
            app.assertExists(hud, within: 30, "perf HUD missing")
            var summary = ""
            let deadline = Date().addingTimeInterval(20)
            repeat {
                summary = (hud.value as? String) ?? ""
                let groups = Self.parse(summary)
                let counted = (Int(groups["turn"]?["n"] ?? "") ?? 0)
                    + (Int(groups["turn"]?["drop"] ?? "") ?? 0)
                if counted >= 21, groups["hitch"]?["turnFrames"] != nil { break }
                pause(0.2)
            } while Date() < deadline
            // The last turn's trailing frames and the HUD refresh.
            pause(1)
            summary = (hud.value as? String) ?? summary
            let line = "PERF_TURNS \(run)|\(counter.label)|\(summary)"
            print(line)
            XCTContext.runActivity(named: "perf turns run \(run)") { activity in
                activity.add(XCTAttachment(string: line))
            }
        }
    }

    /// The grid only holds the cells near the screen: scroll down until
    /// the tile exists and can be tapped.
    private func reveal(_ tile: XCUIElement) -> XCUIElement {
        // The level is up once any of its tiles is (the root waits for the
        // tree); a pushed level may still be sliding in on the first look.
        let anyTile = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH 'tile:'")).firstMatch
        app.assertExists(anyTile, within: 60, "no tiles in the grid")
        for attempt in 0..<12 {
            if tile.waitForExistence(timeout: attempt == 0 ? 10 : 2), tile.isHittable {
                return tile
            }
            app.swipeUp()
        }
        app.assertExists(tile, within: 5, "\(tile) not found in the grid")
        return tile
    }

    private func tap(atX x: CGFloat) {
        app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.5)).tap()
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    /// `metric:key=value,…;…` → [metric: [key: value]].
    private static func parse(_ summary: String) -> [String: [String: String]] {
        var groups: [String: [String: String]] = [:]
        for group in summary.split(separator: ";") {
            let parts = group.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            var fields: [String: String] = [:]
            for field in parts[1].split(separator: ",") {
                let kv = field.split(separator: "=", maxSplits: 1)
                if kv.count == 2 { fields[String(kv[0])] = String(kv[1]) }
            }
            groups[String(parts[0])] = fields
        }
        return groups
    }
}
