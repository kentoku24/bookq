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
        app = XCUIApplication()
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

    /// Frames dropped while pages turn. `scripts/ios-perf-turns.sh` says what
    /// to open and how far to go, and judges the one line printed per run;
    /// without it (CI) there is nothing to measure.
    ///
    /// Every run starts over: nobody has read anything, the work opens on its
    /// first page, `FORWARD` taps on the left edge and `BACK` on the right
    /// follow half a second apart.
    func testFrameDropsWhileTurning() throws {
        guard let runs = Self.setting("BOOKQ_PERF_TURN_RUNS").flatMap(Int.init) else {
            throw XCTSkip("only scripts/ios-perf-turns.sh runs this")
        }
        let work = try XCTUnwrap(Self.setting("BOOKQ_PERF_WORK"))
        let forward = try XCTUnwrap(Self.setting("BOOKQ_PERF_FORWARD").flatMap(Int.init))
        let back = try XCTUnwrap(Self.setting("BOOKQ_PERF_BACK").flatMap(Int.init))
        XCUIDevice.shared.orientation = .portrait
        for _ in 0..<runs {
            app.terminate()
            try fromServer("the server forgets") { try await Server.forget() }
            UITestSupport.launch(app, extraArguments: ["-perfMonitor"])
            // The tiles on the way down: 長編, then 長編/第1巻.
            let levels = work.split(separator: "/")
            for depth in 1...levels.count {
                reveal(app.buttons["tile:" + levels.prefix(depth).joined(separator: "/")]).tap()
            }
            let counter = app.staticTexts["readerCounter"]
            app.assertExists(counter, within: 60, "reader never opened")
            XCTAssertTrue(counter.label.hasPrefix("1 / "), "opened on \(counter.label)")
            pause(2)

            // One at a time: sent together, the taps would arrive faster than
            // asked for (`Fingers`), and a turn would not come to rest.
            let frame = app.frame
            var next = Date()
            for turn in 0..<(forward + back) {
                pause(max(next.timeIntervalSinceNow, 0))
                next = Date().addingTimeInterval(0.5)
                let edge = CGPoint(x: frame.width * (turn < forward ? 0.1 : 0.9),
                                   y: frame.height / 2)
                try Fingers(touches: [.init(from: edge, to: nil, down: 0, up: 0.04)]).perform()
            }

            // The HUD follows the last landing within half a second.
            pause(2)
            let groups = Self.parse((app.staticTexts["perfHUD"].value as? String) ?? "")
            func field(_ metric: String, _ key: String) -> String { groups[metric]?[key] ?? "-" }
            tap(atX: 0.5)
            let page = counter.waitForExistence(timeout: 10) ? counter.label : "-"
            print("PERF_TURNS n=\(field("turn", "n")) drop=\(field("turn", "drop"))"
                  + " turning=\(field("hitch", "turning"))"
                  + " turnFrames=\(field("hitch", "turnFrames")) page=\(page)")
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
