import BookqCore
import SwiftUI
import UIKit
import XCTest
@testable import Bookq

/// Losing the line and coming back: what the two devices show meanwhile,
/// what they may send, and when the pair is over.
@MainActor
final class PairReconnectTests: XCTestCase {
    private var bench: PairBench!
    private var exchange: PairExchange { bench.exchange }
    private var pair: PairStore { bench.pair }
    private var model: AppModel { bench.model }

    override func setUp() async throws {
        StubURLProtocol.reset()
        PairBench.stubHTTP()
        bench = await PairBench.open()
    }

    override func tearDown() async throws {
        bench.tearDown()
        bench = nil
    }

    private func startOver() async {
        bench.tearDown()
        PairBench.stubHTTP()
        bench = await PairBench.open()
    }

    // MARK: The follower's black screen

    private enum Loss: CaseIterable { case ownLine, leaderSuspended, leaderOffline }

    func testTheFollowerGoesDarkAndComesBack() async throws {
        for loss in Loss.allCases {
            await startOver()
            try await bench.startReading(as: .follower)
            XCTAssertFalse(pair.isBlackedOut, "\(loss)")
            XCTAssertNotEqual(model.pairScreen.controls, [], "\(loss)")

            switch loss {
            case .ownLine: await exchange.cut()
            case .leaderSuspended:
                await exchange.state(.paused, side: .left, leader: "suspended")
            case .leaderOffline:
                await exchange.state(.paused, side: .left, leader: "offline")
            }
            let isDark = await eventually { self.pair.isBlackedOut }
            XCTAssertTrue(isDark, "\(loss)")
            XCTAssertEqual(bench.clock.now, 0, "\(loss): dark at once")
            XCTAssertEqual(model.pairScreen.content, .nothing, "\(loss)")
            XCTAssertEqual(model.pairScreen.texts, [], "\(loss)")
            XCTAssertEqual(model.pairScreen.controls, [], "\(loss)")
            XCTAssertTrue(model.showsPairedReader, "\(loss)")

            if loss == .ownLine {
                await bench.pass(1)
                try await bench.acceptResume(spread: "s1")
            } else {
                await exchange.state(.reading, spread: "s1", side: .left)
            }
            let isBack = await eventually {
                !self.pair.isBlackedOut && self.pair.projection?.ref?.name == "p3.png"
            }
            XCTAssertTrue(isBack, "\(loss)")
            guard case .page(let shown) = model.pairScreen.content else {
                XCTFail("\(loss): no page"); continue
            }
            XCTAssertEqual(shown.spreadIndex, 1, "\(loss)")
            XCTAssertEqual(shown.ref?.name, "p3.png", "\(loss)")
        }
    }

    func testADarkScreenTakesNoInput() async throws {
        try await bench.startReading(as: .follower)
        let window = bench.show()
        // The page and its controls are there first.
        let hasPage = await eventually {
            self.bench.has(UIScrollView.self) && self.bench.has(UISlider.self)
        }
        XCTAssertTrue(hasPage)

        await bench.cut()
        let points = [CGPoint(x: 195, y: 422), CGPoint(x: 5, y: 422),
                      CGPoint(x: 385, y: 422), CGPoint(x: 370, y: 40)]
        let isCovered = await eventually {
            window.layoutIfNeeded()
            return points.allSatisfy {
                window.hitTest($0, with: nil) is PairBlackout.Surface
            }
        }
        XCTAssertTrue(isCovered)
        XCTAssertFalse(bench.has(UIScrollView.self), "the page is still there")
        XCTAssertFalse(bench.has(UISlider.self), "the controls are still there")
        XCTAssertFalse(bench.chromeIsVisible, "the buttons are still there")
        let elements = SpokenElement.all(in: window)
        XCTAssertEqual(elements.map(\.identifier), ["pairBlackout"])
        XCTAssertEqual(elements.first?.label, "ペアの接続が切れています")

        let before = exchange.heard.filter { $0.type != "CLOSED" }.count
        bench.tryEveryMove()
        model.suppressPairedReader()
        await settle()
        XCTAssertEqual(exchange.heard.filter { $0.type != "CLOSED" }.count, before)
        XCTAssertTrue(model.showsPairedReader)
        XCTAssertTrue(pair.isBlackedOut)

        // The same on a line that stands, with the leader away.
        await bench.pass(1)
        try await bench.acceptResume()
        let isLit = await eventually { !self.pair.isBlackedOut }
        XCTAssertTrue(isLit)
        await exchange.state(.paused, side: .left, leader: "suspended")
        let isDark = await eventually { self.pair.isBlackedOut }
        XCTAssertTrue(isDark)
        bench.tryEveryMove()
        model.suppressPairedReader()
        await settle()
        XCTAssertEqual(bench.moves, [])
        XCTAssertTrue(model.showsPairedReader)
    }

    func testTheFollowersShelfStaysLit() async throws {
        // On the shelf.
        try await bench.startReading(as: .follower)
        model.suppressPairedReader()
        XCTAssertFalse(model.showsPairedReader)
        await bench.cut()
        XCTAssertFalse(pair.isBlackedOut)
        XCTAssertFalse(model.showsPairedReader)
        XCTAssertNil(model.openReader)

        // In a book of their own.
        await startOver()
        try await bench.startReading(as: .follower)
        model.openWork("Other")
        XCTAssertEqual(model.openReader, .solo(path: "Other", fromStart: false))
        await bench.cut()
        XCTAssertFalse(pair.isBlackedOut)
        XCTAssertEqual(model.openReader, .solo(path: "Other", fromStart: false))
    }

    /// The leader has gone on to another work, which waits behind the
    /// follower's own book, and is gone when that book is closed.
    func testClosingOnesOwnBookDoesNotLeadIntoTheBlack() async throws {
        let next = PairExchange.Book(folder: "作品B/第1話", epoch: 2)
        for isByHand in [true, false] {
            for ownLine in [true, false] {
                let what = "by hand \(isByHand), own line \(ownLine)"
                await startOver()
                try await bench.startReading(as: .follower)
                model.suppressPairedReader()
                model.openWork("Other")
                await bench.share(next)
                let isWaiting = await eventually { self.model.showsPairedReader }
                XCTAssertTrue(isWaiting, what)
                XCTAssertEqual(model.openReader, .solo(path: "Other", fromStart: false), what)
                if ownLine {
                    await bench.cut()
                } else {
                    await exchange.state(.paused, next, side: .left, leader: "suspended")
                    let isAway = await eventually { !self.pair.leaderIsHere }
                    XCTAssertTrue(isAway, what)
                }

                if isByHand {
                    model.closeSoloReader()
                } else {
                    model.visibility.testApply(owner: "a@x.jp", revision: 5, roots: ["Other"])
                    model.closeWhatIsHidden()
                }
                XCTAssertNil(model.openReader, what)
                XCTAssertFalse(pair.isBlackedOut, what)
                XCTAssertFalse(model.showsPairedReader, what)
                XCTAssertFalse(model.canReenterPairedReader, what)

                // Nobody has closed the new work, so it comes up.
                if ownLine {
                    await bench.pass(1)
                    try await bench.acceptResume(.reading, next)
                } else {
                    await exchange.state(.reading, next, side: .left)
                }
                let isUp = await eventually { self.model.showsPairedReader }
                XCTAssertTrue(isUp, what)
                XCTAssertFalse(pair.isBlackedOut, what)
                // From there a cut is black.
                await exchange.state(.paused, next, side: .left, leader: "suspended")
                let isDark = await eventually { self.pair.isBlackedOut }
                XCTAssertTrue(isDark, what)
            }
        }
    }

    /// On the shelf, or just started: a cut pair does not take the screen.
    func testACutPairDoesNotComeUpBlack() async throws {
        let next = PairExchange.Book(folder: "作品B/第1話", epoch: 2)
        for isLaunch in [true, false] {
            await startOver()
            try await bench.startReading(as: .follower)
            if isLaunch {
                await bench.relaunch()
            } else {
                model.suppressPairedReader()
                await bench.cut()
                await bench.pass(1)
            }
            await exchange.accept(try await exchange.next("RESUME"), PairExchange.seat(.follower))
            await exchange.state(.paused, next, side: .left, leader: "offline")
            await exchange.table(next)
            let isLive = await eventually { self.pair.isLive && self.pair.hasBook }
            XCTAssertTrue(isLive, "launch \(isLaunch)")
            XCTAssertFalse(pair.isBlackedOut, "launch \(isLaunch)")
            XCTAssertFalse(model.showsPairedReader, "launch \(isLaunch)")
            XCTAssertEqual(model.pairBannerText, "ペア中: 相手が離席中", "launch \(isLaunch)")
            await exchange.state(.reading, next, side: .left)
            let isUp = await eventually { self.model.showsPairedReader }
            XCTAssertTrue(isUp, "launch \(isLaunch)")
        }
    }

    /// The shelf's pair row must not lead into the black.
    func testThePairRowDoesNotLeadIntoTheBlack() async throws {
        for ownLine in [true, false] {
            await startOver()
            try await bench.startReading(as: .follower)
            model.suppressPairedReader()
            XCTAssertTrue(model.canReenterPairedReader, "own line \(ownLine)")
            if ownLine {
                await bench.cut()
            } else {
                await exchange.state(.paused, side: .left, leader: "suspended")
                let isAway = await eventually { !self.pair.leaderIsHere }
                XCTAssertTrue(isAway)
            }
            XCTAssertFalse(model.canReenterPairedReader, "own line \(ownLine)")
            model.reenterPairedReader()
            XCTAssertFalse(model.showsPairedReader, "own line \(ownLine)")

            if ownLine {
                await bench.pass(1)
                try await bench.acceptResume()
            } else {
                await exchange.state(.reading, side: .left)
            }
            let isUsable = await eventually { self.model.canReenterPairedReader }
            XCTAssertTrue(isUsable, "own line \(ownLine)")
            model.reenterPairedReader()
            XCTAssertTrue(model.showsPairedReader, "own line \(ownLine)")
            XCTAssertFalse(pair.isBlackedOut, "own line \(ownLine)")
        }
    }

    // MARK: Five minutes

    func testTheLeaderKeepsThePageForFiveMinutes() async throws {
        try await bench.startReading(as: .leader)
        exchange.isDown = true
        await bench.cut()

        var tries = exchange.lines.count
        for (step, second) in [(1.0, 1.0), (9, 10), (289, 299)] {
            await bench.pass(step)
            XCTAssertEqual(pair.projection?.ref?.name, "p1.png", "\(second) s")
            XCTAssertTrue(model.showsPairedReader, "\(second) s")
            XCTAssertTrue(pair.isReconnecting, "\(second) s")
            XCTAssertGreaterThan(exchange.lines.count, tries, "\(second) s: still trying")
            tries = exchange.lines.count
        }
        XCTAssertNotNil(bench.savedSeat)

        await bench.pass(1)
        XCTAssertEqual(pair.status, .ended(reason: "resume_expired"))
        XCTAssertNil(pair.projection)
        XCTAssertNil(bench.savedSeat)
        XCTAssertFalse(model.showsPairedReader)
        XCTAssertEqual(model.notice, "再接続の期限が切れました")
    }

    func testTheDarkScreenEndsWithThePair() async throws {
        try await bench.startReading(as: .follower)
        exchange.isDown = true
        await bench.cut()
        await bench.pass(299.5)
        XCTAssertTrue(pair.isBlackedOut)
        await bench.pass(0.5)
        XCTAssertFalse(pair.isBlackedOut)
        XCTAssertFalse(model.showsPairedReader)
        XCTAssertEqual(pair.status, .ended(reason: "resume_expired"))
        XCTAssertEqual(model.notice, "再接続の期限が切れました")

        await startOver()
        try await bench.startReading(as: .follower)
        await exchange.state(.paused, side: .left, leader: "offline")
        let isDark = await eventually { self.pair.isBlackedOut }
        XCTAssertTrue(isDark)
        await exchange.say(["type": "END", "reason": "resume_expired"])
        let isOver = await eventually { self.pair.status == .ended(reason: "resume_expired") }
        XCTAssertTrue(isOver)
        XCTAssertFalse(pair.isBlackedOut)
        XCTAssertFalse(model.showsPairedReader)
        XCTAssertEqual(model.notice, "再接続の期限が切れました")
    }

    func testTheFiveMinutesGoOnWhileTheDeviceSleeps() async throws {
        for role in [PairRole.leader, .follower] {
            await startOver()
            try await bench.startReading(as: role)
            exchange.isDown = true
            await bench.cut()
            await bench.pass(10)
            model.appPhaseChanged(.background)
            bench.sleep.seconds = 190
            model.appPhaseChanged(.active)
            await bench.pass(99.5)
            XCTAssertTrue(pair.isReconnecting, "\(role)")
            await bench.pass(0.5)
            XCTAssertEqual(pair.status, .ended(reason: "resume_expired"), "\(role)")
            XCTAssertNil(bench.savedSeat, "\(role)")
            XCTAssertFalse(model.showsPairedReader, "\(role)")
            XCTAssertEqual(model.notice, "再接続の期限が切れました", "\(role)")
        }
    }

    // MARK: A leader who stays away on a line that stands

    private func leaderGoes(_ status: String, spread: String = "s0") async {
        await exchange.state(status == "active" ? .reading : .paused, spread: spread,
                             side: .left, leader: status)
        let isSeen = await eventually { self.pair.leaderIsHere == (status == "active") }
        XCTAssertTrue(isSeen)
    }

    private func assertGivenUp(_ what: String, file: StaticString = #filePath,
                               line: UInt = #line) async {
        XCTAssertEqual(pair.status, .ended(reason: "resume_expired"), what, file: file, line: line)
        XCTAssertFalse(pair.isBlackedOut, what, file: file, line: line)
        XCTAssertFalse(model.showsPairedReader, what, file: file, line: line)
        XCTAssertNil(bench.savedSeat, what, file: file, line: line)
        XCTAssertEqual(model.notice, "再接続の期限が切れました", what, file: file, line: line)
        let isSaid = await eventually { self.exchange.heard.last?.type == "CLOSED" }
        XCTAssertTrue(isSaid, what, file: file, line: line)
        XCTAssertEqual(exchange.heard("LEAVE").count, 1, what, file: file, line: line)
    }

    private enum Place: CaseIterable { case sharedReader, shelf, ownBook }

    func testAFollowerGivesUpALeaderWhoStaysAway() async throws {
        for place in Place.allCases {
            await startOver()
            try await bench.startReading(as: .follower)
            switch place {
            case .sharedReader: break
            case .shelf: model.suppressPairedReader()
            case .ownBook: model.openWork("Other")
            }
            await leaderGoes("suspended")
            XCTAssertEqual(pair.isBlackedOut, place == .sharedReader)
            await bench.passOnLine(299.5)
            XCTAssertTrue(pair.isLive, "\(place)")
            XCTAssertEqual(pair.isBlackedOut, place == .sharedReader)
            XCTAssertEqual(exchange.heard("LEAVE").count, 0, "\(place)")
            await bench.pass(0.5)
            await assertGivenUp("\(place)")
            XCTAssertEqual(model.openReader,
                           place == .ownBook ? .solo(path: "Other", fromStart: false) : nil)
        }
    }

    func testTheCountBeginsAnewWhenTheLeaderReturns() async throws {
        try await bench.startReading(as: .follower)
        await leaderGoes("suspended")
        await bench.passOnLine(200)
        await leaderGoes("active", spread: "s1")
        XCTAssertFalse(pair.isBlackedOut)
        await bench.passOnLine(200)
        XCTAssertTrue(pair.isLive)
        await leaderGoes("suspended")
        await bench.passOnLine(299.5)
        XCTAssertTrue(pair.isBlackedOut)
        XCTAssertTrue(pair.isLive)
        await bench.pass(0.5)
        await assertGivenUp("away again")
    }

    func testTheLeadersAbsenceIsCountedWhileTheDeviceSleeps() async throws {
        // Too short for the line to have broken.
        try await bench.startReading(as: .follower)
        await leaderGoes("suspended")
        await bench.passOnLine(290)
        await bench.ping()
        model.appPhaseChanged(.background)
        bench.sleep.seconds = 10
        model.appPhaseChanged(.active)
        await assertGivenUp("10 s")

        // The line broke, and the leader is still away on the next one.
        await startOver()
        try await bench.startReading(as: .follower)
        await leaderGoes("suspended")
        await bench.passOnLine(10)
        model.appPhaseChanged(.background)
        bench.sleep.seconds = 190
        model.appPhaseChanged(.active)
        await exchange.accept(try await exchange.next("RESUME"), PairExchange.seat(.follower))
        await leaderGoes("suspended")
        let isLive = await eventually { self.pair.isLive }
        XCTAssertTrue(isLive)
        await bench.passOnLine(99.5)
        XCTAssertTrue(pair.isLive)
        await bench.pass(0.5)
        await assertGivenUp("190 s")
    }

    /// The leader was back while this device had no line. Nobody knows since
    /// when they are away again, so the count begins with the new line.
    func testALeaderWhoWasBackMeanwhileIsCountedAnew() async throws {
        try await bench.startReading(as: .follower)
        await leaderGoes("suspended")
        await bench.passOnLine(200)
        await bench.cut()
        await bench.pass(1)
        // This device goes, the leader comes back, and leaves.
        exchange.goOnUnheard(states: 3)
        await exchange.accept(try await exchange.next("RESUME"), PairExchange.seat(.follower))
        await leaderGoes("suspended")
        let isLive = await eventually { self.pair.isLive }
        XCTAssertTrue(isLive)
        await bench.passOnLine(299.5)
        XCTAssertTrue(pair.isLive)
        XCTAssertTrue(pair.isBlackedOut)
        await bench.pass(0.5)
        await assertGivenUp("anew")
    }

    /// A device that is looked at now and then finds the leader away each
    /// time. That must not put the end off.
    func testLookingInDoesNotPutTheEndOff() async throws {
        try await bench.startReading(as: .follower)
        await leaderGoes("suspended")
        for _ in 1...3 {
            model.appPhaseChanged(.background)
            bench.sleep.seconds += 90
            model.appPhaseChanged(.active)
            // The answer to its own "suspended", and the loss of its line.
            exchange.goOnUnheard(states: 2)
            await exchange.accept(try await exchange.next("RESUME"), PairExchange.seat(.follower))
            await leaderGoes("suspended")
            let isLive = await eventually { self.pair.isLive }
            XCTAssertTrue(isLive)
        }
        await bench.passOnLine(29.5)
        XCTAssertTrue(pair.isLive)
        await bench.pass(0.5)
        await assertGivenUp("300 s in all")
    }

    /// The end is said where the follower is: over their own book.
    func testTheEndIsSaidOverOnesOwnBook() async throws {
        try await bench.startReading(as: .follower)
        model.openWork("Other")
        let reader = ReaderSession(path: "Other", deps: .init(model: model), prefs: .shared)
        defer { reader.close() }
        await leaderGoes("suspended")
        await bench.passOnLine(299.5)
        XCTAssertNil(reader.chapterBanner)
        await bench.pass(0.5)
        XCTAssertEqual(reader.chapterBanner, "再接続の期限が切れました")
        // As long as the toast on the shelf, not as a chapter's name.
        await settle(2)
        XCTAssertEqual(reader.chapterBanner, "再接続の期限が切れました")
        let isGone = await eventually { reader.chapterBanner == nil }
        XCTAssertTrue(isGone)
    }

    /// The leader keeps the pair, and waits with a new code.
    func testALeaderNeverGivesUpAFollower() async throws {
        try await bench.startReading(as: .leader)
        await exchange.state(.paused, follower: "suspended")
        let isPaused = await eventually { self.pair.phase == .paused }
        XCTAssertTrue(isPaused)
        await bench.passOnLine(400)
        XCTAssertTrue(pair.isLive)
        XCTAssertEqual(exchange.heard("LEAVE").count, 0)
    }

    // MARK: Leaving the app

    func testALeaderWhoClosesTheAppIsDisconnected() async throws {
        for isOnShelf in [false, true] {
            await startOver()
            try await bench.startReading(as: .leader)
            if isOnShelf {
                model.suppressPairedReader()
                await exchange.state(.selecting)
                _ = await eventually { self.pair.phase == .selecting }
            }
            await settle(0.05)
            var said = exchange.activities.count

            model.appPhaseChanged(.inactive)
            model.appPhaseChanged(.active)
            await settle()
            XCTAssertEqual(exchange.activities.count, said, "shelf \(isOnShelf)")

            model.appPhaseChanged(.inactive)
            model.appPhaseChanged(.background)
            let isSaid = await eventually { self.exchange.activities.count > said }
            XCTAssertTrue(isSaid)
            await settle()
            XCTAssertEqual(Array(exchange.activities.dropFirst(said)), ["suspended"],
                           "shelf \(isOnShelf)")
            said = exchange.activities.count

            await bench.cut()
            let lines = exchange.lines.count
            await bench.pass(100)
            XCTAssertEqual(exchange.lines.count, lines, "shelf \(isOnShelf): not while away")

            model.appPhaseChanged(.active)
            await assertResumesOnce("shelf \(isOnShelf)")
            try await bench.acceptResume()
            let isBack = await eventually { self.pair.isLive }
            XCTAssertTrue(isBack)
            XCTAssertEqual(pair.role, .leader)
            XCTAssertEqual(exchange.heard("RESUME")[0].frame["sessionId"] as? String, "s1")
            // The server forgot that the leader was choosing.
            await settle()
            XCTAssertEqual(Array(exchange.activities.dropFirst(said)),
                           isOnShelf ? ["selecting"] : [], "shelf \(isOnShelf)")
            if isOnShelf {
                XCTAssertEqual(exchange.heard("SET_ACTIVITY").last?.line,
                               exchange.heard("RESUME")[0].line)
            }
            XCTAssertEqual(exchange.heard("RESUME").count, 1, "shelf \(isOnShelf)")
        }

        // The device slept, and nobody was told that the line is gone.
        await startOver()
        try await bench.startReading(as: .leader)
        model.appPhaseChanged(.background)
        bench.sleep.seconds = 100
        model.appPhaseChanged(.active)
        await assertResumesOnce("after a sleep")
        XCTAssertEqual(pair.role, .leader)

        // Too late.
        await startOver()
        try await bench.startReading(as: .leader)
        model.appPhaseChanged(.background)
        await bench.cut()
        bench.sleep.seconds = 300
        model.appPhaseChanged(.active)
        XCTAssertEqual(pair.status, .ended(reason: "resume_expired"))
        await bench.pass(1)
        await settle()
        XCTAssertEqual(exchange.heard("RESUME").count, 0)
    }

    @Observable
    final class WindowPhase { var value = ScenePhase.active }

    /// A window as `BookqApp` makes them, told of its own phase.
    private struct AppWindow: View {
        let phase: WindowPhase
        let model: AppModel

        var body: some View {
            RootView()
                .environmentObject(model)
                .environmentObject(model.progress)
                .environment(model.offline)
                .environmentObject(model.visibility)
                .environmentObject(model.search)
                .environmentObject(model.pair)
                .environmentObject(model.external)
                .environmentObject(model.online)
                .environment(\.scenePhase, phase.value)
        }
    }

    /// Two windows on an iPad. Whoever puts one away still reads in the
    /// other.
    func testPuttingOneOfTwoWindowsAwayIsNotLeaving() async throws {
        for role in [PairRole.leader, .follower] {
            await startOver()
            try await bench.startReading(as: role)
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }.first)
            let phases = [WindowPhase(), WindowPhase()]
            let windows = phases.map { phase in
                let window = UIWindow(windowScene: scene)
                window.rootViewController = UIHostingController(
                    rootView: AppWindow(phase: phase, model: model))
                window.isHidden = false
                return window
            }
            defer { windows.forEach { $0.isHidden = true } }
            await settle()

            phases[0].value = .background
            await settle()
            XCTAssertEqual(exchange.activities, [], "\(role)")
            XCTAssertNil(bench.savedSeat?.lostAt, "\(role)")
            await bench.cut()
            await bench.pass(1)
            try await bench.acceptResume()
            let isLive = await eventually { self.pair.isLive }
            XCTAssertTrue(isLive, "\(role)")
            await settle()
            XCTAssertEqual(exchange.heard("RESUME").count, 1, "\(role)")
            XCTAssertEqual(exchange.activities, [], "\(role)")

            // The other one as well: now the app is away.
            phases[1].value = .background
            model.appPhaseChanged(.background)
            let isSaid = await eventually { self.exchange.activities == ["suspended"] }
            XCTAssertTrue(isSaid, "\(role)")
            await bench.cut()
            let lines = exchange.lines.count
            await bench.pass(100)
            XCTAssertEqual(exchange.lines.count, lines, "\(role): not while away")

            // One comes back, and with it the app.
            let renewals = Self.renewals
            phases[0].value = .active
            model.appPhaseChanged(.active)
            try await bench.acceptResume()
            let isBack = await eventually { self.pair.isLive }
            XCTAssertTrue(isBack, "\(role)")
            await settle()
            XCTAssertEqual(exchange.heard("RESUME").count, 2, "\(role)")
            XCTAssertEqual(exchange.activities, ["suspended"], "\(role)")
            XCTAssertGreaterThan(Self.renewals, renewals, "\(role): the window was not heard")
        }
    }

    /// Each window that comes to the front has the sign-in renewed.
    private static var renewals: Int {
        StubURLProtocol.requests.filter { $0.request.url?.path == "/api/v1/auth/token" }.count
    }

    /// The seat is saved with the time its 300 s count from, and with none
    /// while it is in use.
    func testTheSavedSeatKnowsSinceWhen() async throws {
        try await bench.startReading(as: .leader)
        XCTAssertNotNil(bench.savedSeat)
        XCTAssertNil(bench.savedSeat?.lostAt)

        await bench.passOnLine(5)
        model.appPhaseChanged(.background)
        XCTAssertEqual(try XCTUnwrap(bench.savedSeat?.lostAt), 5, accuracy: 0.01)
        model.appPhaseChanged(.active)
        XCTAssertNotNil(bench.savedSeat)
        XCTAssertNil(bench.savedSeat?.lostAt, "back on screen")

        await bench.passOnLine(5)
        await bench.cut()
        XCTAssertEqual(try XCTUnwrap(bench.savedSeat?.lostAt), 10, accuracy: 0.01)
        await bench.pass(1)
        try await bench.acceptResume()
        let isBack = await eventually { self.pair.isLive }
        XCTAssertTrue(isBack)
        XCTAssertNotNil(bench.savedSeat)
        XCTAssertNil(bench.savedSeat?.lostAt, "back on the line")
    }

    /// Nobody noted when the app went, so the seat is tried however long the
    /// pair has been read.
    func testACrashKeepsTheSeat() async throws {
        try await bench.startReading(as: .leader)
        await bench.passOnLine(400)
        await bench.relaunch(afterACrash: true)
        await assertResumesOnce("after a crash")
        try await bench.acceptResume()
        let isBack = await eventually { self.model.showsPairedReader && self.pair.isLive }
        XCTAssertTrue(isBack)
        XCTAssertEqual(pair.role, .leader)
    }

    /// One RESUME goes out, and no other follows while it is not answered.
    private func assertResumesOnce(_ what: String, file: StaticString = #filePath,
                                   line: UInt = #line) async {
        let isAsked = await eventually { !self.exchange.heard("RESUME").isEmpty }
        XCTAssertTrue(isAsked, what, file: file, line: line)
        await bench.pass(1)
        await settle()
        XCTAssertEqual(exchange.heard("RESUME").count, 1, what, file: file, line: line)
    }

    // MARK: Starting the app without the server

    private func launchWithoutTheServer() async {
        StubURLProtocol.failWith = .notConnectedToInternet
        exchange.isDown = true
        let lines = exchange.lines.count
        await bench.relaunch()
        XCTAssertEqual(model.phase, .ready)
        XCTAssertNotNil(model.bootError, "the server must not have answered")
        await settle()
        XCTAssertEqual(exchange.lines.count, lines)
        XCTAssertEqual(exchange.heard("RESUME").count, 0)
    }

    /// As the shell does it whenever the server is found.
    private func theServerIsBack() {
        StubURLProtocol.failWith = nil
        model.online.reportSuccess()
        model.onlineRecovered()
    }

    func testALaunchWithoutTheServerGoesBackOnceItIsFound() async throws {
        for role in [PairRole.leader, .follower] {
            await startOver()
            try await bench.startReading(as: role)
            await launchWithoutTheServer()
            await bench.pass(100)

            exchange.isDown = false
            theServerIsBack()
            theServerIsBack()
            await assertResumesOnce("\(role)")
            let resume = try XCTUnwrap(exchange.heard("RESUME").first)
            XCTAssertEqual(resume.frame["sessionId"] as? String, "s1", "\(role)")
            XCTAssertEqual(resume.payload["memberId"] as? String,
                           role == .leader ? "m1" : "m2", "\(role)")
            try await bench.acceptResume()
            let isBack = await eventually { self.pair.projection?.ref?.name == "p1.png" }
            XCTAssertTrue(isBack, "\(role)")
            XCTAssertEqual(pair.role, role)
            XCTAssertTrue(model.showsPairedReader, "\(role)")

            // Neither the next time nor the next probe takes it up again.
            theServerIsBack()
            await model.boot()
            await settle()
            XCTAssertEqual(exchange.heard("RESUME").count, 1, "\(role)")
            XCTAssertTrue(pair.isLive, "\(role)")
        }
    }

    /// The 300 s count from when the app was closed, or the line was lost.
    func testASeatThatRanOutIsNotTakenUp() async throws {
        for wasCutBefore in [false, true] {
            await startOver()
            try await bench.startReading(as: .leader)
            if wasCutBefore {
                exchange.isDown = true
                await bench.cut()
                await bench.pass(50)
            }
            await launchWithoutTheServer()
            XCTAssertNotNil(bench.savedSeat)
            bench.sleep.seconds = wasCutBefore ? 250 : 300
            exchange.isDown = false
            theServerIsBack()
            await bench.pass(1)
            await settle()
            XCTAssertEqual(exchange.heard("RESUME").count, 0, "cut before \(wasCutBefore)")
            XCTAssertNil(bench.savedSeat, "cut before \(wasCutBefore)")
            XCTAssertEqual(pair.status, .idle, "cut before \(wasCutBefore)")
            XCTAssertNil(model.notice, "cut before \(wasCutBefore)")
        }

        // It runs out while the line is being taken up.
        await startOver()
        try await bench.startReading(as: .leader)
        await launchWithoutTheServer()
        await bench.pass(100)
        theServerIsBack()
        await bench.pass(199.5)
        XCTAssertTrue(pair.isReconnecting)
        await bench.pass(0.5)
        XCTAssertEqual(pair.status, .ended(reason: "resume_expired"))
        XCTAssertNil(bench.savedSeat)
        // The shelf said so far that the line was being taken up again.
        XCTAssertEqual(model.notice, "再接続の期限が切れました")
    }

    /// Nobody reads in the background: the seat is taken up in front, if it
    /// is still good by then.
    func testASeatIsNotTakenUpInTheBackground() async throws {
        for isTooLate in [false, true] {
            await startOver()
            try await bench.startReading(as: .follower)
            await launchWithoutTheServer()
            model.appPhaseChanged(.background)
            exchange.isDown = false
            let lines = exchange.lines.count
            theServerIsBack()
            await bench.pass(isTooLate ? 300 : 100)
            await settle()
            XCTAssertEqual(exchange.lines.count, lines, "too late \(isTooLate)")
            XCTAssertNotNil(bench.savedSeat, "too late \(isTooLate)")

            model.appPhaseChanged(.active)
            if isTooLate {
                await bench.pass(1)
                await settle()
                XCTAssertEqual(exchange.lines.count, lines)
                XCTAssertNil(bench.savedSeat)
                XCTAssertNil(model.notice)
            } else {
                await assertResumesOnce("in front")
            }
        }
    }

    /// The server lets the seat of the last launch go 300 s after that one
    /// ended, not after the user left the pair.
    func testLeavingAfterALaunchCountsFromTheLastOne() async throws {
        try await bench.startReading(as: .follower)
        await launchWithoutTheServer()
        await bench.pass(200)
        pair.leave()
        XCTAssertNil(bench.savedSeat)
        await bench.pass(90)
        let near = exchange.lines.count
        await bench.pass(10)
        let last = exchange.lines.count
        XCTAssertGreaterThan(last, near, "until the 300th second")
        await bench.pass(100)
        XCTAssertEqual(exchange.lines.count, last)
    }

    /// Picked before the server said that the pair of the last launch is no
    /// more: the reader opens it alone, and is told nothing.
    func testAPickOpensAloneWhenThePairIsGone() async throws {
        for isRefused in [true, false] {
            await startOver()
            try await bench.startReading(as: .leader)
            await bench.relaunch()
            model.online.reportSuccess()
            let resume = try await exchange.next("RESUME")
            XCTAssertTrue(pair.isReconnecting)
            model.openWork("Other")
            await settle()
            XCTAssertNil(model.openReader)
            if isRefused {
                await exchange.refuse(resume, "bad_resume")
            } else {
                await exchange.accept(resume, PairExchange.seat(.leader))
                await exchange.state(.waiting, nil, follower: nil)
            }
            let isOpen = await eventually {
                self.model.openReader == .solo(path: "Other", fromStart: false)
            }
            XCTAssertTrue(isOpen, "refused \(isRefused)")
            XCTAssertNil(model.notice, "refused \(isRefused)")
            XCTAssertEqual(exchange.opened, [], "refused \(isRefused)")
        }

        // Too long ago: a book must not come up out of nowhere.
        await startOver()
        try await bench.startReading(as: .leader)
        await bench.relaunch()
        model.online.reportSuccess()
        let resume = try await exchange.next("RESUME")
        model.openWork("Other")
        bench.sleep.seconds = 10
        await exchange.refuse(resume, "bad_resume")
        let isOver = await eventually { self.pair.status == .ended(reason: "session_lost") }
        XCTAssertTrue(isOver)
        await settle()
        XCTAssertNil(model.openReader)
        XCTAssertEqual(model.notice, "ペアをつなぎ直しています。つながってから選んでください")
    }

    // MARK: A sign-in that ran out

    /// The server turns the line down until the sign-in is a fresh one.
    func testARefusedSignInIsRenewed() async throws {
        let old = PairBench.token("a@x.jp"), new = PairBench.token("a@x.jp", serial: 2)
        try await bench.startReading(as: .leader)
        let png = PairBench.pagePNG
        StubURLProtocol.handler = { request in
            guard request.url?.path == "/api/v1/auth/token" else {
                return PairBench.answer(request, hidden: [], page: 200, png: png)
            }
            return StubURLProtocol.json(["access_token": new, "token_type": "Bearer",
                                         "expires_in": 3600, "refresh_token": "r2"])
        }
        exchange.refusedToken = old
        await bench.cut()
        let lines = exchange.lines.count
        await bench.pass(1)
        XCTAssertEqual(exchange.lines.count, lines + 1)
        let refused = await exchange.lines[lines].token
        XCTAssertEqual(refused, old)
        let isRenewed = await eventually { self.model.auth.token == new }
        XCTAssertTrue(isRenewed)
        XCTAssertEqual(StubURLProtocol.hits(path: "api/v1/auth/token"), 1)

        await bench.pass(2)
        try await bench.acceptResume()
        let isBack = await eventually { self.pair.isLive }
        XCTAssertTrue(isBack)
        let taken = await exchange.lines.last?.token
        XCTAssertEqual(taken, new)
        XCTAssertEqual(exchange.lines.count, lines + 2)
    }

    // MARK: Coming back

    func testTheSamePairGoesOnAfterResume() async throws {
        try await bench.startReading(as: .leader)
        await bench.cut()
        await bench.pass(3)
        try await bench.acceptResume(spread: "s1")
        let isBack = await eventually { self.pair.projection?.ref?.name == "p3.png" }
        XCTAssertTrue(isBack)
        XCTAssertTrue(pair.isLive)

        XCTAssertTrue(pair.turn(delta: -1, crossChapter: true, fromChapter: nil))
        let isTurned = await eventually { self.bench.moves == ["TURN"] }
        XCTAssertTrue(isTurned)
        await settle()
        XCTAssertEqual(bench.moves, ["TURN"])
        XCTAssertEqual(exchange.heard("TURN")[0].payload["delta"] as? Int, -1)
    }

    func testReconnectingIsSaidOnBothScreens() async throws {
        try await bench.startReading(as: .leader)
        XCTAssertEqual(model.pairScreen.texts, [])
        exchange.isDown = true
        await bench.cut()
        XCTAssertEqual(bench.clock.now, 0)
        XCTAssertEqual(model.pairScreen.texts, ["つなぎ直しています…"])
        XCTAssertEqual(model.pairBannerText, "ペア中: つなぎ直しています…")
        await bench.pass(292)
        exchange.isDown = false
        await bench.pass(7)
        XCTAssertEqual(bench.clock.now, 299, accuracy: 0.01)
        XCTAssertEqual(model.pairScreen.texts, ["つなぎ直しています…"])
        XCTAssertEqual(model.pairBannerText, "ペア中: つなぎ直しています…")

        try await bench.acceptResume()
        let isBack = await eventually { self.pair.isLive }
        XCTAssertTrue(isBack)
        XCTAssertEqual(model.pairScreen.texts, [])
        XCTAssertEqual(model.pairBannerText, "同期中: 1/2")

        await startOver()
        try await bench.startReading(as: .follower)
        model.suppressPairedReader()
        await bench.cut()
        XCTAssertFalse(model.showsPairedReader)
        XCTAssertEqual(model.pairBannerText, "ペア中: つなぎ直しています…")
    }

    func testNothingAskedMeanwhileIsSentLater() async throws {
        try await bench.startReading(as: .leader)
        // Its answer never comes.
        XCTAssertTrue(pair.turn(delta: 1, crossChapter: true, fromChapter: nil))
        let isAsked = await eventually { self.bench.moves == ["TURN"] }
        XCTAssertTrue(isAsked)

        await bench.cut()
        bench.tryEveryMove()
        await bench.pass(1)
        bench.tryEveryMove()
        await exchange.accept(try await exchange.next("RESUME"), PairExchange.seat(.leader))
        // Bound, but where the pair is has not been said yet.
        let isBound = await eventually { self.pair.bound }
        XCTAssertTrue(isBound)
        bench.tryEveryMove()
        await exchange.state(.reading)
        await exchange.table(.init())
        let isBack = await eventually { self.pair.isLive }
        XCTAssertTrue(isBack)
        await bench.pass(5)
        XCTAssertEqual(bench.moves, ["TURN"], "only the one from before")
    }

    // MARK: Picking a work meanwhile

    func testTheLastPickGoesOutOnce() async throws {
        try await bench.startReading(as: .leader)
        await bench.cut()
        model.openWork("A/1")
        await bench.pass(1)
        // A line is there, but its RESUME is not answered yet.
        let resume = try await exchange.next("RESUME")
        model.openWork("B/1")
        await bench.pass(4)
        XCTAssertEqual(exchange.opened, [])
        await exchange.accept(resume, PairExchange.seat(.leader))
        await exchange.state(.reading)
        await exchange.table(.init())
        let isSent = await eventually { !self.exchange.opened.isEmpty }
        XCTAssertTrue(isSent)
        await bench.pass(6)
        await settle()
        XCTAssertEqual(exchange.opened, ["B/1"])
        XCTAssertNil(model.openReader)
        XCTAssertNil(model.notice)
    }

    func testAPickThatWaitedTooLongIsDropped() async throws {
        try await bench.startReading(as: .leader)
        await bench.cut()
        model.openWork("A/1")
        await bench.pass(1)
        let resume = try await exchange.next("RESUME")
        await bench.pass(3.5)
        XCTAssertNil(model.notice)
        await bench.pass(0.5)
        XCTAssertEqual(model.notice, "ペアをつなぎ直しています。つながってから選んでください")
        await bench.pass(1)
        await exchange.accept(resume, PairExchange.seat(.leader))
        await exchange.state(.reading)
        await exchange.table(.init())
        let isBack = await eventually { self.pair.isLive }
        XCTAssertTrue(isBack)
        await settle()
        XCTAssertEqual(exchange.opened, [])
        XCTAssertNil(model.openReader)
    }

    /// Nobody was woken when the 5 s were over: the device slept.
    func testAPickFromBeforeASleepIsDropped() async throws {
        try await bench.startReading(as: .leader)
        await bench.cut()
        model.openWork("A/1")
        await bench.pass(1)
        let resume = try await exchange.next("RESUME")
        bench.sleep.seconds = 10
        XCTAssertNil(model.notice)
        await exchange.accept(resume, PairExchange.seat(.leader))
        await exchange.state(.reading)
        let isBack = await eventually { self.pair.isLive }
        XCTAssertTrue(isBack)
        XCTAssertEqual(model.notice, "ペアをつなぎ直しています。つながってから選んでください")
        await settle()
        XCTAssertEqual(exchange.opened, [])
        XCTAssertNil(model.openReader)
    }

    func testLeavingDropsThePick() async throws {
        let ways: [(String, @MainActor (AppModel) -> Void)] = [
            ("the sheet", { $0.pair.leave() }),
            ("signed out", { $0.logout() }),
            ("signed out by the server", { $0.sessionDidExpire() }),
        ]
        for (what, leave) in ways {
            await startOver()
            try await bench.startReading(as: .leader)
            exchange.isDown = true
            await bench.cut()
            model.openWork("A/1")
            await bench.pass(1)
            leave(model)
            await bench.pass(10)
            XCTAssertNil(model.notice, what)
            XCTAssertNil(model.openReader, what)
            XCTAssertEqual(exchange.opened, [], what)
        }
    }

    func testWithoutTheServerTheLeaderReadsAlone() async throws {
        try await bench.startReading(as: .leader)
        model.offline.download(path: "A/1", leaves: ["A/1"])
        let isSaved = await eventually { self.model.library?.workReadable("A/1") == true }
        XCTAssertTrue(isSaved)

        await bench.cut()
        StubURLProtocol.failWith = .notConnectedToInternet
        model.online.reportFail()
        XCTAssertFalse(model.online.isOnline)
        model.openWork("A/1")
        XCTAssertEqual(model.openReader, .solo(path: "A/1", fromStart: false))

        await bench.pass(1)
        try await bench.acceptResume()
        let isBack = await eventually { self.pair.isLive }
        XCTAssertTrue(isBack)
        await settle()
        XCTAssertEqual(exchange.opened, [])
        model.offline.delete(path: "A/1", leaves: ["A/1"])

        await startOver()
        try await bench.startReading(as: .leader)
        await bench.cut()
        StubURLProtocol.failWith = .notConnectedToInternet
        model.online.reportFail()
        model.openWork("B/1")
        XCTAssertNil(model.openReader)
        XCTAssertEqual(model.notice, "オフラインのため読めません")
        await bench.pass(1)
        try await bench.acceptResume()
        let isBackAgain = await eventually { self.pair.isLive }
        XCTAssertTrue(isBackAgain)
        await settle()
        XCTAssertEqual(exchange.opened, [])
        XCTAssertNil(model.openReader)
    }
}
