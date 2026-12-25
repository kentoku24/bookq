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
        func has(_ kind: UIView.Type) -> Bool {
            func find(_ view: UIView) -> Bool { view.isKind(of: kind) || view.subviews.contains(where: find) }
            return find(window)
        }
        let hasPage = await eventually { has(UIScrollView.self) && has(UISlider.self) }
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
        XCTAssertFalse(has(UIScrollView.self), "the page is still there")
        XCTAssertFalse(has(UISlider.self), "the controls are still there")
        let elements = spoken(in: window)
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

    /// What VoiceOver finds in the window.
    private func spoken(in window: UIWindow) -> [(identifier: String?, label: String?)] {
        var found: [(identifier: String?, label: String?)] = []
        func walk(_ object: NSObject) {
            if object.isAccessibilityElement {
                // SwiftUI's nodes answer without declaring the protocol.
                let identifier = #selector(getter: UIAccessibilityIdentification.accessibilityIdentifier)
                found.append((
                    object.responds(to: identifier)
                        ? object.perform(identifier)?.takeUnretainedValue() as? String : nil,
                    object.accessibilityLabel))
                return
            }
            let elements = object.accessibilityElements as? [NSObject] ?? []
            if !elements.isEmpty {
                elements.forEach(walk)
            } else if let view = object as? UIView {
                view.subviews.filter { !$0.isHidden }.forEach(walk)
            }
        }
        walk(window)
        return found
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

            model.scenePhaseChanged(.inactive)
            model.scenePhaseChanged(.active)
            await settle()
            XCTAssertEqual(exchange.activities.count, said, "shelf \(isOnShelf)")

            model.scenePhaseChanged(.inactive)
            model.scenePhaseChanged(.background)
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

            model.scenePhaseChanged(.active)
            await bench.pass(1)
            XCTAssertEqual(exchange.heard("RESUME").count, 1, "shelf \(isOnShelf)")
            try await bench.acceptResume()
            let isBack = await eventually { self.pair.isLive }
            XCTAssertTrue(isBack)
            XCTAssertEqual(pair.role, .leader)
            XCTAssertEqual(exchange.heard("RESUME")[0].frame["sessionId"] as? String, "s1")
        }

        // The device slept, and nobody was told that the line is gone.
        await startOver()
        try await bench.startReading(as: .leader)
        model.scenePhaseChanged(.background)
        bench.sleep.seconds = 100
        model.scenePhaseChanged(.active)
        await bench.pass(1)
        XCTAssertEqual(exchange.heard("RESUME").count, 1)
        XCTAssertEqual(pair.role, .leader)

        // Too late.
        await startOver()
        try await bench.startReading(as: .leader)
        model.scenePhaseChanged(.background)
        await bench.cut()
        bench.sleep.seconds = 300
        model.scenePhaseChanged(.active)
        await bench.pass(1)
        XCTAssertEqual(exchange.heard("RESUME").count, 0)
        XCTAssertEqual(pair.status, .ended(reason: "resume_expired"))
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
