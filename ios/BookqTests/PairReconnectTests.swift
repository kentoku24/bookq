import BookqCore
import SwiftUI
import UIKit
import XCTest
@testable import Bookq

/// C1–C14: the black screen, keeping the leader's page, the resume window,
/// scene phase, and what may or may not be sent while the line is away.
@MainActor
final class PairReconnectTests: XCTestCase {

    private struct Hosted {
        let window: UIWindow
        let host: UIHostingController<AnyView>
    }

    private func host(_ model: AppModel) -> Hosted {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) }
            ?? UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let host = UIHostingController(rootView: AnyView(
            PairedReaderView()
                .environmentObject(model)
                .environmentObject(model.pair)))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        host.view.layoutIfNeeded()
        return Hosted(window: window, host: host)
    }

    private func settle(_ hosted: Hosted) async throws {
        for _ in 0..<8 {
            hosted.host.view.layoutIfNeeded()
            try await Task.sleep(nanoseconds: 30_000_000)
        }
    }

    private func accessibilityIdentifiers(in root: UIView) -> [String] {
        var out: [String] = []
        func add(_ object: Any) {
            if let ident = (object as? UIAccessibilityIdentification)?
                .accessibilityIdentifier, !ident.isEmpty {
                out.append(ident)
            }
        }
        func visit(_ view: UIView) {
            if view.isAccessibilityElement {
                if let id = view.accessibilityIdentifier, !id.isEmpty {
                    out.append(id)
                }
            }
            if let elements = view.accessibilityElements {
                for e in elements {
                    if let v = e as? UIView {
                        visit(v)
                    } else {
                        add(e)
                    }
                }
            }
            let count = view.accessibilityElementCount()
            if count > 0 {
                for i in 0..<count {
                    if let e = view.accessibilityElement(at: i),
                       (e as AnyObject) !== view {
                        if let v = e as? UIView { visit(v) } else { add(e) }
                    }
                }
            }
            for sub in view.subviews { visit(sub) }
        }
        visit(root)
        return out
    }

    // MARK: - C1, C3

    func testTheFollowerGoesDarkAndComesBack() async throws {
        enum Break { case ownLink, leaderSuspended, leaderOffline }
        for kind in [Break.ownLink, .leaderSuspended, .leaderOffline] {
            let h = PairHarness()
            defer { h.cleanup() }
            _ = try await h.establishReading(
                role: .follower, folder: "Works/Vol1",
                pages: ["p1.png", "p2.png", "p3.png", "p4.png"],
                stateRev: 10, leaderSide: "left")
            XCTAssertTrue(h.model.pair.pairedReaderOpen)
            XCTAssertEqual(h.model.pair.projection?.ref?.name, "p1.png")
            let virtualStart = h.clock.current

            switch kind {
            case .ownLink:
                h.wire.drop()
                _ = await h.waitUntil { h.model.pair.status == .connecting }
            case .leaderSuspended:
                h.emit(h.stateFrame(
                    rev: 11, spreadId: "s0", leaderSide: "left",
                    presence: h.presence(leader: "suspended")))
                _ = await h.waitUntil {
                    h.model.pair.presence["m1"]?.status == "suspended"
                }
            case .leaderOffline:
                h.emit(h.stateFrame(
                    rev: 11, spreadId: "s0", leaderSide: "left",
                    presence: h.presence(leader: "offline")))
                _ = await h.waitUntil {
                    h.model.pair.presence["m1"]?.status == "offline"
                }
            }
            // At virtual clock 0 (no time has passed) the screen is black,
            // yields no visible word or button, and blackout wins.
            XCTAssertEqual(h.clock.current, virtualStart)
            XCTAssertTrue(h.model.pair.isBlackedOut, "\(kind)")
            XCTAssertEqual(h.model.pairedReaderDisplay, .blackout)
            XCTAssertTrue(h.model.pairedReaderMessage == nil)
            XCTAssertFalse(h.model.pairedReaderShowsPage)
            XCTAssertFalse(h.model.pairedReaderShowsOnlyMessage)

            // Connection and active presence return; s1's STATE arrives.
            if kind == .ownLink {
                await h.clock.advance(by: 1)
                let resume = await h.waitForSent("RESUME")
                XCTAssertEqual(resume["sessionId"] as? String, "s1")
                h.emitAck(resume, request: "RESUME",
                          data: h.bindData(role: .follower))
                _ = await h.waitUntil { h.model.pair.status == .paired }
            }
            h.emit(h.stateFrame(
                rev: 12, spreadId: "s1", leaderSide: "right",
                presence: h.presence()))
            _ = await h.waitUntil {
                h.model.pair.projection?.spreadIndex == 1
            }
            XCTAssertFalse(h.model.pair.isBlackedOut, "\(kind)")
            XCTAssertEqual(h.model.pair.projection?.ref?.name, "p4.png")
        }
    }

    // MARK: - C2

    func testADarkScreenTakesNoInput() async throws {
        let h = PairHarness()
        defer { h.cleanup() }
        _ = try await h.establishReading(
            role: .follower, folder: "Works/Vol1",
            pages: ["p1.png", "p2.png"], stateRev: 10, leaderSide: "left")
        h.wire.drop()
        _ = await h.waitUntil { h.model.pair.status == .connecting }
        XCTAssertTrue(h.model.pair.isBlackedOut)

        let hosted = host(h.model)
        defer { hosted.window.isHidden = true }
        try await settle(hosted)

        let points = [
            CGPoint(x: 195, y: 422),   // centre
            CGPoint(x: 4, y: 422),     // left edge
            CGPoint(x: 386, y: 422),   // right edge
            CGPoint(x: 370, y: 12),    // top right
        ]
        for p in points {
            let hit = hosted.window.hitTest(p, with: nil)
            XCTAssertEqual(hit?.accessibilityIdentifier, "pairBlackout",
                           "hit at \(p) went to \(String(describing: hit))")
            XCTAssertTrue(hit is PairBlackoutSurface.SurfaceView)
        }
        let ids = Set(accessibilityIdentifiers(in: hosted.window))
        XCTAssertEqual(ids, ["pairBlackout"],
                       "VoiceOver must read only the black surface")

        let before = h.wire.sent().count
        XCTAssertFalse(h.model.pair.turn(delta: 1, crossChapter: true,
                                         fromChapter: nil))
        XCTAssertFalse(h.model.pair.goto(page: PairPageRef(
            folder: "Works/Vol1", name: "p1.png")))
        XCTAssertFalse(h.model.pair.setOffset(0))
        XCTAssertFalse(h.model.pair.swapSides())
        h.model.closePairedReader()
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertEqual(h.wire.sent().count, before, "nothing may reach the wire")
        XCTAssertTrue(h.model.showsPairedReader, "the paired screen stays open")
        XCTAssertTrue(h.model.pair.pairedReaderOpen)
        XCTAssertTrue(h.model.pair.isBlackedOut)
    }

    // MARK: - C4

    func testTheFollowersShelfStaysLit() async throws {
        // On the shelf with the paired reader closed.
        do {
            let h = PairHarness()
            defer { h.cleanup() }
            _ = try await h.establishReading(
                role: .follower, folder: "Works/Vol1",
                pages: ["p1.png", "p2.png"], stateRev: 10, leaderSide: "left")
            h.model.suppressPairedReader()
            XCTAssertFalse(h.model.pair.pairedReaderOpen)
            XCTAssertFalse(h.model.showsPairedReader)
            h.wire.drop()
            _ = await h.waitUntil { h.model.pair.status == .connecting }
            XCTAssertFalse(h.model.pair.isBlackedOut)
            XCTAssertNil(h.model.openReader)
        }
        // Reading another work alone while the pair stays in hand.
        do {
            let h = PairHarness()
            defer { h.cleanup() }
            _ = try await h.establishReading(
                role: .follower, folder: "Works/Vol1",
                pages: ["p1.png", "p2.png"], stateRev: 10, leaderSide: "left")
            h.model.suppressPairedReader()
            h.model.openReader = .solo(path: "Other", fromStart: false)
            XCTAssertFalse(h.model.pair.pairedReaderOpen)
            h.wire.drop()
            _ = await h.waitUntil { h.model.pair.status == .connecting }
            XCTAssertFalse(h.model.pair.isBlackedOut)
            XCTAssertEqual(h.model.openReader, .solo(path: "Other", fromStart: false))
        }
    }

    // MARK: - C5, C8

    func testTheLeaderKeepsThePageForFiveMinutes() async throws {
        let h = PairHarness()
        defer { h.cleanup() }
        _ = try await h.establishReading(
            role: .leader, folder: "Works/Vol1",
            pages: ["p1.png", "p2.png"], stateRev: 10)
        XCTAssertEqual(h.model.pair.projection?.ref?.name, "p1.png")
        h.wire.failAll(true)
        h.wire.drop()
        _ = await h.waitUntil { h.model.pair.status == .connecting }

        var attempts = h.wire.connectCount
        for (advance, total) in [(1.0, 1.0), (9.0, 10.0), (289.0, 299.0)] {
            await h.clock.advance(by: advance)
            try await Task.sleep(nanoseconds: 30_000_000)
            XCTAssertEqual(h.model.pair.projection?.ref?.name, "p1.png",
                           "at \(total)s")
            XCTAssertTrue(h.model.showsPairedReader, "at \(total)s")
            XCTAssertTrue(h.model.pair.pairedReaderOpen, "at \(total)s")
            XCTAssertEqual(h.model.pairedReaderMessage, "つなぎ直しています…")
            let nowAttempts = h.wire.connectCount
            XCTAssertGreaterThan(nowAttempts, attempts,
                                 "reconnect attempts continue at \(total)s")
            attempts = nowAttempts
        }
        // Exactly 300s: the pair ends, the page and the save go.
        await h.clock.advance(by: 1)
        _ = await h.waitUntil {
            if case .ended = h.model.pair.status { return true }
            return false
        }
        guard case .ended(let reason) = h.model.pair.status else {
            XCTFail("expected ended, got \(h.model.pair.status)"); return
        }
        XCTAssertEqual(reason, "resume_expired")
        XCTAssertNil(h.model.pair.projection)
        XCTAssertNil(UserDefaults.standard.data(forKey: h.persistKey))
        XCTAssertFalse(h.model.showsPairedReader)
        XCTAssertFalse(h.model.pair.pairedReaderOpen)
    }

    // MARK: - C8

    func testTheDarkScreenEndsWithThePair() async throws {
        // 1. The follower's own line never comes back within 300s.
        do {
            let h = PairHarness()
            defer { h.cleanup() }
            _ = try await h.establishReading(
                role: .follower, folder: "Works/Vol1",
                pages: ["p1.png", "p2.png"], stateRev: 10, leaderSide: "left")
            h.wire.failAll(true)
            h.wire.drop()
            _ = await h.waitUntil { h.model.pair.status == .connecting }
            XCTAssertTrue(h.model.pair.isBlackedOut)
            await h.clock.advance(by: 300)
            _ = await h.waitUntil {
                if case .ended = h.model.pair.status { return true }
                return false
            }
            guard case .ended(let reason) = h.model.pair.status else {
                XCTFail("expected ended"); return
            }
            XCTAssertEqual(reason, "resume_expired")
            XCTAssertFalse(h.model.pair.isBlackedOut)
            XCTAssertFalse(h.model.showsPairedReader)
            XCTAssertFalse(h.model.pair.pairedReaderOpen)
            XCTAssertEqual(h.model.notice, "再接続の期限が切れました")
            XCTAssertNil(h.model.pair.projection)
            XCTAssertNil(UserDefaults.standard.data(forKey: h.persistKey))
        }
        // 2. The leader is away and END(resume_expired) arrives.
        do {
            let h = PairHarness()
            defer { h.cleanup() }
            _ = try await h.establishReading(
                role: .follower, folder: "Works/Vol1",
                pages: ["p1.png", "p2.png"], stateRev: 10, leaderSide: "left")
            h.emit(h.stateFrame(rev: 11, spreadId: "s0", leaderSide: "left",
                                presence: h.presence(leader: "suspended")))
            _ = await h.waitUntil {
                h.model.pair.presence["m1"]?.status == "suspended"
            }
            XCTAssertTrue(h.model.pair.isBlackedOut)
            let connects = h.wire.connectCount
            h.emit(["v": 1, "type": "END", "sessionId": "s1",
                    "reason": "resume_expired"])
            _ = await h.waitUntil {
                if case .ended = h.model.pair.status { return true }
                return false
            }
            guard case .ended(let reason) = h.model.pair.status else {
                XCTFail("expected ended"); return
            }
            XCTAssertEqual(reason, "resume_expired")
            XCTAssertFalse(h.model.pair.isBlackedOut)
            XCTAssertFalse(h.model.showsPairedReader)
            XCTAssertFalse(h.model.pair.pairedReaderOpen)
            XCTAssertEqual(h.model.notice, "再接続の期限が切れました")
            XCTAssertNil(h.model.pair.projection)
            XCTAssertNil(UserDefaults.standard.data(forKey: h.persistKey))
            await h.clock.advance(by: 300)
            XCTAssertEqual(h.wire.connectCount, connects, "no reconnect after END")
        }
    }

    // MARK: - C6, C7

    func testALeaderWhoClosesTheAppIsDisconnected() async throws {
        for readerOpen in [true, false] {
            let h = PairHarness()
            defer { h.cleanup() }
            _ = try await h.establishReading(
                role: .leader, folder: "Works/Vol1",
                pages: ["p1.png", "p2.png"], stateRev: 10)
            if !readerOpen {
                h.model.suppressPairedReader()
                _ = await h.waitUntil { h.frames("SET_ACTIVITY").count == 1 }
                XCTAssertFalse(h.model.showsPairedReader)
            } else {
                XCTAssertTrue(h.model.showsPairedReader)
            }
            let baseline = h.wire.sent().count

            // `.inactive` → `.active` sends nothing.
            h.model.scenePhaseChanged(.inactive)
            h.model.scenePhaseChanged(.active)
            try await Task.sleep(nanoseconds: 80_000_000)
            XCTAssertEqual(h.wire.sent().count, baseline,
                           "inactive→active sent nothing (readerOpen \(readerOpen))")

            // `.background` sends one suspended.
            let activitiesBefore = h.frames("SET_ACTIVITY").count
            h.model.scenePhaseChanged(.background)
            _ = await h.waitUntil {
                h.frames("SET_ACTIVITY").count > activitiesBefore
            }
            let suspended = h.frames("SET_ACTIVITY").last!
            XCTAssertEqual((suspended["payload"] as? [String: Any])?["state"]
                           as? String, "suspended")
            XCTAssertEqual(h.frames("SET_ACTIVITY").count,
                           activitiesBefore + 1)

            // Cut the line, advance 100s while away: no reconnect attempts.
            let connectsBefore = h.wire.connectCount
            h.wire.drop()
            _ = await h.waitUntil { h.model.pair.status == .connecting }
            await h.clock.advance(by: 100)
            try await Task.sleep(nanoseconds: 50_000_000)
            XCTAssertEqual(h.wire.connectCount, connectsBefore,
                           "no reconnect while in the background")

            // Foreground: RESUME within 1s, same role.
            let resumesBefore = h.frames("RESUME").count
            h.model.scenePhaseChanged(.active)
            let ok = await h.waitUntil(timeout: 1.0) {
                self.framesFrom(h, "RESUME").count > resumesBefore
            }
            XCTAssertTrue(ok, "RESUME did not start within 1s")
            let resume = h.frames("RESUME").last!
            h.emitAck(resume, request: "RESUME",
                      data: h.bindData(role: .leader))
            _ = await h.waitUntil { h.model.pair.status == .paired }
            XCTAssertEqual(h.model.pair.role, .leader)
            XCTAssertEqual(h.model.pair.projection?.ref?.name, "p1.png")
        }

        // Background, no link-close notice, no waiter fires: wall time only
        // moves 100s. Foreground treats it as disconnected at lastRx.
        do {
            let h = PairHarness()
            defer { h.cleanup() }
            _ = try await h.establishReading(
                role: .leader, folder: "Works/Vol1",
                pages: ["p1.png", "p2.png"], stateRev: 10)
            h.model.scenePhaseChanged(.background)
            _ = await h.waitForSent("SET_ACTIVITY")
            XCTAssertEqual(h.frames("SET_ACTIVITY").count, 1)
            h.clock.jump(by: 100)
            let resumesBefore = h.frames("RESUME").count
            h.model.scenePhaseChanged(.active)
            let ok = await h.waitUntil(timeout: 1.0) {
                self.framesFrom(h, "RESUME").count > resumesBefore
            }
            XCTAssertTrue(ok, "silent-line foreground did not RESUME in 1s")
            let resume = h.frames("RESUME").last!
            h.emitAck(resume, request: "RESUME",
                      data: h.bindData(role: .leader))
            _ = await h.waitUntil { h.model.pair.status == .paired }
            XCTAssertEqual(h.model.pair.role, .leader)
        }

        // Three hundred seconds after the disconnect: no RESUME; ended.
        do {
            let h = PairHarness()
            defer { h.cleanup() }
            _ = try await h.establishReading(
                role: .leader, folder: "Works/Vol1",
                pages: ["p1.png", "p2.png"], stateRev: 10)
            h.wire.failAll(true)
            h.model.scenePhaseChanged(.background)
            let susp = await h.waitForSent("SET_ACTIVITY")
            XCTAssertEqual((susp["payload"] as? [String: Any])?["state"]
                           as? String, "suspended")
            h.wire.drop()
            _ = await h.waitUntil { h.model.pair.status == .connecting }
            await h.clock.advance(by: 300)
            // advance may already have ended it; make sure.
            _ = await h.waitUntil {
                if case .ended = h.model.pair.status { return true }
                return false
            }
            let resumesBefore = h.frames("RESUME").count
            h.model.scenePhaseChanged(.active)
            try await Task.sleep(nanoseconds: 80_000_000)
            XCTAssertEqual(h.frames("RESUME").count, resumesBefore)
            guard case .ended(let reason) = h.model.pair.status else {
                XCTFail("expected ended"); return
            }
            XCTAssertEqual(reason, "resume_expired")
        }
    }

    private func framesFrom(_ h: PairHarness,
                            _ type: String) -> [[String: Any]] {
        h.frames(type)
    }

    // MARK: - C5

    func testTheSamePairGoesOnAfterResume() async throws {
        let h = PairHarness()
        defer { h.cleanup() }
        h.model.visibility.testApply(owner: "o", revision: 1, roots: [])
        _ = try await h.establishReading(
            role: .leader, folder: "Works/Vol1",
            pages: ["p1.png", "p2.png", "p3.png", "p4.png"],
            stateRev: 10)
        h.wire.drop()
        _ = await h.waitUntil { h.model.pair.status == .connecting }
        await h.clock.advance(by: 3)
        let resume = await h.waitForSent("RESUME")
        h.emitAck(resume, request: "RESUME", data: h.bindData(role: .leader))
        _ = await h.waitUntil { h.model.pair.status == .paired }
        h.emit(h.stateFrame(rev: 11, spreadId: "s1",
                            leaderSide: "right"))
        _ = await h.waitUntil {
            h.model.pair.projection?.spreadIndex == 1
        }
        XCTAssertEqual(h.model.pair.projection?.ref?.name, "p3.png")
        let turnsBefore = h.frames("TURN").count
        XCTAssertTrue(h.model.pair.turn(delta: 1, crossChapter: true,
                                        fromChapter: h.model.pair.projection?.chapterFolder))
        let ok = await h.waitUntil { h.frames("TURN").count == turnsBefore + 1 }
        XCTAssertTrue(ok, "the next turn is sent once after resume")
    }

    // MARK: - C9

    func testReconnectingIsSaidOnBothScreens() async throws {
        // Leader on the paired screen, then recovered.
        do {
            let h = PairHarness()
            defer { h.cleanup() }
            h.model.visibility.testApply(owner: "o", revision: 1, roots: [])
            _ = try await h.establishReading(
                role: .leader, folder: "Works/Vol1",
                pages: ["p1.png", "p2.png"], stateRev: 10)
            h.wire.failAll(true)
            h.wire.drop()
            _ = await h.waitUntil { h.model.pair.status == .connecting }
            XCTAssertEqual(h.model.pairedReaderMessage, "つなぎ直しています…")
            XCTAssertEqual(h.model.pairShelfNote, "ペア中: つなぎ直しています…")
            await h.clock.advance(by: 299)
            XCTAssertEqual(h.model.pairedReaderMessage, "つなぎ直しています…")
            XCTAssertEqual(h.model.pairShelfNote, "ペア中: つなぎ直しています…")

            h.wire.failAll(false)
            h.model.scenePhaseChanged(.background)
            h.model.scenePhaseChanged(.active)
            let ok = await h.waitUntil(timeout: 2) {
                self.framesFrom(h, "RESUME").count > 0
            }
            XCTAssertTrue(ok)
            let resume = h.frames("RESUME").last!
            h.emitAck(resume, request: "RESUME", data: h.bindData(role: .leader))
            _ = await h.waitUntil { h.model.pair.status == .paired }
            XCTAssertNil(h.model.pairedReaderMessage)
            XCTAssertEqual(h.model.pairShelfNote, "同期中: 1/1")
        }
        // Follower with the paired screen closed: only the shelf row says so.
        do {
            let h = PairHarness()
            defer { h.cleanup() }
            h.model.visibility.testApply(owner: "o", revision: 1, roots: [])
            _ = try await h.establishReading(
                role: .follower, folder: "Works/Vol1",
                pages: ["p1.png", "p2.png"], stateRev: 10, leaderSide: "left")
            h.model.suppressPairedReader()
            h.wire.failAll(true)
            h.wire.drop()
            _ = await h.waitUntil { h.model.pair.status == .connecting }
            XCTAssertNil(h.model.pairedReaderMessage)
            XCTAssertEqual(h.model.pairShelfNote, "ペア中: つなぎ直しています…")
        }
    }

    // MARK: - C10, C11

    func testNothingAskedMeanwhileIsSentLater() async throws {
        let h = PairHarness()
        defer { h.cleanup() }
        h.model.visibility.testApply(owner: "o", revision: 1, roots: [])
        _ = try await h.establishReading(
            role: .leader, folder: "Works/Vol1",
            pages: ["p1.png", "p2.png"], stateRev: 10)
        let beforeTurn = h.frames("TURN").count
        // One TURN sent before the line broke, with no answer kept.
        XCTAssertTrue(h.model.pair.turn(delta: 1, crossChapter: true,
                                        fromChapter: "Works/Vol1"))
        _ = await h.waitUntil { h.frames("TURN").count == beforeTurn + 1 }
        h.wire.drop()
        _ = await h.waitUntil { h.model.pair.status == .connecting }

        // Four operations while reconnecting: none may reach the wire.
        let baseline = h.frames().count
        XCTAssertFalse(h.model.pair.turn(delta: 1, crossChapter: true,
                                         fromChapter: "Works/Vol1"))
        XCTAssertFalse(h.model.pair.goto(page: PairPageRef(
            folder: "Works/Vol1", name: "p2.png")))
        XCTAssertFalse(h.model.pair.setOffset(1))
        XCTAssertFalse(h.model.pair.swapSides())
        await h.clock.advance(by: 1)
        let resume = await h.waitForSent("RESUME")
        h.emitAck(resume, request: "RESUME", data: h.bindData(role: .leader))
        _ = await h.waitUntil { h.model.pair.status == .paired }
        try await Task.sleep(nanoseconds: 80_000_000)

        let after = h.frames().dropFirst(baseline)
        let rebound = after.drop { $0["type"] as? String == "RESUME" }
        for forbidden in ["TURN", "GOTO", "SET_OFFSET", "SWAP_SIDES"] {
            XCTAssertFalse(after.contains { $0["type"] as? String == forbidden },
                           "\(forbidden) sent while reconnecting")
            XCTAssertFalse(rebound.contains { $0["type"] as? String == forbidden },
                           "\(forbidden) replayed after reconnect")
        }
        // The unanswered TURN was not replayed either.
        XCTAssertEqual(h.frames("TURN").count, beforeTurn + 1)
        XCTAssertTrue(h.model.pair.turn(delta: 1, crossChapter: true,
                                        fromChapter: "Works/Vol1"))
    }

    // MARK: - C12

    func testTheLastPickGoesOutOnce() async throws {
        let h = PairHarness()
        defer { h.cleanup() }
        h.model.visibility.testApply(owner: "o", revision: 1, roots: [])
        _ = try await h.establishReading(
            role: .leader, folder: "Works/Vol1",
            pages: ["p1.png", "p2.png"], stateRev: 10)
        h.wire.failAll(true)
        h.wire.drop()
        _ = await h.waitUntil { h.model.pair.status == .connecting }

        let pickedA = await h.model.pair.pickWork(folder: "A")
        XCTAssertTrue(pickedA)
        await h.clock.advance(by: 1)          // B is picked 1s after A
        let pickedB = await h.model.pair.pickWork(folder: "B")
        XCTAssertTrue(pickedB)
        await h.clock.advance(by: 4)          // 4s after B (5s after A)

        // Recover at B + 4s: the last pick is the only one sent, once.
        h.wire.failAll(false)
        h.model.scenePhaseChanged(.background)
        h.model.scenePhaseChanged(.active)
        let resume = await h.waitForSent("RESUME")
        h.emitAck(resume, request: "RESUME", data: h.bindData(role: .leader))
        _ = await h.waitUntil { h.model.pair.status == .paired }
        let sent = await h.waitUntil {
            h.frames("OPEN_WORK").count == 1
        }
        XCTAssertTrue(sent, "the last pick was not sent")
        let open = h.frames("OPEN_WORK")
        XCTAssertEqual(open.count, 1)
        XCTAssertEqual((open.first?["payload"] as? [String: Any])?["folder"]
                       as? String, "B")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(h.frames("OPEN_WORK").count, 1,
                       "OPEN_WORK must go out once")
    }

    // MARK: - C13

    func testAPickThatWaitedTooLongIsDropped() async throws {
        let h = PairHarness()
        defer { h.cleanup() }
        h.model.visibility.testApply(owner: "o", revision: 1, roots: [])
        _ = try await h.establishReading(
            role: .leader, folder: "Works/Vol1",
            pages: ["p1.png", "p2.png"], stateRev: 10)
        h.wire.failAll(true)
        h.wire.drop()
        _ = await h.waitUntil { h.model.pair.status == .connecting }

        let picked = await h.model.pair.pickWork(folder: "A")
        XCTAssertTrue(picked)
        XCTAssertNil(h.model.openReader)
        await h.clock.advance(by: 5)
        _ = await h.waitUntil {
            h.model.notice == "ペアをつなぎ直しています。つながってから選んでください"
        }
        XCTAssertEqual(h.model.notice,
                       "ペアをつなぎ直しています。つながってから選んでください")
        await h.clock.advance(by: 1)
        h.wire.failAll(false)
        h.model.scenePhaseChanged(.background)
        h.model.scenePhaseChanged(.active)
        let resume = await h.waitForSent("RESUME")
        h.emitAck(resume, request: "RESUME", data: h.bindData(role: .leader))
        _ = await h.waitUntil { h.model.pair.status == .paired }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(h.frames("OPEN_WORK").isEmpty)
        XCTAssertNil(h.model.openReader)
    }

    // MARK: - C14

    func testWithoutTheServerTheLeaderReadsAlone() async throws {
        let h = PairHarness()
        defer { h.cleanup() }
        h.model.visibility.testApply(owner: "o", revision: 1, roots: [])
        h.makeDownloaded("A")
        _ = try await h.establishReading(
            role: .leader, folder: "Works/Vol1",
            pages: ["p1.png", "p2.png"], stateRev: 10)
        h.wire.drop()
        _ = await h.waitUntil { h.model.pair.status == .connecting }
        h.model.online.reportFail()
        XCTAssertFalse(h.model.online.isOnline)

        h.model.openWork("A")
        _ = await h.waitUntil {
            h.model.openReader == .solo(path: "A", fromStart: false)
        }
        XCTAssertEqual(h.model.openReader, .solo(path: "A", fromStart: false))
        h.wire.failAll(false)
        await h.clock.advance(by: 1)
        let resume = await h.waitForSent("RESUME")
        h.emitAck(resume, request: "RESUME", data: h.bindData(role: .leader))
        _ = await h.waitUntil { h.model.pair.status == .paired }
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertTrue(h.frames("OPEN_WORK").isEmpty)

        // A work that is not downloaded is refused as before.
        h.model.openReader = nil
        h.model.online.reportFail()
        h.model.openWork("B")
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertNil(h.model.openReader)
        XCTAssertEqual(h.model.notice, "オフラインのため読めません")
        XCTAssertTrue(h.frames("OPEN_WORK").isEmpty)
    }
}
